#!/usr/bin/env python3
"""Draws the toolbar icons (a down arrow over a tray) with the standard library only."""
import pathlib
import struct
import zlib

SIZES = (16, 32, 48, 128)


def inside(x, y):
    """Colour at a point of the unit square: None, the background or the glyph."""
    radius = 0.22
    cx = min(max(x, radius), 1 - radius)
    cy = min(max(y, radius), 1 - radius)
    if (x - cx) ** 2 + (y - cy) ** 2 > radius ** 2:
        return None
    shaft = 0.43 <= x <= 0.57 and 0.18 <= y <= 0.46
    head = 0.44 <= y <= 0.65 and abs(x - 0.5) <= (0.65 - y) * 1.15
    tray = 0.22 <= x <= 0.78 and 0.71 <= y <= 0.80
    sides = (0.22 <= x <= 0.31 or 0.69 <= x <= 0.78) and 0.60 <= y <= 0.80
    if shaft or head or tray or sides:
        return (255, 255, 255)
    return (int(40 - 20 * y), int(140 - 50 * y), int(250 - 40 * y))


def png(size, samples=4):
    rows = bytearray()
    for py in range(size):
        rows.append(0)
        for px in range(size):
            hits = []
            for sy in range(samples):
                for sx in range(samples):
                    colour = inside((px + (sx + 0.5) / samples) / size, (py + (sy + 0.5) / samples) / size)
                    if colour:
                        hits.append(colour)
            if hits:
                rows += bytes(sum(c[i] for c in hits) // len(hits) for i in range(3))
                rows.append(255 * len(hits) // samples ** 2)
            else:
                rows += bytes(4)

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    header = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(bytes(rows), 9)) + chunk(b"IEND", b"")


if __name__ == "__main__":
    folder = pathlib.Path(__file__).resolve().parent.parent / "icons"
    folder.mkdir(exist_ok=True)
    for size in SIZES:
        (folder / f"icon{size}.png").write_bytes(png(size))
