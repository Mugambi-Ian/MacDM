"""Self-test: python3 Tools/utp/test_utp.py"""

import json
import os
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


if __name__ == "__main__":
    unittest.main()
