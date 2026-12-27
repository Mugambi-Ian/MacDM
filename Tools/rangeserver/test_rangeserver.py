"""Self-test: python3 Tools/rangeserver/test_rangeserver.py"""

import base64
import gzip
import hashlib
import http.client
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from urllib.parse import quote, urlencode, urlsplit

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "rangeserver.py")
MIB = 1 << 20


class RangeServerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory()
        cls.static = os.path.join(cls.folder.name, "static")
        os.mkdir(cls.static)
        with open(os.path.join(cls.folder.name, "secret.txt"), "w") as file:
            file.write("outside")
        cls.log = os.path.join(cls.folder.name, "log.jsonl")
        cls.server = subprocess.Popen(
            [sys.executable, SCRIPT, "--static", cls.static, "--log", cls.log, "--exit-with-stdin"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        cls.port = json.loads(cls.server.stdout.readline())["port"]

    @classmethod
    def tearDownClass(cls):
        cls.server.stdin.close()
        assert cls.server.wait(timeout=5) == 0, "the server did not stop when stdin closed"
        cls.server.stdout.close()
        cls.folder.cleanup()

    def path(self, **options):
        return "/f/%s?%s" % (self.id().rsplit(".", 1)[1], urlencode(options))

    def get(self, path, method="GET", **headers):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=20)
        self.addCleanup(connection.close)
        connection.request(method, path, headers={key.replace("_", "-"): value for key, value in headers.items()})
        response = connection.getresponse()
        return response, response.read()

    def test_failfirst_then_success(self):
        path = self.path(size=10, failfirst=2)
        self.assertEqual([self.get(path)[0].status for _ in range(4)], [500, 500, 200, 200])

    def test_swap_serves_another_file_later(self):
        for name in ("one.txt", "two.txt"):
            with open(os.path.join(self.static, name), "w") as file:
                file.write(name)
        path = "/static/one.txt?swapafter=1&swapwith="
        self.assertEqual(self.get(path + "two.txt")[1], b"one.txt")
        self.assertEqual(self.get(path + "two.txt")[1], b"two.txt")
        self.assertEqual(self.get(path + "../secret.txt")[0].status, 404)

    def test_content_is_deterministic_and_matches_hash(self):
        size = 3 * MIB + 12345
        path = self.path(size=size, seed=7)
        response, whole = self.get(path)
        self.assertEqual((response.status, len(whole)), (200, size))
        self.assertEqual(self.get(path.replace("/f/", "/hash/"))[1].decode(), hashlib.sha256(whole).hexdigest())
        self.assertNotEqual(whole, self.get(self.path(size=size, seed=8))[1])
        for first, last in [(0, 0), (31, 33), (65535, 65536), (65530, 200000), (size - 5, size - 1), (MIB, 2 * MIB)]:
            response, part = self.get(path, Range="bytes=%d-%d" % (first, last))
            self.assertEqual(response.status, 206)
            self.assertEqual(response.getheader("Content-Range"), "bytes %d-%d/%d" % (first, last, size))
            self.assertEqual(part, whole[first:last + 1])

    def test_range_forms(self):
        path = self.path(size=100)
        whole = self.get(path)[1]
        self.assertEqual(self.get(path, Range="bytes=90-")[1], whole[90:])
        self.assertEqual(self.get(path, Range="bytes=-10")[1], whole[90:])
        self.assertEqual(self.get(path, Range="bytes=50-900")[1], whole[50:])
        self.assertEqual(self.get(path, Range="bytes=0-1,4-5")[0].status, 200)
        response, _ = self.get(path, Range="bytes=100-")
        self.assertEqual((response.status, response.getheader("Content-Range")), (416, "bytes */100"))

    def test_empty_file(self):
        self.assertEqual(self.get(self.path(size=0))[1], b"")
        response, _ = self.get(self.path(size=0), Range="bytes=0-0")
        self.assertEqual((response.status, response.getheader("Content-Range")), (416, "bytes */0"))

    def test_norange_and_full200(self):
        for option in ("norange", "full200"):
            response, body = self.get(self.path(size=1000, **{option: 1}), Range="bytes=10-19")
            self.assertEqual((response.status, len(body)), (200, 1000))

    def test_chunked(self):
        response, body = self.get(self.path(size=3 * MIB, seed=2, chunked=1), Range="bytes=0-0")
        self.assertEqual((response.status, response.getheader("Content-Length")), (200, None))
        self.assertEqual(body, self.get(self.path(size=3 * MIB, seed=2))[1])

    def test_throttle(self):
        started = time.monotonic()
        self.get(self.path(size=100000, throttle=100000))
        self.assertAlmostEqual(time.monotonic() - started, 1.0, delta=0.4)

    def test_maxconns(self):
        path = self.path(size=60000, throttle=60000, maxconns=2)
        statuses = []
        threads = [threading.Thread(target=lambda: statuses.append(self.get(path)[0])) for _ in range(5)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(sorted(r.status for r in statuses), [200, 200, 503, 503, 503])
        self.assertEqual({r.getheader("Retry-After") for r in statuses if r.status == 503}, {"1"})
        self.assertEqual(self.get(path)[0].status, 200)

    def test_dropafter(self):
        with self.assertRaises(http.client.IncompleteRead) as caught:
            self.get(self.path(size=MIB, dropafter=1000))
        self.assertEqual(len(caught.exception.partial), 1000)
        self.assertEqual(len(self.get(self.path(size=MIB, dropafter=1000), Range="bytes=0-999")[1]), 1000)

    def test_etag_and_if_range(self):
        path = self.path(size=1000, etag="v1")
        response, _ = self.get(path)
        self.assertEqual(response.getheader("ETag"), '"v1"')
        modified = response.getheader("Last-Modified")
        for value, status in [('"v1"', 206), ('"v2"', 200), ('W/"v1"', 200), (modified, 206)]:
            self.assertEqual(self.get(path, Range="bytes=5-9", If_Range=value)[0].status, status)
        self.assertEqual(self.get(path, If_None_Match='"v1"')[0].status, 304)
        self.assertEqual(self.get(path, If_Modified_Since=modified)[0].status, 304)
        weak = self.path(size=1, etag='W/"v1"')
        self.assertEqual(self.get(weak)[0].getheader("ETag"), 'W/"v1"')
        bare, _ = self.get(self.path(size=1, noetag=1, nolastmodified=1))
        self.assertEqual((bare.getheader("ETag"), bare.getheader("Last-Modified")), (None, None))

    def test_etagflip(self):
        tags = [self.get(self.path(size=10, etagflip=2))[0].getheader("ETag") for _ in range(4)]
        self.assertEqual(tags[0], tags[1])
        self.assertEqual(tags[2], tags[3])
        self.assertNotEqual(tags[1], tags[2])

    def test_badrange(self):
        response, _ = self.get(self.path(size=100, badrange=1), Range="bytes=10-19")
        self.assertEqual(response.getheader("Content-Range"), "bytes 11-19/100")

    def test_maxrange(self):
        response, body = self.get(self.path(size=100, maxrange=5), Range="bytes=10-19")
        self.assertEqual((response.status, response.getheader("Content-Range"), len(body)), (206, "bytes 10-14/100", 5))

    def test_signed_redirect_expires(self):
        first, _ = self.get(self.path(size=500, seed=3, redirect="signed", ttl=1))
        self.assertEqual(first.status, 302)
        location = first.getheader("Location")
        response, body = self.get(location, Range="bytes=0-9")
        self.assertEqual((response.status, len(body)), (206, 10))
        self.assertEqual(self.get(location.replace("size=500", "size=501"))[0].status, 403)
        time.sleep(1.2)
        self.assertEqual(self.get(location)[0].status, 403)

    def test_corrupt(self):
        good = self.get(self.path(size=100000))[1]
        bad = self.get(self.path(size=100000, corrupt=1))[1]
        self.assertEqual(len(good), len(bad))
        self.assertNotEqual(good[:16384], bad[:16384])

    def test_disposition_and_type(self):
        value = "attachment; filename*=UTF-8''na%C3%AFve%20file.zip"
        response, _ = self.get(self.path(size=1, disposition=value, type="application/zip"))
        self.assertEqual(response.getheader("Content-Disposition"), value)
        self.assertEqual(response.getheader("Content-Type"), "application/zip")

    def test_auth_cookie_status(self):
        path = self.path(size=1, auth="basic:me:pa:ss")
        self.assertEqual(self.get(path)[0].status, 401)
        token = "Basic " + base64.b64encode(b"me:pa:ss").decode()
        self.assertEqual(self.get(path, Authorization=token)[0].status, 200)
        path = self.path(size=1, cookie="session:abc")
        self.assertEqual(self.get(path)[0].status, 403)
        self.assertEqual(self.get(path, Cookie="x=1; session=abc")[0].status, 200)
        self.assertEqual(self.get(self.path(status=410))[0].status, 410)

    def test_static_files(self):
        with open(os.path.join(self.static, "a feed.xml"), "w") as file:
            file.write("<rss/>")
        path = "/static/" + quote("a feed.xml")
        response, body = self.get(path)
        self.assertEqual((response.status, body), (200, b"<rss/>"))
        self.assertIn("xml", response.getheader("Content-Type"))
        self.assertEqual(self.get(path, If_None_Match=response.getheader("ETag"))[0].status, 304)
        self.assertEqual(self.get(path, Range="bytes=1-3")[1], b"rss")
        self.assertEqual(self.get(path + "?status=500")[0].status, 500)
        for bad in ("/static/none", "/static/../secret.txt", "/static/%2e%2e/secret.txt", "/static/%2Fetc/hosts"):
            self.assertEqual(self.get(bad)[0].status, 404, bad)

    def test_compressed_replies(self):
        path = self.path(size=100000)
        plain = self.get(path)[1]
        for extra in ("", "&chunked=1"):
            response, body = self.get(path + "&gzip=1" + extra, Range="bytes=0-9", Accept_Encoding="identity")
            self.assertEqual((response.status, response.getheader("Content-Encoding")), (200, "gzip"))
            self.assertEqual(gzip.decompress(body), plain)

    def test_sign_in_page_and_retry_after(self):
        path = self.path(size=1000, loginafter=1)
        self.assertEqual(self.get(path)[0].status, 200)
        response, _ = self.get(path)
        self.assertEqual((response.status, response.getheader("Location")), (302, "/login"))
        response, _ = self.get("/login")
        self.assertEqual((response.status, response.getheader("Content-Type")), (200, "text/html; charset=utf-8"))
        path = "/f/another?" + urlencode({"size": 1000, "failfirst": 1, "failstatus": 503, "retryafter": 9})
        response, _ = self.get(path)
        self.assertEqual((response.status, response.getheader("Retry-After")), (503, "9"))
        self.assertEqual(self.get(path)[0].status, 200)

    def test_head_errors_and_log(self):
        path = self.path(size=1000)
        response, body = self.get(path, method="HEAD")
        self.assertEqual((response.getheader("Content-Length"), body), ("1000", b""))
        self.assertEqual(self.get("/nothing")[0].status, 404)
        self.assertEqual(self.get("/f/x?size=abc")[0].status, 400)
        self.get(path, Range="bytes=10-19", X_Test="yes")
        with open(self.log) as file:
            entry = [e for e in map(json.loads, file) if e["path"] == urlsplit(path).path][-1]
        self.assertEqual((entry["method"], entry["range"], entry["status"]), ("GET", "bytes=10-19", 206))
        self.assertEqual((entry["first"], entry["last"], entry["headers"]["x-test"]), (10, 19, "yes"))

    def test_many_connections_at_once(self):
        count, size = 48, 200000
        path = self.path(size=size, throttle=200000)
        barrier = threading.Barrier(count)
        results = []

        def fetch():
            barrier.wait()
            results.append(len(self.get(path)[1]))

        threads = [threading.Thread(target=fetch) for _ in range(count)]
        started = time.monotonic()
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(results, [size] * count)
        self.assertLess(time.monotonic() - started, 5)


if __name__ == "__main__":
    unittest.main()
