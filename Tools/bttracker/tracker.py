#!/usr/bin/env python3
"""Loopback BitTorrent tracker for MacDM's tests: HTTP (BEP 3, 7, 23), UDP (BEP 15), scrape (BEP 48).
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
  --extra-peer H:P     also give out this peer; repeatable; IPv6 as [::1]:P
  --ipv6               listen on ::1 instead of 127.0.0.1
  --scrape-interval N  HTTP: ask for this many seconds between scrapes
  --no-scrape          HTTP: scrape is not found; UDP: refused
  --dictionary         HTTP: peers as a list of dictionaries, not compact

The announce address is /announce with any query; http://127.0.0.1:PORT/redirect/N redirects N times.
Peers are remembered by info-hash and removed by event=stopped. A peer never gets its own address.
IPv6 peers are those that ask over IPv6 and those that name an address with ipv6= (BEP 7). HTTP gives
them out as peers6. UDP gives out only the family it is asked over.

/scrape and UDP action 2 tell seeds, leechers, and how often event=completed came, for known torrents.

The log has one JSON object per announce, written before the answer is sent: protocol, info_hash
(hex), peer_id (hex), port, uploaded, downloaded, left, event, numwant, key, query (HTTP only).
A scrape is logged as {"scrape": "http" or "udp", "info_hashes": [hex, ...], "path": HTTP only}.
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
    items = sorted((key.encode() if isinstance(key, str) else key, item) for key, item in value.items())
    return b"d" + b"".join(bencode(key) + bencode(item) for key, item in items) + b"e"


class Tracker:
    def __init__(self, options):
        self.options = options
        self.lock = threading.Lock()
        self.swarms = {}
        self.completed = {}
        self.connections = set()
        self.dropped = 0
        self.extra = []
        for peer in options.extra_peer:
            host, port = peer.rsplit(":", 1)
            self.extra.append((host.strip("[]"), int(port)))

    def log(self, entry):
        if self.options.log:
            with self.lock, open(self.options.log, "a") as file:
                file.write(json.dumps(entry) + "\n")

    def announce(self, info_hash, peer_id, host, port, left, event, ipv6=None):
        """Returns (seeds, leechers, peers) without the asking peer."""
        with self.lock:
            swarm = self.swarms.setdefault(info_hash, {})
            if event == "stopped":
                swarm.pop(peer_id, None)
            else:
                swarm[peer_id] = (host, port, left, ipv6)
            if event == "completed":
                self.completed[info_hash] = self.completed.get(info_hash, 0) + 1
            seeds = sum(1 for peer in swarm.values() if peer[2] == 0)
            others = [peer for key, peer in swarm.items() if key != peer_id]
            peers = [(peer[0], peer[1]) for peer in others] + [(peer[3], peer[1]) for peer in others if peer[3]]
            return seeds, len(swarm) - seeds, self.extra + peers

    def scrape(self, info_hash):
        """(seeds, completed, leechers), or None for a torrent nobody has announced."""
        with self.lock:
            swarm = self.swarms.get(info_hash)
            if swarm is None:
                return None
            seeds = sum(1 for peer in swarm.values() if peer[2] == 0)
            return seeds, self.completed.get(info_hash, 0), len(swarm) - seeds

    def compact(self, peers, limit, family=socket.AF_INET):
        chosen = [peer for peer in peers if (":" in peer[0]) == (family == socket.AF_INET6)]
        return b"".join(socket.inet_pton(family, host) + struct.pack(">H", port) for host, port in chosen[:limit])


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
        if parts.path == "/scrape" and not options.no_scrape:
            return self.scrape(parts)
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
        ipv6 = query.get("ipv6", b"").decode("latin-1") or None
        seeds, leechers, peers = tracker.announce(info_hash, peer_id, self.client_address[0], number("port"), number("left"), event, ipv6)
        limit = number("numwant", 50)
        body = {"interval": options.interval, "complete": seeds, "incomplete": leechers}
        if options.min_interval is not None:
            body["min interval"] = options.min_interval
        if options.dictionary:
            body["peers"] = [{"ip": host, "port": port} for host, port in peers[:limit]]
        else:
            body["peers"] = tracker.compact(peers, limit)
            peers6 = tracker.compact(peers, limit, socket.AF_INET6)
            if peers6:
                body["peers6"] = peers6
        self.answer(200, bencode(body))

    def scrape(self, parts):
        tracker = self.server.tracker
        items = [item.partition("=") for item in parts.query.split("&")]
        hashes = [unquote_to_bytes(value) for name, _, value in items if name == "info_hash"]
        tracker.log({"scrape": "http", "info_hashes": [value.hex() for value in hashes], "path": self.path})
        if tracker.options.failure is not None:
            return self.answer(200, bencode({"failure reason": tracker.options.failure}))
        files = {}
        for info_hash in hashes:
            counts = tracker.scrape(info_hash)
            if counts:
                files[info_hash] = {"complete": counts[0], "downloaded": counts[1], "incomplete": counts[2]}
        body = {"files": files}
        if tracker.options.scrape_interval is not None:
            body["flags"] = {"min_request_interval": tracker.options.scrape_interval}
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
            sock.sendto(struct.pack(">IIIII", 1, transaction, options.interval, leechers, seeds)
                        + tracker.compact(peers, limit, sock.family), self.client_address)
        elif action == 2 and (len(packet) - 16) % 20 == 0 and len(packet) > 16:
            hashes = [packet[start:start + 20] for start in range(16, len(packet), 20)]
            tracker.log({"scrape": "udp", "info_hashes": [value.hex() for value in hashes]})
            with tracker.lock:
                known = connection in tracker.connections
            if not known:
                return error("unknown connection id")
            if options.no_scrape:
                return error("no scrape here")
            counts = [tracker.scrape(value) or (0, 0, 0) for value in hashes]
            sock.sendto(struct.pack(">II", 2, transaction) + b"".join(struct.pack(">III", *item) for item in counts), self.client_address)
        else:
            error("invalid request")


class HTTPServer(ThreadingHTTPServer):
    daemon_threads = True


class UDPServer(socketserver.ThreadingUDPServer):
    daemon_threads = True


class HTTPServer6(HTTPServer):
    address_family = socket.AF_INET6


class UDPServer6(UDPServer):
    address_family = socket.AF_INET6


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
    parser.add_argument("--ipv6", action="store_true")
    parser.add_argument("--scrape-interval", type=int)
    parser.add_argument("--no-scrape", action="store_true")
    tracker = Tracker(parser.parse_args())

    if tracker.options.ipv6:
        http, udp = HTTPServer6(("::1", 0), HTTPHandler), UDPServer6(("::1", 0), UDPHandler)
    else:
        http, udp = HTTPServer(("127.0.0.1", 0), HTTPHandler), UDPServer(("127.0.0.1", 0), UDPHandler)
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
