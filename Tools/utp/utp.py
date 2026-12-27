#!/usr/bin/env python3
"""Reference implementation of uTP for tests (spec/13 section 14).

Standard library only, and written from BEP 29, not from the Swift code, so that the two check each
other. Talks to 127.0.0.1 only. Simple on purpose: a fixed window and no congestion control.

  utp.py packets                 reads JSON packets from stdin, one per line, prints them in hex
  utp.py parse                   reads packets in hex, prints their fields as JSON (null: malformed)
  utp.py listen                  prints {"port": n}, accepts one connection, sends back every byte
                                 it gets, and closes when the other side does
  utp.py connect --port PORT     connects, sends --size bytes, expects them back, and closes

listen and connect print one JSON line with what they saw. "violations" lists everything in the
other side's packets that the protocol does not allow.
  --size N          bytes to send (default 200000)
  --sequence N      number of the first packet: the SYN of connect, the first data of listen
  --ignore A,B      drop the A-th and B-th data packet that arrive, once
  --withhold A,B    do not send the A-th and B-th data packet the first time
  --reset-after N   break off with a RESET after N bytes have arrived
  --exit-with-stdin

One thing is not as the diagram in BEP 29 has it, but as every common client does: the ST_STATE that
answers a SYN does not use up its number. The first data packet of the accepting side has the same.
"""

import argparse
import hashlib
import json
import os
import random
import select
import socket
import struct
import sys
import threading
import time

DATA, FIN, STATE, RESET, SYN = range(5)
HEADER = struct.Struct(">BBHIIIHH")
FIELDS = ("type", "id", "timestamp", "difference", "window", "seq", "ack")
PAYLOAD, WINDOW, TIMEOUT = 1200, 1 << 18, 0.5


def micros():
    return int(time.time() * 1e6) & 0xFFFFFFFF


def pack(kind, connection, timestamp, difference, window, seq, ack, sack=b"", payload=b""):
    head = HEADER.pack(kind * 16 + 1, 1 if sack else 0, connection, timestamp, difference, window, seq, ack)
    return head + (bytes([0, len(sack)]) + sack if sack else b"") + payload


def unpack(data):
    """The fields by name, or None."""
    if len(data) < 20:
        return None
    first, extension, *rest = HEADER.unpack_from(data)
    if first & 15 != 1 or first >> 4 > SYN:
        return None
    packet = dict(zip(FIELDS, [first >> 4] + rest), sack=b"")
    place = 20
    while extension:
        if place + 2 > len(data):
            return None
        kind, extension, length = extension, data[place], data[place + 1]
        body = data[place + 2:place + 2 + length]
        if len(body) < length:
            return None
        if kind == 1:
            if length < 4 or length % 4:
                return None
            packet["sack"] = body
        place += 2 + length
    packet["payload"] = data[place:]
    return packet


def ahead(a, b):
    """How far a comes after b on the circle of 65536 numbers; negative when before."""
    return (a - b + 0x8000) % 0x10000 - 0x8000


