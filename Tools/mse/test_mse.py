"""Self-test: python3 Tools/mse/test_mse.py"""

import json
import os
import socket
import subprocess
import sys
import threading
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mse

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "mse.py")
TORRENT = bytes(range(20))


class MSETests(unittest.TestCase):
    def test_rc4_against_rfc_6229(self):
        key = bytes.fromhex("0102030405")
        self.assertEqual(mse.RC4(key, 0)(bytes(16)).hex(), "b2396305f03dc027ccc3524a0a1118a8")
        self.assertEqual(mse.RC4(key)(bytes(16)).hex(), "30abbcc7c20b01609f23ee2d5f6bb7df")

    def test_the_prime_is_a_safe_prime(self):
        for n in (mse.P, (mse.P - 1) // 2):
            self.assertTrue(all(pow(a, n - 1, n) == 1 for a in (2, 3, 5, 7, 11)))

    def start(self, *options):
        process = subprocess.Popen([sys.executable, SCRIPT, *options, "--torrent", TORRENT.hex(), "--exit-with-stdin"],
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE)

        def stop():
            process.stdin.close()
            self.assertEqual(process.wait(timeout=5), 0)
            process.stdout.close()

        self.addCleanup(stop)
        return process, json.loads(process.stdout.readline())["port"]

    def test_wrap_to_unwrap(self):
        for methods, pad in ((1, "0"), (2, "512"), (3, "17")):
            echo = socket.create_server(("127.0.0.1", 0))
            self.addCleanup(echo.close)

            def serve():
                connection, _ = echo.accept()
                with connection:
                    while data := connection.recv(4096):
                        connection.sendall(data)

            threading.Thread(target=serve, daemon=True).start()
            _, inner = self.start("unwrap", "--forward", str(echo.getsockname()[1]))
            wrap, outer = self.start("wrap", "--forward", str(inner), "--methods", str(methods), "--pad", pad)
            with socket.create_connection(("127.0.0.1", outer), 5) as client:
                sent = bytes(range(100)) * 50
                client.sendall(sent)
                got = b""
                while len(got) < len(sent):
                    got += client.recv(4096)
                self.assertEqual(got, sent)
            facts = json.loads(wrap.stdout.readline())
            self.assertEqual((facts["ok"], facts["select"]), (True, 1 if methods == 1 else 2))


if __name__ == "__main__":
    unittest.main()
