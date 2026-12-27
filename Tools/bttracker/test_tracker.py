"""Self-test: python3 Tools/bttracker/test_tracker.py"""

import http.client
import json
import os
import socket
import struct
import subprocess
import sys
import tempfile
import unittest
from urllib.parse import quote

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "tracker.py")
HASH = bytes(range(236, 256))


class TrackerTests(unittest.TestCase):
    def start(self, *options):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.log = os.path.join(folder.name, "log.jsonl")
        server = subprocess.Popen([sys.executable, SCRIPT, "--log", self.log, "--exit-with-stdin", *options],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)

        def stop():
            server.stdin.close()
            self.assertEqual(server.wait(timeout=5), 0)
            server.stdout.close()

        self.addCleanup(stop)
        self.ports = json.loads(server.stdout.readline())

    def http(self, peer, port, path="/announce", **fields):
        query = "info_hash=%s&peer_id=%s&port=%d&uploaded=0&downloaded=0&left=%d&compact=1&event=%s" % (
            quote(HASH, safe=""), peer * 20, port, fields.get("left", 5), fields.get("event", ""))
        connection = http.client.HTTPConnection("127.0.0.1", self.ports["http"], timeout=5)
        self.addCleanup(connection.close)
        connection.request("GET", path + "?" + query)
        response = connection.getresponse()
        return response.status, response.read(), response.getheader("Location")

    def udp(self, packet):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(2)
            sock.sendto(packet, ("127.0.0.1", self.ports["udp"]))
            return sock.recv(2048)

    def udp_announce(self, connection, peer, port, event=0):
        return self.udp(struct.pack(">QII20s20sQQQIIIiH", connection, 1, 9, HASH, peer * 20, 0, 0, 0, event, 0, 1, -1, port))

    def connect(self):
        action, transaction, connection = struct.unpack(">IIQ", self.udp(struct.pack(">QII", 0x41727101980, 0, 7)))
        self.assertEqual((action, transaction), (0, 7))
        return connection

    def test_http_and_udp_share_a_swarm(self):
        self.start("--interval", "77")
        first = self.http("a", 1000, left=0, event="started")
        self.assertEqual(first[:2], (200, b"d8:completei1e10:incompletei0e8:intervali77e5:peers0:e"))
        answer = self.udp_announce(self.connect(), b"b", 2000, 2)
        self.assertEqual(struct.unpack(">IIIII", answer[:20]), (1, 9, 77, 0, 2))
        self.assertEqual(answer[20:], b"\x7f\0\0\x01" + struct.pack(">H", 1000))
        self.http("a", 1000, event="stopped")
        self.assertIn(b"5:peers6:\x7f\0\0\x01" + struct.pack(">H", 2000), self.http("c", 3000)[1])
        with open(self.log) as file:
            entries = [json.loads(line) for line in file]
        self.assertEqual([(entry["protocol"], entry["event"], entry["port"]) for entry in entries],
                         [("http", "started", 1000), ("udp", "started", 2000), ("http", "stopped", 1000), ("http", "", 3000)])
        self.assertEqual({entry["info_hash"] for entry in entries}, {HASH.hex()})

    def test_failure(self):
        self.start("--failure", "go away")
        self.assertEqual(self.http("a", 1)[1], b"d14:failure reason7:go awaye")
        self.assertEqual(self.udp_announce(self.connect(), b"a", 1)[8:], b"go away")

    def test_options(self):
        self.start("--extra-peer", "127.0.0.1:99", "--dictionary", "--min-interval", "60")
        self.assertIn(b"12:min intervali60e5:peersld2:ip9:127.0.0.14:porti99eee", self.http("a", 1)[1])
        self.assertEqual(self.http("a", 1, path="/redirect/1")[0], 302)

    def test_unknown_connection_and_garbage(self):
        self.start("--drop", "1")
        with self.assertRaises(socket.timeout):
            self.udp(b"x" * 16)
        self.assertEqual(struct.unpack(">I", self.udp_announce(5, b"a", 1)[:4]), (3,))
        self.assertEqual(self.http("a", 0)[1], b"d14:failure reason15:invalid requeste")

    def scrape(self, *hashes, host="127.0.0.1"):
        connection = http.client.HTTPConnection(host, self.ports["http"], timeout=5)
        self.addCleanup(connection.close)
        connection.request("GET", "/scrape?" + "&".join("info_hash=" + quote(value, safe="") for value in hashes))
        response = connection.getresponse()
        return response.status, response.read()

    def test_scrape(self):
        self.start("--scrape-interval", "99")
        self.http("a", 1000, left=0)
        self.http("b", 1001, event="completed", left=0)
        self.http("c", 1002)
        other = bytes(20)
        entry = b"d8:completei2e10:downloadedi1e10:incompletei1ee"
        self.assertEqual(self.scrape(HASH, other),
                         (200, b"d5:filesd20:" + HASH + entry + b"e5:flagsd20:min_request_intervali99eee"))
        answer = self.udp(struct.pack(">QII", self.connect(), 2, 5) + HASH + other)
        self.assertEqual(struct.unpack(">IIIIIIII", answer), (2, 5, 2, 1, 1, 0, 0, 0))
        with open(self.log) as file:
            entries = [json.loads(line) for line in file]
        self.assertEqual([entry["scrape"] for entry in entries if "scrape" in entry], ["http", "udp"])
        self.assertEqual(sum("event" in entry for entry in entries), 3)

    def test_ipv6(self):
        self.start("--extra-peer", "[::1]:7")
        self.assertIn(b"6:peers618:" + bytes(15) + b"\x01\0\x07e", self.http("a", 1000)[1])
        self.start("--ipv6")
        self.assertEqual(self.scrape(HASH, host="::1"), (200, b"d5:filesdee"))

    def test_status(self):
        self.start("--status", "503")
        self.assertEqual(self.http("a", 1)[0], 503)


if __name__ == "__main__":
    unittest.main()
