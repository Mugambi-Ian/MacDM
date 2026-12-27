#!/usr/bin/env python3
"""Reference implementation of Message Stream Encryption for tests (spec/13 section 15).

Standard library only, and written from the protocol description, not from the Swift code, so that
the two check each other. Talks to 127.0.0.1 only.

  mse.py vectors                       reads JSON cases from stdin, one per line, and prints every
                                       message both sides must send
  mse.py power                         reads JSON [base, exponent, modulus] in hex, prints the power
  mse.py unwrap --forward PORT         accepts encrypted connections and passes the plain bytes on
  mse.py wrap --forward PORT           accepts plain connections and passes them on encrypted; the
                                       first 68 bytes become the initial payload

unwrap and wrap print {"port": n} first, then one JSON line per handshake.
  --torrent HEX   info-hash, required    --methods N     bits to offer or accept (1 plain, 2 RC4)
  --pad N         length of all padding (default: random)
  --exit-with-stdin
"""

import argparse
import hashlib
import json
import os
import secrets
import socket
import sys
import threading

P = int("FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD"
        "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A63A36210000000000090563", 16)
PLAIN, RC4_METHOD = 1, 2


class RC4:
    def __init__(self, key, skip=1024):
        self.s = list(range(256))
        self.i = self.j = 0
        j = 0
        for i in range(256):
            j = (j + self.s[i] + key[i % len(key)]) & 255
            self.s[i], self.s[j] = self.s[j], self.s[i]
        self(bytes(skip))

    def __call__(self, data):
        s, i, j, out = self.s, self.i, self.j, bytearray(data)
        for n in range(len(out)):
            i = (i + 1) & 255
            a = s[i]
            j = (j + a) & 255
            b = s[j]
            s[i], s[j] = b, a
            out[n] ^= s[(a + b) & 255]
        self.i, self.j = i, j
        return bytes(out)


def sha1(*parts):
    return hashlib.sha1(b"".join(parts)).digest()


def xor(a, b):
    return bytes(x ^ y for x, y in zip(a, b))


def public(x):
    return pow(2, x, P).to_bytes(96, "big")


def shared(y, x):
    return pow(int.from_bytes(y, "big"), x, P).to_bytes(96, "big")


def request(secret, torrent, cipher, provide, pad, payload):
    """The initiator's second message."""
    return (sha1(b"req1", secret) + xor(sha1(b"req2", torrent), sha1(b"req3", secret))
            + cipher(bytes(8) + provide.to_bytes(4, "big") + len(pad).to_bytes(2, "big") + pad + len(payload).to_bytes(2, "big"))
            + cipher(payload))


def reply(cipher, select, pad):
    """The receiver's second message."""
    return cipher(bytes(8) + select.to_bytes(4, "big") + len(pad).to_bytes(2, "big") + pad)


def vector(case):
    get = lambda name: bytes.fromhex(case[name])
    xa, xb = int(case["xa"], 16), int(case["xb"], 16)
    ya, yb = public(xa), public(xb)
    secret = shared(yb, xa)
    assert secret == shared(ya, xb)
    a = RC4(sha1(b"keyA", secret, get("torrent")))
    b = RC4(sha1(b"keyB", secret, get("torrent")))
    out = {"secret": secret, "a1": ya + get("padA"), "b1": yb + get("padB"),
           "a2": request(secret, get("torrent"), a, case["provide"], get("padC"), get("payload")),
           "b2": reply(b, case["select"], get("padD"))}
    encrypted = case["select"] == RC4_METHOD
    out["a3"] = a(get("dataA")) if encrypted else get("dataA")
    out["b3"] = b(get("dataB")) if encrypted else get("dataB")
    return {name: value.hex() for name, value in out.items()}


class Reader:
    def __init__(self, connection):
        self.connection, self.buffer = connection, b""

    def more(self):
        data = self.connection.recv(65536)
        if not data:
            raise EOFError("closed during the handshake")
        self.buffer += data

    def take(self, count):
        while len(self.buffer) < count:
            self.more()
        data, self.buffer = self.buffer[:count], self.buffer[count:]
        return data

    def skip_to(self, mark):
        """Drops at most 512 bytes of padding and the mark."""
        while (position := self.buffer.find(mark)) < 0:
            if len(self.buffer) >= 512 + len(mark):
                raise ValueError("not synchronised")
            self.more()
        if position > 512:
            raise ValueError("too much padding")
        self.buffer = self.buffer[position + len(mark):]
        return position


def pad(options):
    return secrets.token_bytes(secrets.randbelow(513) if options.pad is None else options.pad)


