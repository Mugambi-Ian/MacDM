#!/usr/bin/env python3
"""Reference for version 2 and hybrid torrents (BEP 52, spec/13 section 17) for tests.

Standard library only, and written from the published description, not from the Swift code, so that
the two check each other. Touches nothing but the files it is given.

  bep52.py build --version 2|hybrid --piece-length N [--name NAME] [--private] PATH
        prints JSON: "torrent" and "info" (hex), "v1" and "v2" (info-hashes), "files" (path, length,
        pieces root), and "layers" (by root)
  bep52.py tree --leaves N,N,...
        prints JSON: for each number of bytes, the root of the tree over that many bytes 0x61

Everything here is done the slow and obvious way: trees are filled up with zero leaves in full.
"""

import argparse
import hashlib
import json
import os
import sys

BLOCK = 16 * 1024


def bencode(value):
    if isinstance(value, int):
        return b"i%de" % value
    if isinstance(value, bytes):
        return b"%d:%s" % (len(value), value)
    if isinstance(value, list):
        return b"l" + b"".join(bencode(item) for item in value) + b"e"
    return b"d" + b"".join(bencode(key) + bencode(value[key]) for key in sorted(value)) + b"e"


def sha256(data):
    return hashlib.sha256(data).digest()


def tree(data):
    """All layers of the tree over data, blocks first."""
    leaves = [sha256(data[start:start + BLOCK]) for start in range(0, len(data), BLOCK)]
    while len(leaves) & (len(leaves) - 1):
        leaves.append(bytes(32))
    layers = [leaves]
    while len(layers[-1]) > 1:
        below = layers[-1]
        layers.append([sha256(below[i] + below[i + 1]) for i in range(0, len(below), 2)])
    return layers


def contents(path):
    """(components, data) of every file, in the order of the file tree."""
    if os.path.isfile(path):
        with open(path, "rb") as file:
            return [([], file.read())]
    result = []
    for name in sorted(os.listdir(path)):
        for components, data in contents(os.path.join(path, name)):
            result.append(([name] + components, data))
    return result


def build(path, version, piece_length, name=None, private=False):
    path = os.fsencode(path)
    name = os.path.basename(os.path.normpath(path)) if name is None else os.fsencode(name)
    single = os.path.isfile(path)
    files = [(components or [name], data) for components, data in contents(path)]
    info = {b"name": name, b"piece length": piece_length, b"meta version": 2, b"file tree": {}}
    layers = {}
    described = []
    for components, data in files:
        entry = {b"length": len(data)}
        if data:
            levels = tree(data)
            entry[b"pieces root"] = levels[-1][0]
            if len(data) > piece_length:
                height = 0
                while BLOCK << height < piece_length:
                    height += 1
                used = -(-len(data) // piece_length)
                layers[levels[-1][0]] = b"".join(levels[height][:used])
        folder = info[b"file tree"]
        for component in components:
            folder = folder.setdefault(component, {})
        folder[b""] = entry
        described.append({"path": [os.fsdecode(part) for part in components], "length": len(data),
                          "root": entry.get(b"pieces root", b"").hex()})
    if version == "hybrid":
        stream = b""
        listed = []
        for components, data in files:
            gap = -len(stream) % piece_length
            if data and gap:
                listed.append({b"attr": b"p", b"length": gap, b"path": [b".pad", b"%d" % gap]})
                stream += bytes(gap)
            listed.append({b"length": len(data), b"path": components})
            stream += data
        if single:
            info[b"length"] = len(stream)
        else:
            info[b"files"] = listed
        info[b"pieces"] = b"".join(hashlib.sha1(stream[start:start + piece_length]).digest()
                                   for start in range(0, len(stream), piece_length))
    if private:
        info[b"private"] = 1
    raw = bencode(info)
    return {
        "torrent": bencode({b"info": info, b"piece layers": layers}).hex(),
        "info": raw.hex(),
        "v1": hashlib.sha1(raw).hexdigest() if version == "hybrid" else None,
        "v2": hashlib.sha256(raw).hexdigest(),
        "files": described,
        "layers": {root.hex(): layer.hex() for root, layer in layers.items()},
    }


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    command = commands.add_parser("build")
    command.add_argument("--version", choices=["2", "hybrid"], required=True)
    command.add_argument("--piece-length", type=int, required=True)
    command.add_argument("--name")
    command.add_argument("--private", action="store_true")
    command.add_argument("path")
    command = commands.add_parser("tree")
    command.add_argument("--leaves", required=True)
    options = parser.parse_args()
    if options.command == "build":
        result = build(options.path, options.version, options.piece_length, options.name, options.private)
    else:
        result = [tree(b"a" * int(size))[-1][0].hex() for size in options.leaves.split(",")]
    json.dump(result, sys.stdout)
    print()


if __name__ == "__main__":
    main()
