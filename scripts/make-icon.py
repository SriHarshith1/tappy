#!/usr/bin/env python3
"""Draws Tappy's app icon ("Pip": a pixel cursor with sound waves) as 1024x1024 PNGs.

Writes the light, dark and tinted variants into App/Assets.xcassets/AppIcon.appiconset.
Standard library only. Run from the repo root:  python3 scripts/make-icon.py
"""
import struct
import zlib
from pathlib import Path

SIZE = 1024
PIXEL = 40  # one art pixel = 40x40 icon pixels; leaves a margin for iOS's rounded corners

# 20x20 art grid. X = outline, W = body, A/B/C = the three sound waves (small to large).
CURSOR = ["X.........", "XX........", "XWX.......", "XWWX......", "XWWWX.....", "XWWWWX....", "XWWWWWX...",
          "XWWWWWWX..", "XWWWWWWWX.", "XWWWWWXXXX", "XWWXWWX...", "XWX.XWWX..", "XX..XWWX..", "X....XWWX.",
          ".....XWWX.", "......XX.."]
WAVES = {"A": [(12, 3), (13, 4), (13, 5), (12, 6)],
         "B": [(14, 2), (15, 3), (15, 4), (15, 5), (15, 6), (14, 7)],
         "C": [(16, 1), (17, 2), (18, 3), (18, 4), (18, 5), (18, 6), (17, 7), (16, 8)]}

VARIANTS = {
    # file name: background, outline, body, wave colour (all waves one colour, like the chosen logo)
    "AppIcon.png": ("#EDE6FF", "#2B2140", "#FFFFFF", "#F0604F"),
    "AppIcon-Dark.png": ("#211A3D", "#0F0B22", "#FFFFFF", "#FF7A6B"),
    "AppIcon-Tinted.png": ("#000000", "#3A3A3A", "#FFFFFF", "#BDBDBD"),
}


def art():
    grid = [["."] * 20 for _ in range(20)]
    for y, row in enumerate(CURSOR):
        for x, c in enumerate(row):
            if c != ".":
                grid[y + 2][x + 2] = c
    for key, points in WAVES.items():
        for x, y in points:
            grid[y + 2][x] = key
    return grid


def rgb(hex_colour):
    return bytes(int(hex_colour[i:i + 2], 16) for i in (1, 3, 5))


def png(path, rows):
    raw = b"".join(b"\x00" + row for row in rows)
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    data = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))
    path.write_bytes(data)


def draw(colours):
    background, outline, body, wave = map(rgb, colours)
    palette = {"X": outline, "W": body, "A": wave, "B": wave, "C": wave}
    grid = art()
    # Centre the drawn part (columns 2-18, rows 3-18 after the shift) on the square.
    cols = [x for row in grid for x, c in enumerate(row) if c != "."]
    rows_used = [y for y, row in enumerate(grid) if any(c != "." for c in row)]
    width = (max(cols) - min(cols) + 1) * PIXEL
    height = (max(rows_used) - min(rows_used) + 1) * PIXEL
    ox = (SIZE - width) // 2 - min(cols) * PIXEL
    oy = (SIZE - height) // 2 - min(rows_used) * PIXEL
    out = []
    for py in range(SIZE):
        gy = (py - oy) // PIXEL
        line = bytearray()
        for px in range(SIZE):
            gx = (px - ox) // PIXEL
            c = grid[gy][gx] if 0 <= gy < 20 and 0 <= gx < 20 and py >= oy and px >= ox else "."
            line += palette.get(c, background)
        out.append(bytes(line))
    return out


def mac_icon(path, pixel=32, inset=100, radius=185):
    """macOS icon: the Pip art on a rounded lilac square with a transparent margin (macOS does not mask icons)."""
    background, outline, body, wave = map(rgb, VARIANTS["AppIcon.png"])
    palette = {"X": outline, "W": body, "A": wave, "B": wave, "C": wave}
    grid = art()
    cols = [x for row in grid for x, c in enumerate(row) if c != "."]
    used = [y for y, row in enumerate(grid) if any(c != "." for c in row)]
    ox = (SIZE - (max(cols) - min(cols) + 1) * pixel) // 2 - min(cols) * pixel
    oy = (SIZE - (max(used) - min(used) + 1) * pixel) // 2 - min(used) * pixel
    lo, hi = inset, SIZE - inset
    rows = []
    for py in range(SIZE):
        line = bytearray()
        for px in range(SIZE):
            # Inside the rounded square?
            cx = min(max(px, lo + radius), hi - radius)
            cy = min(max(py, lo + radius), hi - radius)
            inside = lo <= px < hi and lo <= py < hi and (px - cx) ** 2 + (py - cy) ** 2 <= radius ** 2
            if not inside:
                line += b"\x00\x00\x00\x00"
                continue
            gx, gy = (px - ox) // pixel, (py - oy) // pixel
            c = grid[gy][gx] if 0 <= gy < 20 and 0 <= gx < 20 and px >= ox and py >= oy else "."
            line += palette.get(c, background) + b"\xff"
        rows.append(bytes(line))
    raw = b"".join(b"\x00" + row for row in rows)
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 6, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


def main():
    import sys
    if len(sys.argv) > 2 and sys.argv[1] == "--mac":
        mac_icon(Path(sys.argv[2]))
        print("wrote", sys.argv[2])
        return
    folder = Path(__file__).resolve().parent.parent / "App" / "Assets.xcassets" / "AppIcon.appiconset"
    folder.mkdir(parents=True, exist_ok=True)
    for name, colours in VARIANTS.items():
        png(folder / name, draw(colours))
        print("wrote", folder / name)


if __name__ == "__main__":
    main()
