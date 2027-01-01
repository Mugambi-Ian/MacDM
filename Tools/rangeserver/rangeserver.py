#!/usr/bin/env python3
"""Loopback HTTP server for MacDM's tests. Standard library only; works with Python 3.9 and later.

    rangeserver.py [--port 0] [--static DIR] [--log FILE] [--exit-with-stdin]

The first line on stdout is JSON: {"port": 12345}. Port 0 picks a free port.
--exit-with-stdin stops the server when its stdin closes, so it cannot outlive its parent.

Paths
  /f/<name>?size=N&seed=S&...   generated content
  /hash/<name>?size=N&seed=S    SHA-256 (hex text) of the same content
  /static/<path>?...            a file from --static, with the same options

Options (any combination)
  norange=1            ignore Range, always 200
  chunked=1            chunked encoding, no Content-Length; implies norange
  throttle=BYTES       bytes per second, for each connection
  line=BYTES           bytes per second for all responses for this name together, first come first served
  maxconns=N           503 with Retry-After: 1 while N responses for this name are in progress
  dropafter=BYTES      close the connection after this many body bytes of each response
  etag=V               fixed ETag, sent as given; V without quotes is quoted
  etagflip=N           a different ETag after N requests for this name
  noetag=1, nolastmodified=1   leave the header out
  badrange=1           Content-Range starts one byte too high
  maxrange=BYTES       answer a longer range request with its first BYTES bytes, as a correct 206
  full200=1            answer a range request with 200 and the whole body
  after=N              badrange, full200 and failfirst start after N requests for this name
  redirect=signed      302 to a tokenised URL that turns into 403 after ttl=SECONDS (default 5)
  corrupt=1            different bytes, same size
  disposition=V        Content-Disposition
  type=V               Content-Type
  auth=basic:USER:PASS 401 without those credentials
  cookie=NAME:VALUE    403 without that cookie
  gzip=1               the body compressed, with Content-Encoding, whatever Accept-Encoding says;
                       implies norange. The log's byte range counts the bytes before compression
  gzip=label           only the header: what some servers do with a file that is a .gz already
  retryafter=SECONDS   with status or failfirst: that Retry-After header
  failstatus=CODE      with failfirst: this status instead of 500
  loginafter=N         after N requests for this name, 302 to a sign-in page (200, text/html)
  status=CODE          always this status, no useful body
  failfirst=N          500 for the first N requests for this name
  swapafter=N&swapwith=NAME  /static/ only: another file of --static after N requests for this name

If-Range is honoured (strong ETag or exact Last-Modified). If-None-Match and If-Modified-Since give
304. Multiple ranges in one request are ignored, as the standard allows.

Generated content, for seed S (a string) and 64 KiB blocks numbered from 0:
  pool   = SHA256("pool:S:0") + SHA256("pool:S:1") + ... , 320 KiB
  digest = SHA256("block:S:<number>")
  block  = digest + pool[p : p + 65504], where p = big-endian(digest[0:4]) mod 262144
No two blocks are alike, so a byte written at a wrong offset always changes the file's hash.
corrupt=1 uses the seed "S:corrupt".

The log has one JSON object per request, written after the status is decided and before any byte is
sent: method, path, query, range, headers (lowercase names), status, first, last (body byte range).
"""

import argparse
import base64
import email.utils
import gzip
import hashlib
import hmac
import json
import mimetypes
import os
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, parse_qsl, unquote, urlencode, urlsplit

BLOCK = 65536
POOL_SPAN = 262144
CHUNK = 16 * BLOCK
LAST_MODIFIED = "Thu, 01 Jan 2026 00:00:00 GMT"
SECRET = os.urandom(16)


