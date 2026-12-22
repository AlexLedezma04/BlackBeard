#!/usr/bin/env python3
"""Makes assets/icons/ from assets/logos/. Run after a logo changes; needs ffmpeg.

    python3 tools/icons/make_icons.py

bb-l.jpeg gives the mark and the app icon, bb-s.jpeg gives logo-name.png.
"""
import os
import struct
import subprocess
import sys
import tempfile
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
LOGOS = os.path.join(ROOT, "assets", "logos")
OUT = os.path.join(ROOT, "assets", "icons")

# The dark of bb-l.jpeg's background, used for the icon's square.
ICON_BG = (0x13, 0x16, 0x19)


def decode(path, pix_fmt, bpp):
    """A JPEG as raw pixels: (width, height, bytes)."""
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
         "stream=width,height", "-of", "csv=p=0", path],
        check=True, capture_output=True, text=True).stdout.strip()
    w, h = (int(v) for v in probe.split(","))
    raw = subprocess.run(
        ["ffmpeg", "-v", "error", "-i", path, "-f", "rawvideo", "-pix_fmt", pix_fmt, "-"],
        check=True, capture_output=True).stdout
    assert len(raw) == w * h * bpp, path
    return w, h, raw


def write_png(path, w, h, rgba):
    def chunk(kind, data):
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    rows = b"".join(b"\x00" + rgba[y * w * 4:(y + 1) * w * 4] for y in range(h))
    data = (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows, 9))
            + chunk(b"IEND", b""))
    with open(path, "wb") as f:
        f.write(data)


def scale_png(src, dst, w, h):
    """Lanczos scale of an RGBA PNG, keeping alpha."""
    subprocess.run(
        ["ffmpeg", "-v", "error", "-y", "-i", src, "-vf",
         f"scale={w}:{h}:flags=lanczos", "-pix_fmt", "rgba", dst],
        check=True)
    # ffmpeg's PNG has extra chunks and weaker compression: re-pack it.
    raw = subprocess.run(
        ["ffmpeg", "-v", "error", "-i", dst, "-f", "rawvideo", "-pix_fmt", "rgba", "-"],
        check=True, capture_output=True).stdout
    write_png(dst, w, h, raw)


def ramp(v, lo, hi):
    """0..255, rising from lo to hi: anti-aliased edges stay smooth."""
    if v <= lo:
        return 0
    if v >= hi:
        return 255
    return (v - lo) * 255 // (hi - lo)


def bbox(w, h, alpha, threshold=128):
    xs, ys = [], []
    for y in range(h):
        row = alpha[y * w:(y + 1) * w]
        hits = [x for x, a in enumerate(row) if a >= threshold]
        if hits:
            xs += (hits[0], hits[-1])
            ys.append(y)
    return min(xs), min(ys), max(xs) + 1, max(ys) + 1


def square_crop(w, h, alpha, box, margin):
    """The mark's box grown to a square with `margin` (a fraction) around it."""
    x0, y0, x1, y1 = box
    side = int(max(x1 - x0, y1 - y0) * (1 + 2 * margin))
    cx, cy = (x0 + x1) // 2, (y0 + y1) // 2
    sx, sy = cx - side // 2, cy - side // 2
    out = bytearray(side * side)
    for y in range(side):
        yy = sy + y
        if 0 <= yy < h:
            for x in range(side):
                xx = sx + x
                if 0 <= xx < w:
                    out[y * side + x] = alpha[yy * w + xx]
    return side, bytes(out)


def white_rgba(alpha):
    out = bytearray(len(alpha) * 4)
    for i, a in enumerate(alpha):
        out[i * 4:i * 4 + 4] = bytes((255, 255, 255, a))
    return bytes(out)


def make_mark(tmp):
    """bb-l.jpeg: white mark on dark → white on transparent, square."""
    w, h, gray = decode(os.path.join(LOGOS, "bb-l.jpeg"), "gray", 1)
    alpha = bytes(ramp(v, 40, 220) for v in gray)
    side, cropped = square_crop(w, h, alpha, bbox(w, h, alpha), 0.02)
    src = os.path.join(tmp, "mark-full.png")
    write_png(src, side, side, white_rgba(cropped))
    return src, side


