"""Self-test: python3 Tools/utp/test_utp.py"""

import json
import os
import socket
import subprocess
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import utp

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "utp.py")


class UTPTests(unittest.TestCase):
    def test_header(self):
        # Written out by hand from the diagram in BEP 29.
        packet = utp.pack(utp.STATE, 0x1234, 1, 2, 3, 0xFFFF, 7, sack=bytes([1, 0, 0, 0x80]))
        self.assertEqual(packet.hex(), "21011234" "00000001" "00000002" "00000003" "ffff0007" "0004" "01000080")
        self.assertEqual(utp.unpack(packet)["sack"], bytes([1, 0, 0, 0x80]))
        self.assertIsNone(utp.unpack(packet[:-1]))
        self.assertIsNone(utp.unpack(b"d1:ad2:id20:aaaaaaaaaaaaaaaaaaaae"))

    def test_selective_ack(self):
        self.assertEqual(utp.bits_to_numbers(bytes([1, 0, 0, 0x80]), 65534), [0, 31])
        self.assertEqual(utp.numbers_to_bits([0, 31], 65534), bytes([1, 0, 0, 0x80]))
        self.assertEqual((utp.ahead(3, 65533), utp.ahead(65533, 3)), (6, -6))

    def test_two_of_them(self):
        for listener, caller in ((("--sequence", "65500"), ()), (("--ignore", "3,9", "--withhold", "5"), ("--ignore", "7", "--withhold", "2,30"))):
            a = subprocess.Popen([sys.executable, SCRIPT, "listen", *listener], stdout=subprocess.PIPE)
            port = json.loads(a.stdout.readline())["port"]
            b = subprocess.run([sys.executable, SCRIPT, "connect", "--port", str(port), "--size", "150000", *caller],
                               stdout=subprocess.PIPE, timeout=60, check=True)
            near, far = json.loads(b.stdout), json.loads(a.communicate(timeout=60)[0])
            self.assertEqual((near["violations"], far["violations"]), ([], []))
            self.assertTrue(near["matches"] and near["ended"] and far["ended"])
            self.assertEqual(far["received"], 150000)
            self.assertEqual(near["selective_acks_seen"] > 0, bool(caller))


class LostReset(unittest.TestCase):
    def test_a_reset_may_carry_the_id_of_the_packet_it_answers(self):
        """From a host that has forgotten the connection, after its first reset was lost."""
        process = subprocess.Popen([sys.executable, SCRIPT, "listen"], stdout=subprocess.PIPE)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            try:
                sock.settimeout(10)
                sock.connect(("127.0.0.1", json.loads(process.stdout.readline())["port"]))
                sock.send(utp.pack(utp.SYN, 500, 0, 0, 1 << 20, 1, 0, b"", b""))
                answer = utp.unpack(sock.recv(4096))
                sock.send(utp.pack(utp.DATA, 501, 0, 0, 1 << 20, 2, (answer["seq"] - 1) % 65536, b"", b"abc"))
                packet = answer
                while packet["type"] != utp.DATA:
                    packet = utp.unpack(sock.recv(4096))
                sock.send(utp.pack(utp.RESET, packet["id"], 0, 0, 0, 9, packet["seq"], b"", b""))
                output, _ = process.communicate(timeout=10)
                facts = json.loads(output)
                self.assertTrue(facts["reset"])
                self.assertEqual(facts["violations"], [])
            finally:
                process.kill()
                process.wait()
                process.stdout.close()


if __name__ == "__main__":
    unittest.main()
