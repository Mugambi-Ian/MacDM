#!/usr/bin/env python3
"""Loopback BitTorrent tracker for MacDM's tests: HTTP (BEP 3, 23) and UDP (BEP 15).
Standard library only; works with Python 3.9 and later.

    tracker.py [--log FILE] [--exit-with-stdin] [options]

The first line on stdout is JSON: {"http": 12345, "udp": 23456}. Both ports are picked freely.
--exit-with-stdin stops the tracker when its stdin closes, so it cannot outlive its parent.

  --interval N         seconds until the next announce (default 1800)
  --min-interval N     HTTP only
  --failure TEXT       refuse every announce with this reason
  --status CODE        HTTP: answer with this status and no useful body
  --silent             accept everything and never answer
  --drop N             UDP: ignore the first N packets
  --extra-peer H:P     also give out this peer; repeatable
  --dictionary         HTTP: peers as a list of dictionaries, not compact

The announce address is /announce with any query; http://127.0.0.1:PORT/redirect/N redirects N times.
Peers are remembered by info-hash and removed by event=stopped. A peer never gets its own address.

The log has one JSON object per announce, written before the answer is sent: protocol, info_hash
(hex), peer_id (hex), port, uploaded, downloaded, left, event, numwant, key, query (HTTP only).
"""

import argparse
import json
import os
import socket
import socketserver
import struct
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote_to_bytes, urlsplit

PROTOCOL_ID = 0x41727101980
EVENTS = {0: "", 1: "completed", 2: "started", 3: "stopped"}


def bencode(value):
    if isinstance(value, int):
        return b"i%de" % value
    if isinstance(value, str):
        value = value.encode()
    if isinstance(value, bytes):
        return b"%d:%s" % (len(value), value)
    if isinstance(value, list):
        return b"l" + b"".join(map(bencode, value)) + b"e"
    items = sorted((key.encode(), item) for key, item in value.items())
    return b"d" + b"".join(bencode(key) + bencode(item) for key, item in items) + b"e"


class Tracker:
    def __init__(self, options):
        self.options = options
        self.lock = threading.Lock()
        self.swarms = {}
        self.connections = set()
        self.dropped = 0
        self.extra = []
        for peer in options.extra_peer:
            host, port = peer.rsplit(":", 1)
            self.extra.append((host, int(port)))

    def log(self, entry):
        if self.options.log:
            with self.lock, open(self.options.log, "a") as file:
                file.write(json.dumps(entry) + "\n")

    def announce(self, info_hash, peer_id, host, port, left, event):
        """Returns (seeds, leechers, peers) without the asking peer."""
        with self.lock:
            swarm = self.swarms.setdefault(info_hash, {})
            if event == "stopped":
                swarm.pop(peer_id, None)
            else:
                swarm[peer_id] = (host, port, left)
            seeds = sum(1 for peer in swarm.values() if peer[2] == 0)
            peers = [(peer[0], peer[1]) for key, peer in swarm.items() if key != peer_id]
            return seeds, len(swarm) - seeds, self.extra + peers

    def compact(self, peers, limit):
        return b"".join(socket.inet_aton(host) + struct.pack(">H", port) for host, port in peers[:limit])


class HTTPHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *arguments):
        pass

    def answer(self, status, body, headers=()):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        for name, value in headers:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        tracker = self.server.tracker
        options = tracker.options
        parts = urlsplit(self.path)
        if parts.path.startswith("/redirect/"):
            count = int(parts.path.rsplit("/", 1)[1])
            target = "/redirect/%d" % (count - 1) if count > 1 else "/announce"
            return self.answer(302, b"", [("Location", target + "?" + parts.query)])
        if parts.path != "/announce":
            return self.answer(404, b"")
        # info_hash is raw bytes, which parse_qs would damage.
        query = {}
        for item in parts.query.split("&"):
            name, _, value = item.partition("=")
            query[name] = unquote_to_bytes(value)

        def number(name, default=0):
            try:
                return int(query.get(name, b"").decode())
            except ValueError:
                return default

        info_hash = query.get("info_hash", b"")
        peer_id = query.get("peer_id", b"")
        event = query.get("event", b"").decode("latin-1")
        tracker.log({
            "protocol": "http", "info_hash": info_hash.hex(), "peer_id": peer_id.hex(), "port": number("port"),
            "uploaded": number("uploaded"), "downloaded": number("downloaded"), "left": number("left"), "event": event,
            "numwant": number("numwant", -1), "key": query.get("key", b"").decode("latin-1"), "query": parts.query,
        })
        if options.silent:
            time.sleep(3600)
            return
        if options.status:
            return self.answer(options.status, b"no")
        if options.failure is not None:
            return self.answer(200, bencode({"failure reason": options.failure}))
        if len(info_hash) != 20 or len(peer_id) != 20 or not 0 < number("port") < 65536:
            return self.answer(200, bencode({"failure reason": "invalid request"}))
        seeds, leechers, peers = tracker.announce(info_hash, peer_id, self.client_address[0], number("port"), number("left"), event)
        limit = number("numwant", 50)
        body = {"interval": options.interval, "complete": seeds, "incomplete": leechers}
        if options.min_interval is not None:
            body["min interval"] = options.min_interval
        if options.dictionary:
            body["peers"] = [{"ip": host, "port": port} for host, port in peers[:limit]]
        else:
            body["peers"] = tracker.compact(peers, limit)
        self.answer(200, bencode(body))


class UDPHandler(socketserver.BaseRequestHandler):
    def handle(self):
        packet, sock = self.request
        tracker = self.server.tracker
        options = tracker.options
        with tracker.lock:
            tracker.dropped += 1
            ignored = tracker.dropped <= options.drop
        if len(packet) < 16 or ignored:
            return
        connection, action, transaction = struct.unpack(">QII", packet[:16])

        def error(text):
            sock.sendto(struct.pack(">II", 3, transaction) + text.encode(), self.client_address)

        if action == 0 and connection == PROTOCOL_ID:
            if options.silent:
                return
            new = int.from_bytes(os.urandom(8), "big")
            with tracker.lock:
                tracker.connections.add(new)
            sock.sendto(struct.pack(">IIQ", 0, transaction, new), self.client_address)
        elif action == 1 and len(packet) >= 98:
            info_hash, peer_id, downloaded, left, uploaded, event, _, key, wanted, port = struct.unpack(">20s20sQQQIIIiH", packet[16:98])
            event = EVENTS.get(event, "?")
            tracker.log({
                "protocol": "udp", "info_hash": info_hash.hex(), "peer_id": peer_id.hex(), "port": port, "uploaded": uploaded,
                "downloaded": downloaded, "left": left, "event": event, "numwant": wanted, "key": "%08X" % key,
            })
            if options.silent:
                return
            with tracker.lock:
                known = connection in tracker.connections
            if not known:
                return error("unknown connection id")
            if options.failure is not None:
                return error(options.failure)
            seeds, leechers, peers = tracker.announce(info_hash, peer_id, self.client_address[0], port, left, event)
            limit = 74 if wanted < 0 else min(wanted, 74)
            sock.sendto(struct.pack(">IIIII", 1, transaction, options.interval, leechers, seeds) + tracker.compact(peers, limit),
                        self.client_address)
        else:
            error("invalid request")


class HTTPServer(ThreadingHTTPServer):
    daemon_threads = True


class UDPServer(socketserver.ThreadingUDPServer):
    daemon_threads = True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--log")
    parser.add_argument("--exit-with-stdin", action="store_true")
    parser.add_argument("--interval", type=int, default=1800)
    parser.add_argument("--min-interval", type=int)
    parser.add_argument("--failure")
    parser.add_argument("--status", type=int)
    parser.add_argument("--silent", action="store_true")
    parser.add_argument("--drop", type=int, default=0)
    parser.add_argument("--extra-peer", action="append", default=[])
    parser.add_argument("--dictionary", action="store_true")
    tracker = Tracker(parser.parse_args())

    http = HTTPServer(("127.0.0.1", 0), HTTPHandler)
    udp = UDPServer(("127.0.0.1", 0), UDPHandler)
    for server in (http, udp):
        server.tracker = tracker
        threading.Thread(target=server.serve_forever, daemon=True).start()
    print(json.dumps({"http": http.server_address[1], "udp": udp.server_address[1]}), flush=True)
    if tracker.options.exit_with_stdin:
        sys.stdin.buffer.read()
    else:
        threading.Event().wait()


if __name__ == "__main__":
    main()