def bits_to_numbers(sack, ack):
    return [(ack + 2 + n) % 65536 for n in range(len(sack) * 8) if sack[n // 8] >> n % 8 & 1]


def numbers_to_bits(numbers, ack):
    places = [(number - ack - 2) % 65536 for number in numbers]
    if not places:
        return b""
    bits = bytearray((max(places) // 32 + 1) * 4)
    for place in places:
        bits[place // 8] |= 1 << place % 8
    return bytes(bits)


class Connection:
    def __init__(self, sock, address, options, syn=None):
        self.sock, self.address, self.options = sock, address, options
        self.initiator = syn is None
        self.seq = options.sequence if options.sequence is not None else (1 if self.initiator else random.randrange(65536))
        self.receive_id = random.randrange(65536) if self.initiator else (syn["id"] + 1) % 65536
        self.send_id = (self.receive_id + 1) % 65536 if self.initiator else syn["id"]
        self.ack = None if self.initiator else syn["seq"]
        self.first = self.seq
        self.difference = 0
        self.connected = not self.initiator
        self.unacked = {}      # number -> [kind, payload, time sent, passed over by later ones]
        self.early = {}        # number -> payload
        self.output = b""
        self.input = b""
        self.peer_window = 0 if self.initiator else syn["window"]
        self.peer_end = None
        self.ended = self.wants_end = self.end_sent = self.was_reset = False
        self.data_out = self.data_in = 0
        self.heard = time.time()
        self.facts = {"violations": [], "resent": 0, "selective_acks_seen": 0, "selective_acks_sent": 0, "smallest_window": 1 << 32,
                      "largest_packet": 0}
        if self.initiator:
            self.queue(SYN, b"")
        else:
            self.difference = (micros() - syn["timestamp"]) & 0xFFFFFFFF
            self.send_state()

    def violation(self, text):
        self.facts["violations"].append(text)

    # Sending

    def send(self, kind, seq, payload=b"", sack=b"", identifier=None):
        ack = self.ack if self.ack is not None else 0
        window = max(0, WINDOW - sum(map(len, self.early.values())))
        self.sock.sendto(pack(kind, self.send_id if identifier is None else identifier, micros(), self.difference, window, seq, ack, sack, payload),
                         self.address)

    def send_state(self, seq=None):
        numbers = list(self.early)
        if self.peer_end is not None and not self.ended:
            numbers.append(self.peer_end)
        sack = numbers_to_bits(numbers, self.ack)
        self.facts["selective_acks_sent"] += bool(sack)
        self.send(STATE, self.seq if seq is None else seq, sack=sack)

    def queue(self, kind, payload):
        self.unacked[self.seq] = [kind, payload, time.time(), 0]
        skip = False
        if kind == DATA:
            self.data_out += 1
            skip = self.data_out in self.options.withhold
        if not skip:
            self.send(kind, self.seq, payload, identifier=self.receive_id if kind == SYN else None)
        self.seq = (self.seq + 1) % 65536

    def resend(self, number):
        entry = self.unacked[number]
        entry[2], entry[3] = time.time(), 0
        self.facts["resent"] += 1
        self.send(entry[0], number, entry[1], identifier=self.receive_id if entry[0] == SYN else None)

    def pump(self):
        if not self.connected or self.was_reset:
            return
        while self.output:
            part = self.output[:PAYLOAD]
            used = sum(len(entry[1]) for entry in self.unacked.values())
            if used + len(part) > min(WINDOW, self.peer_window) or len(self.unacked) > 60:
                return
            self.output = self.output[len(part):]
            self.queue(DATA, part)
        if self.wants_end and not self.end_sent:
            self.end_sent = True
            self.queue(FIN, b"")

    # Receiving

    def receive(self, packet):
        self.heard = time.time()
        self.facts["largest_packet"] = max(self.facts["largest_packet"], len(packet["payload"]))
        expected = self.receive_id if packet["type"] != SYN else self.send_id
        # A host that has forgotten the connection resets it with the id of the packet it answers.
        if packet["type"] == RESET and packet["id"] == self.send_id:
            expected = self.send_id
        if packet["id"] != expected:
            return self.violation("id %d instead of %d in type %d" % (packet["id"], expected, packet["type"]))
        if packet["type"] == SYN:
            if not self.initiator:
                self.send_state(self.first)
            return
        if packet["type"] == RESET:
            self.was_reset = True
            return
        if not self.connected:
            if packet["type"] != STATE or packet["ack"] != self.first:
                return self.violation("the answer to the SYN is wrong")
            self.connected = True
            self.ack = (packet["seq"] - 1) % 65536
        self.difference = (micros() - packet["timestamp"]) & 0xFFFFFFFF
        if ahead(packet["ack"], self.seq) >= 0:
            return self.violation("acknowledges what was never sent")
        if packet["type"] == STATE and packet["payload"]:
            self.violation("a state packet with data")
        if packet["type"] == DATA and not packet["payload"]:
            self.violation("a data packet without data")
        if packet["type"] == STATE and self.peer_end is None and ahead(packet["seq"], self.ack) < -200:
            self.violation("a state packet with an old number")
        self.peer_window = packet["window"]
        self.facts["smallest_window"] = min(self.facts["smallest_window"], packet["window"])

        gone = [number for number in self.unacked if ahead(number, packet["ack"]) <= 0]
        if packet["sack"]:
            self.facts["selective_acks_seen"] += 1
            for number in bits_to_numbers(packet["sack"], packet["ack"]):
                if ahead(number, self.seq) >= 0:
                    self.violation("selectively acknowledges what was never sent")
                elif number in self.unacked:
                    gone.append(number)
        for number in gone:
            del self.unacked[number]
        for number in list(self.unacked):
            entry = self.unacked[number]
            entry[3] += sum(1 for other in gone if ahead(other, number) > 0)
            if entry[3] >= 3:
                self.resend(number)

        if packet["type"] in (DATA, FIN):
            self.receive_numbered(packet)

    def receive_numbered(self, packet):
        number = packet["seq"]
        if packet["type"] == DATA:
            self.data_in += 1
            if self.data_in in self.options.ignore:
                return
        if self.peer_end is not None and ahead(number, self.peer_end) > 0:
            return self.violation("a packet after the last one")
        if ahead(number, self.ack) > 0:
            if packet["type"] == FIN:
                self.peer_end = number
            else:
                self.early[number] = packet["payload"]
        following = (self.ack + 1) % 65536
        while following in self.early:
            self.input += self.early.pop(following)
            self.ack, following = following, (following + 1) % 65536
        if following == self.peer_end:
            self.ack, self.ended = following, True
        self.send_state()

    # Time

    def tick(self):
        for number in list(self.unacked)[:1]:
            if time.time() - self.unacked[number][2] > TIMEOUT:
                self.resend(number)
        return time.time() - self.heard < 20

    @property
    def is_done(self):
        return self.was_reset or (self.ended and self.end_sent and not self.unacked)


def run(connection, handle):
    """Until both sides are closed. `handle` looks at the input after each packet."""
    sock = connection.sock
    connection.pump()
    while not connection.is_done:
        if select.select([sock], [], [], 0.05)[0]:
            data, address = sock.recvfrom(4096)
            packet = unpack(data)
            if packet is None:
                connection.violation("malformed: " + data[:40].hex())
            elif address == connection.address:
                connection.receive(packet)
                handle()
        if not connection.tick():
            connection.violation("silence")
            break
        connection.pump()


def main():
    numbers = lambda text: {int(number) for number in text.split(",") if number}
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["packets", "parse", "listen", "connect"])
    parser.add_argument("--port", type=int)
    parser.add_argument("--size", type=int, default=200000)
    parser.add_argument("--sequence", type=int)
    parser.add_argument("--ignore", type=numbers, default=set())
    parser.add_argument("--withhold", type=numbers, default=set())
    parser.add_argument("--reset-after", type=int)
    parser.add_argument("--exit-with-stdin", action="store_true")
    options = parser.parse_args()
    if options.command == "packets":
        for line in sys.stdin:
            value = json.loads(line)
            print(pack(*(value[name] for name in FIELDS), bytes.fromhex(value["sack"]), bytes.fromhex(value["payload"])).hex(), flush=True)
        return
    if options.command == "parse":
        for line in sys.stdin:
            packet = unpack(bytes.fromhex(line.strip()))
            print(json.dumps(packet and {name: value.hex() if isinstance(value, bytes) else value for name, value in packet.items()}), flush=True)
        return

    if options.exit_with_stdin:
        def wait():
            sys.stdin.buffer.read()
            os._exit(0)
        threading.Thread(target=wait, daemon=True).start()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("127.0.0.1", 0))
    digest, count = hashlib.sha1(), 0

    if options.command == "listen":
        print(json.dumps({"port": sock.getsockname()[1]}), flush=True)
        while True:
            data, address = sock.recvfrom(4096)
            syn = unpack(data)
            if syn and syn["type"] == SYN:
                break
        connection = Connection(sock, address, options, syn)
        if syn["seq"] != 1 and syn["payload"]:
            connection.violation("a SYN with data")
        sent = None
    else:
        connection = Connection(sock, ("127.0.0.1", options.port), options)
        sent = random.Random(options.size).randbytes(options.size)
        connection.output = sent

    def handle():
        nonlocal count
        data, connection.input = connection.input, b""
        digest.update(data)
        count += len(data)
        if options.reset_after is not None and count >= options.reset_after:
            connection.send(RESET, connection.seq)
            connection.was_reset = True
            return
        if sent is None:
            connection.output += data
            connection.wants_end = connection.wants_end or connection.ended
        elif count >= len(sent):
            connection.wants_end = True

    run(connection, handle)
    # The last answer may have got lost: say it again for a moment.
    deadline = time.time() + 0.3
    while not connection.was_reset and select.select([sock], [], [], max(0, deadline - time.time()))[0]:
        packet = unpack(sock.recvfrom(4096)[0])
        if packet and packet["type"] == FIN and packet["id"] == connection.receive_id:
            connection.send_state()
    facts = dict(connection.facts, received=count, sha1=digest.hexdigest(), reset=connection.was_reset, ended=connection.ended,
                 matches=sent is None or digest.digest() == hashlib.sha1(sent).digest())
    print(json.dumps(facts), flush=True)
    # Not a normal end: that aborts while the other thread still reads stdin.
    os._exit(0)


if __name__ == "__main__":
    main()