def rounded_square(size, radius, color, mark_rgba, mark_size):
    """The icon: `color` rounded square with the mark centered on it."""
    out = bytearray(size * size * 4)
    off = (size - mark_size) // 2
    for y in range(size):
        for x in range(size):
            # Coverage of the rounded corner, anti-aliased over one pixel.
            dx = max(radius - x - 0.5, x + 0.5 - (size - radius), 0)
            dy = max(radius - y - 0.5, y + 0.5 - (size - radius), 0)
            dist = (dx * dx + dy * dy) ** 0.5
            cover = min(max(radius - dist + 0.5, 0.0), 1.0)
            r, g, b = color
            mx, my = x - off, y - off
            if 0 <= mx < mark_size and 0 <= my < mark_size:
                ma = mark_rgba[(my * mark_size + mx) * 4 + 3] / 255
                r, g, b = (int(c + (255 - c) * ma) for c in (r, g, b))
            i = (y * size + x) * 4
            out[i:i + 4] = bytes((r, g, b, int(cover * 255 + 0.5)))
    return bytes(out)


def read_png_rgba(path):
    raw = subprocess.run(
        ["ffmpeg", "-v", "error", "-i", path, "-f", "rawvideo", "-pix_fmt", "rgba", "-"],
        check=True, capture_output=True).stdout
    return raw


def write_ico(path, pngs):
    """ICO with PNG entries (Vista and later read them)."""
    head = struct.pack("<HHH", 0, 1, len(pngs))
    entries, body = b"", b""
    offset = 6 + 16 * len(pngs)
    for size, data in pngs:
        dim = 0 if size >= 256 else size
        entries += struct.pack("<BBBBHHII", dim, dim, 0, 0, 1, 32, len(data), offset + len(body))
        body += data
    with open(path, "wb") as f:
        f.write(head + entries + body)


ICNS_TYPES = {16: b"icp4", 32: b"icp5", 64: b"icp6", 128: b"ic07", 256: b"ic08", 512: b"ic09", 1024: b"ic10"}


def write_icns(path, pngs):
    body = b"".join(ICNS_TYPES[s] + struct.pack(">I", len(d) + 8) + d for s, d in pngs)
    with open(path, "wb") as f:
        f.write(b"icns" + struct.pack(">I", len(body) + 8) + body)


def make_logo_name(tmp):
    """bb-s.jpeg: black on light → white on transparent, cropped to the art."""
    w, h, gray = decode(os.path.join(LOGOS, "bb-s.jpeg"), "gray", 1)
    alpha = bytes(ramp(255 - v, 40, 220) for v in gray)
    x0, y0, x1, y1 = bbox(w, h, alpha)
    m = 8
    x0, y0, x1, y1 = max(x0 - m, 0), max(y0 - m, 0), min(x1 + m, w), min(y1 + m, h)
    cw, ch = x1 - x0, y1 - y0
    cropped = b"".join(alpha[y * w + x0:y * w + x1] for y in range(y0, y1))
    src = os.path.join(tmp, "logo-name-full.png")
    write_png(src, cw, ch, white_rgba(cropped))
    # 256 px wide is plenty for an About screen and keeps the exe small.
    out_w = 256
    out_h = round(ch * out_w / cw)
    scale_png(src, os.path.join(OUT, "logo-name.png"), out_w, out_h)


def main():
    os.makedirs(OUT, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        mark_src, _ = make_mark(tmp)
        scale_png(mark_src, os.path.join(OUT, "mark.png"), 256, 256)

        master = 1024
        mark_size = int(master * 0.80)
        mark_scaled = os.path.join(tmp, "mark-icon.png")
        scale_png(mark_src, mark_scaled, mark_size, mark_size)
        icon = rounded_square(master, int(master * 0.18), ICON_BG, read_png_rgba(mark_scaled), mark_size)
        master_path = os.path.join(OUT, "icon-1024.png")
        write_png(master_path, master, master, icon)

        sizes = [16, 24, 32, 48, 64, 128, 256, 512]
        for s in sizes:
            scale_png(master_path, os.path.join(OUT, f"icon-{s}.png"), s, s)

        def png(s):
            with open(os.path.join(OUT, f"icon-{s}.png"), "rb") as f:
                return f.read()

        write_ico(os.path.join(OUT, "blackbeard.ico"), [(s, png(s)) for s in [16, 24, 32, 48, 64, 128, 256]])
        write_icns(os.path.join(OUT, "blackbeard.icns"), [(s, png(s)) for s in sorted(ICNS_TYPES)])
        make_logo_name(tmp)

    for name in sorted(os.listdir(OUT)):
        print(f"{os.path.getsize(os.path.join(OUT, name)):>8}  assets/icons/{name}")


if __name__ == "__main__":
    sys.exit(main())
