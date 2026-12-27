"""Self-test: python3 Tools/bep3/test_bep3.py"""

import hashlib
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bep3


class BEP3Tests(unittest.TestCase):
    def test_bencoding_from_the_standard(self):
        self.assertEqual(bep3.encode(b"spam"), b"4:spam")
        self.assertEqual(bep3.encode(-3), b"i-3e")
        self.assertEqual(bep3.encode([b"spam", b"eggs"]), b"l4:spam4:eggse")
        self.assertEqual(bep3.encode({b"spam": [b"a", b"b"], b"cow": b"moo"}), b"d3:cow3:moo4:spaml1:a1:bee")

    def test_info_written_out_by_hand(self):
        with tempfile.TemporaryDirectory() as folder:
            root = os.path.join(folder, "t")
            os.makedirs(os.path.join(root, "b"))
            for name, data in (("c", b"456"), ("b/x", b"3"), ("a", b"012")):
                with open(os.path.join(root, name), "wb") as file:
                    file.write(data)
            pieces = b"".join(hashlib.sha1(part).digest() for part in (b"0123", b"456"))
            wanted = (b"d5:filesl" b"d6:lengthi3e4:pathl1:aee" b"d6:lengthi1e4:pathl1:b1:xee" b"d6:lengthi3e4:pathl1:cee" b"e"
                      b"4:name1:t12:piece lengthi4e6:pieces40:" + pieces + b"e")
            result = bep3.build(root, 4)
            self.assertEqual(bytes.fromhex(result["info"]), wanted)
            self.assertEqual(result["v1"], hashlib.sha1(wanted).hexdigest())

            single = bep3.build(os.path.join(root, "a"), 4, private=True, source="S")
            self.assertEqual(bytes.fromhex(single["info"]), b"d6:lengthi3e4:name1:a12:piece lengthi4e6:pieces20:"
                             + hashlib.sha1(b"012").digest() + b"7:privatei1e6:source1:Se")


if __name__ == "__main__":
    unittest.main()
