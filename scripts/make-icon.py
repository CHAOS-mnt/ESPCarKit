#!/usr/bin/env python3
"""Draw the app icon as a 1024x1024 opaque PNG (standard library only).

    python3 scripts/make-icon.py            # writes ios/AppIcon.png

Upstream TDS Car Kit (d383a1b) ships no icon/asset catalog, and SwiftPM on Linux cannot compile
asset catalogs anyway; xtool takes a single PNG via `iconPath` in ios/xtool.yml.
Picture: wireless arcs over a dashboard display bar on a blue gradient.
"""
import math
import struct
import sys
import zlib
from pathlib import Path

SIZE = 1024
TOP, BOTTOM, WHITE = (12, 28, 66), (0, 122, 255), (255, 255, 255)
CENTRE = (512, 600)  # where the wireless arcs spread from


def arc(dx, dy, radius, thickness, half_angle):
    """Signed distance to an upward-facing arc with round ends."""
    if abs(math.atan2(dx, -dy)) <= half_angle:
        return abs(math.hypot(dx, dy) - radius) - thickness / 2
    ex, ey = radius * math.sin(half_angle), -radius * math.cos(half_angle)
    return min(math.hypot(dx - ex, dy - ey), math.hypot(dx + ex, dy - ey)) - thickness / 2


def rounded_box(x, y, cx, cy, half_w, half_h, radius):
    qx, qy = abs(x - cx) - half_w + radius, abs(y - cy) - half_h + radius
    return math.hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - radius


def pixel(x, y):
    t = (x + 2 * y) / (3 * SIZE)
    colour = [TOP[i] + (BOTTOM[i] - TOP[i]) * t for i in range(3)]
    dx, dy = x - CENTRE[0], y - CENTRE[1]
    d = math.hypot(dx, dy) - 44
    for radius in (130, 220, 310):
        d = min(d, arc(dx, dy, radius, 52, math.radians(46)))
    d = min(d, rounded_box(x, y, 512, 800, 300, 34, 34))
    cover = min(1.0, max(0.0, 0.5 - d))
    return bytes(int(round(colour[i] + (WHITE[i] - colour[i]) * cover)) for i in range(3))


def png(rows):
    def chunk(kind, data):
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))
    raw = b"".join(b"\x00" + row for row in rows)
    header = struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0)  # 8-bit RGB, no alpha (iOS rejects transparent icons)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")


def main():
    target = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent / "ios" / "AppIcon.png"
    rows = [b"".join(pixel(x + 0.5, y + 0.5) for x in range(SIZE)) for y in range(SIZE)]
    target.write_bytes(png(rows))
    print(f"wrote {target} ({SIZE}x{SIZE})")


if __name__ == "__main__":
    main()
