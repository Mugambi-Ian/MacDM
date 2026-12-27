"""Self-test: python3 Tools/bep52/test_bep52.py"""

import hashlib
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bep52

BLOCK = bep52.BLOCK


def sha(data):
    return hashlib.sha256(data).digest()


class BEP52Tests(unittest.TestCase):
    def test_bencode(self):
        self.assertEqual(bep52.bencode({b"b": [1, b"xy"], b"a": {}}), b"d1:ade1:bli1e2:xyee")

    def test_trees_written_out_by_hand(self):
        a, b, c = (bytes([value]) * BLOCK for value in b"abc")
        self.assertEqual(bep52.tree(b"short")[-1], [sha(b"short")])
        self.assertEqual(bep52.tree(a)[-1], [sha(a)])
        self.assertEqual(bep52.tree(a + b"b")[-1], [sha(sha(a) + sha(b"b"))])
        # The fourth leaf is 32 zero bytes, not the hash of nothing or of zeros.
        self.assertEqual(bep52.tree(a + b + c)[-1], [sha(sha(sha(a) + sha(b)) + sha(sha(c) + bytes(32)))])

    def test_layers_and_padding(self):
        with tempfile.TemporaryDirectory() as folder:
            os.makedirs(os.path.join(folder, "t", "sub"))
            for name, size in (("a", 2 * BLOCK), ("b", 2 * BLOCK + 1), ("empty", 0), ("sub/c", 5)):
                with open(os.path.join(folder, "t", name), "wb") as file:
                    file.write(b"x" * size)
            result = bep52.build(os.path.join(folder, "t"), "hybrid", 2 * BLOCK)
            # Only b is longer than a piece; its second piece is one short block and one zero leaf.
            self.assertEqual(len(result["layers"]), 1)
            full, block = sha(sha(b"x" * BLOCK) * 2), sha(sha(b"x") + bytes(32))
            self.assertEqual(list(result["layers"].items()), [(sha(full + block).hex(), (full + block).hex())])
            info = bytes.fromhex(result["info"])
            self.assertEqual(info.count(b"4:attr1:p"), 1)
            self.assertEqual(result["v1"], hashlib.sha1(info).hexdigest())
            self.assertEqual(result["v2"], hashlib.sha256(info).hexdigest())
            self.assertIn(b"6:lengthi%de4:pathl4:.pad" % (2 * BLOCK - 1), info)


if __name__ == "__main__":
    unittest.main()
