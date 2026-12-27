"""Independent reference for version 1 torrents (BEP 3), standard library only.

    python3 Tools/bep3/bep3.py --piece-length 65536 [--name N] [--private] [--source TAG] PATH

Prints JSON: the bencoded info dictionary as hex, and its SHA-1. Files are in byte order of their
paths. Written from the standard, without looking at the Swift code.
"""

import argparse
import hashlib
import json
import os
import sys


def encode(value):
    if isinstance(value, dict):
        body = b"".join(encode(key) + encode(value[key]) for key in sorted(value))
        return b"d" + body + b"e"
    if isinstance(value, (list, tuple)):
        return b"l" + b"".join(map(encode, value)) + b"e"
    if isinstance(value, bytes):
        return str(len(value)).encode() + b":" + value
    return b"i" + str(value).encode() + b"e"


def walk(folder):
    found = []
    for parent, _, names in os.walk(folder):
        for name in names:
            full = os.path.join(parent, name)
            found.append((os.path.relpath(full, folder).split(b"/"), full))
    return sorted(found)


def piece_hashes(paths, length):
    """SHA-1 of every `length` bytes of the files, one after the other."""
    result, rest = [], b""
    for path in paths:
        with open(path, "rb") as file:
            while data := file.read(1 << 20):
                rest += data
                while len(rest) >= length:
                    result.append(hashlib.sha1(rest[:length]).digest())
                    rest = rest[length:]
    if rest:
        result.append(hashlib.sha1(rest).digest())
    return b"".join(result)


def build(path, piece_length, name=None, private=False, source=None):
    path = os.fsencode(os.path.normpath(path))
    info = {b"name": os.fsencode(name) if name else os.path.basename(path), b"piece length": piece_length}
    if os.path.isfile(path):
        info[b"length"] = os.path.getsize(path)
        paths = [path]
    else:
        files = walk(path)
        info[b"files"] = [{b"length": os.path.getsize(full), b"path": parts} for parts, full in files]
        paths = [full for _, full in files]
    info[b"pieces"] = piece_hashes(paths, piece_length)
    if private:
        info[b"private"] = 1
    if source:
        info[b"source"] = source.encode()
    raw = encode(info)
    return {"info": raw.hex(), "v1": hashlib.sha1(raw).hexdigest()}


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--piece-length", type=int, required=True)
    parser.add_argument("--name")
    parser.add_argument("--private", action="store_true")
    parser.add_argument("--source")
    parser.add_argument("path")
    options = parser.parse_args()
    json.dump(build(options.path, options.piece_length, options.name, options.private, options.source), sys.stdout)
    print()