class Generated:
    """Deterministic bytes for (seed, offset)."""

    _pools = {}
    _pools_lock = threading.Lock()

    def __init__(self, seed, size):
        self.seed = seed
        self.size = size
        self.last_modified = LAST_MODIFIED
        self.etag = '"%s-%d"' % (hashlib.sha256(seed.encode()).hexdigest()[:12], size)
        with self._pools_lock:
            if seed not in self._pools:
                count = (POOL_SPAN + BLOCK) // 32
                self._pools[seed] = b"".join(
                    hashlib.sha256(b"pool:%s:%d" % (seed.encode(), i)).digest() for i in range(count))
            self.pool = memoryview(self._pools[seed])

    def read(self, offset, length):
        parts = []
        end = min(offset + length, self.size)
        while offset < end:
            index, skip = divmod(offset, BLOCK)
            take = min(BLOCK - skip, end - offset)
            digest = hashlib.sha256(b"block:%s:%d" % (self.seed.encode(), index)).digest()
            start = int.from_bytes(digest[:4], "big") % POOL_SPAN
            if skip < 32:
                parts.append(digest[skip:skip + take])
            body_from = max(skip, 32) - 32
            body_to = skip + take - 32
            if body_to > body_from:
                parts.append(self.pool[start + body_from:start + body_to])
            offset += take
        return b"".join(parts)

    def close(self):
        pass


class StaticFile:
    def __init__(self, path):
        self.file = open(path, "rb")
        info = os.fstat(self.file.fileno())
        self.size = info.st_size
        self.last_modified = email.utils.formatdate(info.st_mtime, usegmt=True)
        self.etag = '"%x-%x"' % (info.st_mtime_ns, info.st_size)

    def read(self, offset, length):
        return os.pread(self.file.fileno(), length, offset)

    def close(self):
        self.file.close()


class Bytes:
    def __init__(self, data):
        self.data = data
        self.size = len(data)

    def read(self, offset, length):
        return self.data[offset:offset + length]

    def close(self):
        pass


def content_hash(resource):
    digest = hashlib.sha256()
    offset = 0
    while offset < resource.size:
        digest.update(resource.read(offset, CHUNK))
        offset += CHUNK
    return digest.hexdigest()