def accept(connection, options, torrent):
    """The receiver's side. Returns the plain bytes so far, how to read on and how to write."""
    reader, x = Reader(connection), secrets.randbits(160)
    peer = reader.take(96)
    connection.sendall(public(x) + pad(options))
    secret = shared(peer, x)
    padding = reader.skip_to(sha1(b"req1", secret))
    if xor(reader.take(20), sha1(b"req3", secret)) != sha1(b"req2", torrent):
        raise ValueError("another torrent")
    a, b = RC4(sha1(b"keyA", secret, torrent)), RC4(sha1(b"keyB", secret, torrent))
    head = a(reader.take(14))
    if head[:8] != bytes(8):
        raise ValueError("verification")
    provide = int.from_bytes(head[8:12], "big")
    inner = int.from_bytes(head[12:14], "big")
    a(reader.take(inner))
    payload = a(reader.take(int.from_bytes(a(reader.take(2)), "big")))
    common = provide & options.methods
    if not common:
        raise ValueError("no common method")
    select = RC4_METHOD if common & RC4_METHOD else PLAIN
    connection.sendall(reply(b, select, pad(options)))
    facts = {"provide": provide, "select": select, "padding": padding, "inner": inner, "payload": payload.hex()}
    if select == PLAIN:
        a = b = lambda data: data
    return payload + a(reader.buffer), a, b, facts


def connect(connection, options, torrent, payload):
    """The initiator's side."""
    reader, x = Reader(connection), secrets.randbits(160)
    connection.sendall(public(x) + pad(options))
    secret = shared(reader.take(96), x)
    a, b = RC4(sha1(b"keyA", secret, torrent)), RC4(sha1(b"keyB", secret, torrent))
    connection.sendall(request(secret, torrent, a, options.methods, pad(options), payload))
    padding = reader.skip_to(b(bytes(8)))
    head = b(reader.take(6))
    select, inner = int.from_bytes(head[:4], "big"), int.from_bytes(head[4:], "big")
    if select not in (PLAIN, RC4_METHOD) or not select & options.methods:
        raise ValueError("bad selection")
    b(reader.take(inner))
    facts = {"provide": options.methods, "select": select, "padding": padding, "inner": inner, "payload": payload.hex()}
    if select == PLAIN:
        a = b = lambda data: data
    return b(reader.buffer), b, a, facts


def pump(source, target, change):
    try:
        while data := source.recv(65536):
            target.sendall(change(data))
    except OSError:
        pass
    for end in (source, target):
        try:
            end.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass


def bridge(near, options, torrent, lock):
    facts = {}
    try:
        near.settimeout(20)
        if options.command == "unwrap":
            start, read, write, facts = accept(near, options, torrent)
            far = socket.create_connection(("127.0.0.1", options.forward), 5)
            far.sendall(start)
            pairs = ((near, far, read), (far, near, write))
        else:
            local = Reader(near)
            greeting = local.take(68)
            far = socket.create_connection(("127.0.0.1", options.forward), 5)
            far.settimeout(20)
            start, read, write, facts = connect(far, options, torrent, greeting)
            near.sendall(start)
            far.sendall(write(local.buffer))
            pairs = ((far, near, read), (near, far, write))
        near.settimeout(None)
        far.settimeout(None)
        facts["ok"] = True
    except (OSError, ValueError, EOFError) as error:
        facts = {"ok": False, "error": str(error)}
        near.close()
        pairs = ()
    with lock:
        print(json.dumps(facts), flush=True)
    for source, target, change in pairs:
        threading.Thread(target=pump, args=(source, target, change), daemon=True).start()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["vectors", "power", "unwrap", "wrap"])
    parser.add_argument("--torrent", type=bytes.fromhex)
    parser.add_argument("--forward", type=int)
    parser.add_argument("--methods", type=int, default=3)
    parser.add_argument("--pad", type=int)
    parser.add_argument("--exit-with-stdin", action="store_true")
    options = parser.parse_args()
    if options.command == "vectors":
        for line in sys.stdin:
            print(json.dumps(vector(json.loads(line))), flush=True)
        return
    if options.command == "power":
        for line in sys.stdin:
            print("%x" % pow(*(int(value, 16) for value in json.loads(line))), flush=True)
        return

    server = socket.create_server(("127.0.0.1", 0))
    print(json.dumps({"port": server.getsockname()[1]}), flush=True)
    if options.exit_with_stdin:
        def wait():
            sys.stdin.buffer.read()
            os._exit(0)
        threading.Thread(target=wait, daemon=True).start()
    lock = threading.Lock()
    while True:
        connection, _ = server.accept()
        threading.Thread(target=bridge, args=(connection, options, options.torrent, lock), daemon=True).start()


if __name__ == "__main__":
    main()