def parse_range(header, size):
    """(first, last), None to ignore the header, or "unsatisfiable"."""
    if not header or not header.startswith("bytes=") or "," in header:
        return None
    first, dash, last = header[6:].strip().partition("-")
    if not dash or not (first or last) or (first and not first.isdigit()) or (last and not last.isdigit()):
        return None
    if not first:
        count = int(last)
        return (max(0, size - count), size - 1) if count and size else "unsatisfiable"
    if last and int(last) < int(first):
        return None
    if int(first) >= size:
        return "unsatisfiable"
    return int(first), min(int(last), size - 1) if last else size - 1


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 256

    def __init__(self, port, static, log):
        super().__init__(("127.0.0.1", port), Handler)
        self.static = os.path.realpath(static) if static else None
        self.log = open(log, "a", encoding="utf-8") if log else None
        self.lock = threading.Lock()
        self.active = {}
        self.counts = {}
        self.lines = {}

    def server_bind(self):
        # Skips HTTPServer's reverse DNS lookup of the bound address.
        self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.socket.bind(self.server_address)
        self.server_address = self.socket.getsockname()
        self.server_name, self.server_port = self.server_address[:2]

    def handle_error(self, request, client_address):
        if not isinstance(sys.exc_info()[1], OSError):
            super().handle_error(request, client_address)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    def log_message(self, *args):
        pass

    def do_GET(self):
        parts = urlsplit(self.path)
        options = {key: values[-1] for key, values in parse_qs(parts.query, keep_blank_values=True).items()}
        self.route, self.query = parts.path, parts.query
        kind, _, name = parts.path.lstrip("/").partition("/")
        name = unquote(name)
        try:
            if kind == "hash" and name:
                self.plain(200, content_hash(self.generated(options)))
            elif parts.path == "/login":
                self.record(200)
                body = b"<!DOCTYPE html><title>Sign in</title>"
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            elif kind in ("f", "static") and name:
                self.serve(kind, name, options)
            else:
                self.plain(404)
        except ValueError:
            self.plain(400, "bad option")

    do_HEAD = do_GET

    # Replies

    def record(self, status, first=None, last=None):
        if not self.server.log:
            return
        line = json.dumps({
            "method": self.command, "path": self.route, "query": self.query, "range": self.headers.get("Range"),
            "headers": {key.lower(): value for key, value in self.headers.items()},
            "status": status, "first": first, "last": last})
        with self.server.lock:
            self.server.log.write(line + "\n")
            self.server.log.flush()

    def plain(self, status, text="", headers=()):
        self.record(status)
        body = text.encode()
        self.send_response(status)
        for key, value in headers:
            self.send_header(key, value)
        if status >= 200 and status not in (204, 304):
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def generated(self, options):
        size = int(options.get("size", 0))
        if size < 0:
            raise ValueError("size")
        seed = options.get("seed", "1") + (":corrupt" if options.get("corrupt") == "1" else "")
        return Generated(seed, size)

    def static_file(self, name):
        if not self.server.static:
            return None
        path = os.path.realpath(os.path.join(self.server.static, name))
        inside = path.startswith(self.server.static + os.sep)
        return StaticFile(path) if inside and os.path.isfile(path) else None

    def serve(self, kind, name, options):
        def on(option):
            return options.get(option) == "1"

        if "auth" in options:
            scheme, _, credentials = options["auth"].partition(":")
            expected = "Basic " + base64.b64encode(credentials.encode()).decode()
            if scheme != "basic" or self.headers.get("Authorization") != expected:
                return self.plain(401, headers=[("WWW-Authenticate", 'Basic realm="test"')])
        if "cookie" in options:
            wanted = options["cookie"].replace(":", "=", 1)
            if wanted not in [pair.strip() for pair in self.headers.get("Cookie", "").split(";")]:
                return self.plain(403)
        if "status" in options:
            return self.plain(int(options["status"]), headers=self.retry_after(options))
        if options.get("redirect") == "signed" and not self.check_token(options):
            return

        key = kind + "/" + name
        with self.server.lock:
            self.server.counts[key] = count = self.server.counts.get(key, 0) + 1
            busy = self.server.active.get(key, 0)
            refused = "maxconns" in options and busy >= int(options["maxconns"])
            if not refused:
                self.server.active[key] = busy + 1
        if refused:
            return self.plain(503, headers=[("Retry-After", "1")])
        self.key = key
        self.line = key
        try:
            if 0 < count - int(options.get("after", 0)) <= int(options.get("failfirst", 0)):
                return self.plain(int(options.get("failstatus", 500)), headers=self.retry_after(options))
            if "loginafter" in options and count > int(options["loginafter"]):
                return self.plain(302, headers=[("Location", "/login")])
            if kind == "static" and "swapwith" in options and count > int(options.get("swapafter", 0)):
                name = options["swapwith"]
            resource = self.static_file(name) if kind == "static" else self.generated(options)
            if resource is None:
                return self.plain(404)
            try:
                self.send_resource(name, resource, options, on, count)
            finally:
                resource.close()
        finally:
            self.release()

    @staticmethod
    def retry_after(options):
        return [("Retry-After", options["retryafter"])] if "retryafter" in options else []

    def release(self):
        """Gives back this response's maxconns slot, once."""
        key, self.key = self.key, None
        if key is not None:
            with self.server.lock:
                self.server.active[key] -= 1

    def check_token(self, options):
        """True when the URL carries a live token; otherwise replies (302 or 403) and returns False."""
        pairs = [(k, v) for k, v in parse_qsl(self.query, keep_blank_values=True) if k not in ("expires", "token")]

        def sign(expires):
            message = "%s?%s&%s" % (self.route, urlencode(pairs), expires)
            return hmac.new(SECRET, message.encode(), hashlib.sha256).hexdigest()

        if "token" not in options:
            expires = "%.3f" % (time.time() + float(options.get("ttl", 5)))
            query = urlencode(pairs + [("expires", expires), ("token", sign(expires))])
            self.plain(302, headers=[("Location", self.route + "?" + query)])
            return False
        expires = options.get("expires", "0")
        if not hmac.compare_digest(options["token"], sign(expires)) or time.time() > float(expires):
            self.plain(403)
            return False
        return True

    def send_resource(self, name, resource, options, on, count):
        etag = options.get("etag", resource.etag)
        if not etag.endswith('"'):
            etag = '"%s"' % etag
        if "etagflip" in options and count > int(options["etagflip"]):
            etag = etag[:-1] + '-changed"'
        etag = None if on("noetag") else etag
        modified = None if on("nolastmodified") else resource.last_modified

        headers = [("Content-Type", options.get("type") or mimetypes.guess_type(name)[0] or "application/octet-stream")]
        if etag:
            headers.append(("ETag", etag))
        if modified:
            headers.append(("Last-Modified", modified))
        if "disposition" in options:
            headers.append(("Content-Disposition", options["disposition"]))

        if_none_match = self.headers.get("If-None-Match")
        if if_none_match is not None:
            if etag and etag in [tag.strip() for tag in if_none_match.split(",")]:
                return self.plain(304, headers=headers[1:])
        elif modified and self.headers.get("If-Modified-Since") == modified:
            return self.plain(304, headers=headers[1:])

        misbehaves = count > int(options.get("after", 0))
        ranged = not (on("norange") or on("chunked") or on("gzip"))
        wanted = parse_range(self.headers.get("Range"), resource.size) if ranged and not (on("full200") and misbehaves) else None
        if_range = self.headers.get("If-Range")
        if wanted and if_range and (if_range.startswith("W/") or if_range not in (etag, modified)):
            wanted = None
        if wanted == "unsatisfiable":
            return self.plain(416, headers=headers[1:] + [("Content-Range", "bytes */%d" % resource.size)])

        if ranged:
            headers.append(("Accept-Ranges", "bytes"))
        first, last = wanted or (0, resource.size - 1)
        if wanted:
            if "maxrange" in options:
                last = min(last, first + max(1, int(options["maxrange"])) - 1)
            shown = first + 1 if on("badrange") and misbehaves else first
            headers.append(("Content-Range", "bytes %d-%d/%d" % (shown, last, resource.size)))
        length = last - first + 1
        if on("gzip"):
            compressed = gzip.compress(resource.read(0, resource.size), 1)
            resource.close()
            resource = Bytes(compressed)
            headers.append(("Content-Encoding", "gzip"))
        elif options.get("gzip") == "label":
            headers.append(("Content-Encoding", "gzip"))
        if on("chunked"):
            headers.append(("Transfer-Encoding", "chunked"))
        else:
            headers.append(("Content-Length", str(resource.size if on("gzip") else length)))

        status = 206 if wanted else 200
        self.record(status, *((first, last) if length else (None, None)))
        self.send_response(status)
        for key, value in headers:
            # Header bytes are sent as UTF-8 so that disposition can hold any text.
            self.send_header(key, value.replace("\r", "").replace("\n", "").encode("utf-8").decode("latin-1"))
        self.end_headers()
        if self.command != "HEAD":
            self.send_body(resource, first, resource.size if on("gzip") else length, options, on("chunked"))

    def send_body(self, resource, offset, length, options, chunked):
        rate = int(options.get("throttle", 0))
        line = int(options.get("line", 0))
        drop_after = int(options["dropafter"]) if "dropafter" in options else None
        step = max(1, min(CHUNK, rate // 20)) if rate else CHUNK
        if line:
            step = max(1, min(step, line // 20))
        started = time.monotonic()
        sent = 0
        while sent < length:
            size = min(step, length - sent)
            if drop_after is not None:
                size = min(size, drop_after - sent)
                if size <= 0:
                    self.close_connection = True
                    self.connection.shutdown(socket.SHUT_RDWR)
                    return
            data = resource.read(offset + sent, size)
            if not data:
                self.close_connection = True
                return
            sent += len(data)
            if chunked:
                data = b"%x\r\n%s\r\n" % (len(data), data)
            elif sent == length:
                # The client may act as soon as it has the last byte, so be ready for it.
                self.release()
            if line:
                # Each piece waits for its turn on the line all responses share.
                now = time.monotonic()
                with self.server.lock:
                    turn = max(self.server.lines.get(self.line, 0), now)
                    self.server.lines[self.line] = turn + len(data) / line
                time.sleep(turn - now)
            self.wfile.write(data)
            if rate:
                time.sleep(max(0, started + sent / rate - time.monotonic()))
        if chunked:
            self.release()
            self.wfile.write(b"0\r\n\r\n")


def main():
    parser = argparse.ArgumentParser(description="Loopback HTTP server for MacDM's tests")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--static", metavar="DIR")
    parser.add_argument("--log", metavar="FILE")
    parser.add_argument("--exit-with-stdin", action="store_true")
    arguments = parser.parse_args()

    server = Server(arguments.port, arguments.static, arguments.log)
    print(json.dumps({"port": server.server_port}), flush=True)
    if arguments.exit_with_stdin:
        def watch():
            while sys.stdin.buffer.read(4096):
                pass
            os._exit(0)
        threading.Thread(target=watch, daemon=True).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
