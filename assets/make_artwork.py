#!/usr/bin/env python3
"""Draws the README banner and the GitHub social preview in the app's Xbox One dashboard style.

Usage: python3 make_artwork.py <out_dir>
Writes banner.png (1280x400 shown, rendered at 2x) and social-preview.png (1280x640, GitHub's size).
Fonts: Inter from docs/fonts.
"""
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
FONTS = ROOT / "docs" / "fonts"

CHARCOAL = (27, 29, 31)
SLATE = (42, 45, 49)
SLATE_DK = (35, 37, 40)
GREEN = (16, 124, 16)
GREEN_TOP = (30, 154, 30)
GREEN_HI = (63, 179, 55)
RED = (142, 42, 46)
WHITE = (255, 255, 255)
MUTED = (154, 160, 166)
SOFT = (201, 205, 209)
PARTS = [((122, 128, 136), 41984), ((16, 124, 16), 373760), ((45, 125, 210), 40960),
         ((217, 162, 27), 12288), ((200, 100, 42), 7168)]


def font(name, size):
    return ImageFont.truetype(str(FONTS / f"{name}.ttf"), size)


def vgradient(draw, box, top, bottom):
    x0, y0, x1, y1 = box
    for y in range(int(y0), int(y1)):
        t = (y - y0) / max(1, (y1 - y0))
        c = tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3))
        draw.line([(x0, y), (x1 - 1, y)], fill=c)


def platter(draw, cx, cy, r, width, colour=WHITE):
    draw.ellipse([cx - r, cy - r, cx + r, cy + r], outline=colour, width=width)
    d = r * 0.29
    draw.ellipse([cx - d, cy - d, cx + d, cy + d], fill=colour)


def usb(draw, x, y, s, colour):
    # simple USB stick glyph
    draw.rectangle([x, y + s * 0.30, x + s * 0.55, y + s], outline=colour, width=max(2, int(s * 0.09)))
    draw.rectangle([x + s * 0.12, y, x + s * 0.43, y + s * 0.30], outline=colour, width=max(2, int(s * 0.09)))


def plus(draw, x, y, s, colour):
    w = max(2, int(s * 0.12))
    draw.rectangle([x + s / 2 - w / 2, y, x + s / 2 + w / 2, y + s], fill=colour)
    draw.rectangle([x, y + s / 2 - w / 2, x + s, y + s / 2 + w / 2], fill=colour)


def check(draw, x, y, s, colour):
    w = max(2, int(s * 0.13))
    draw.line([(x + s * 0.05, y + s * 0.55), (x + s * 0.38, y + s * 0.86), (x + s * 0.98, y + s * 0.18)],
              fill=colour, width=w, joint="curve")


def tile(draw, box, colour, label, sub=None, icon=None, scale=1.0, gradient=False):
    x0, y0, x1, y1 = box
    if gradient:
        vgradient(draw, box, GREEN_TOP, (14, 107, 14))
    else:
        draw.rectangle(box, fill=colour)
    pad = 16 * scale
    f = font("InterDisplay-SemiBold", int(17 * scale))
    if sub:
        fs = font("Inter-Regular", int(12.5 * scale))
        draw.text((x0 + pad, y1 - pad - 14 * scale), sub, font=fs, fill=(220, 236, 220) if gradient else MUTED)
        draw.text((x0 + pad, y1 - pad - 36 * scale), label, font=f, fill=WHITE)
    else:
        draw.text((x0 + pad, y1 - pad - 20 * scale), label, font=f, fill=WHITE)
    if icon:
        icon(draw, x0 + pad, y0 + pad)


def tile_grid(draw, ox, oy, cell, gap, s):
    """The home screen's tile layout: a 2x2 hero plus 1x1 tiles."""
    def box(c, r, w=1, h=1):
        return (ox + c * (cell + gap), oy + r * (cell + gap),
                ox + c * (cell + gap) + w * cell + (w - 1) * gap, oy + r * (cell + gap) + h * cell + (h - 1) * gap)

    hero = box(0, 0, 2, 2)
    hx0, hy0, hx1, hy1 = hero
    f = font("InterDisplay-Light", int(30 * s))
    vgradient(draw, (hx0, hy0, hx1 + 1, hy1 + 1), GREEN_TOP, (14, 107, 14))
    platter(draw, hx0 + 30 * s + 34 * s, hy0 + 30 * s + 34 * s, 34 * s, int(7.5 * s))
    draw.text((hx0 + 18 * s, hy1 - 88 * s), "Upgrade to a", font=f, fill=WHITE)
    draw.text((hx0 + 18 * s, hy1 - 52 * s), "bigger drive", font=f, fill=WHITE)

    g = GREEN_HI
    tile(draw, box(2, 0, 2, 1), SLATE, "Build a new drive", "No original needed",
         lambda d, x, y: plus(d, x, y, 30 * s, g), s)
    tile(draw, box(2, 1), SLATE, "Fix GUIDs", None, lambda d, x, y: check(d, x, y, 30 * s, g), s)
    tile(draw, box(3, 1), SLATE, "USB update", None, lambda d, x, y: usb(d, x, y, 32 * s, g), s)
    tile(draw, box(0, 2), SLATE, "Restore", None, None, s)
    tile(draw, box(1, 2), SLATE, "Check", None, None, s)
    tile(draw, box(2, 2), RED, "Wipe a drive", None, None, s)
    tile(draw, box(3, 2), SLATE_DK, "Back up", None, None, s)
    return box(3, 2)[2], box(3, 2)[3]


def partition_bar(draw, x, y, w, h):
    total = sum(max(mb, 26000) for _, mb in PARTS)
    cx = x
    for colour, mb in PARTS:
        seg = w * max(mb, 26000) / total
        draw.rectangle([cx, y, cx + seg - 3, y + h], fill=colour)
        cx += seg


def headline(draw, x, y, s, title_size, tagline, tag_size, show_bar=True, max_w=None):
    # app mark + name
    platter(draw, x + 11 * s, y + 11 * s, 11 * s, max(2, int(2.6 * s)), GREEN_HI)
    draw.text((x + 32 * s, y + 1 * s), "Xbox One HDD Tool", font=font("InterDisplay-SemiBold", int(15 * s)), fill=SOFT)
    ft = font("InterDisplay-ExtraLight", int(title_size * s))
    ty = y + 44 * s
    draw.text((x - 4 * s, ty), "Xbox One", font=ft, fill=WHITE)
    draw.text((x - 4 * s, ty + title_size * 1.02 * s), "HDD Tool", font=ft, fill=WHITE)
    by = ty + title_size * 2.2 * s
    draw.rectangle([x, by, x + 64 * s, by + 4 * s], fill=GREEN_HI)
    fy = by + 26 * s
    fl = font("Inter-Light", int(tag_size * s))
    for i, line in enumerate(tagline):
        draw.text((x, fy + i * tag_size * 1.45 * s), line, font=fl, fill=SOFT)
    end = fy + len(tagline) * tag_size * 1.45 * s
    if show_bar and max_w:
        partition_bar(draw, x, end + 22 * s, max_w, 8 * s)
        draw.text((x, end + 38 * s), "Same layout and GUIDs as a factory drive",
                  font=font("Inter-Regular", int(12 * s)), fill=MUTED)


def social(out):
    s = 2
    W, H = 1280 * s, 640 * s
    im = Image.new("RGB", (W, H), CHARCOAL)
    d = ImageDraw.Draw(im)
    tile_grid(d, 664 * s, 92 * s, 128 * s, 8 * s, s)
    headline(d, 80 * s, 96 * s, s, 92, ["Upgrade, build and repair Xbox One", "internal drives on Windows."], 23,
             show_bar=True, max_w=470 * s)
    d.text((80 * s, 560 * s), "For Windows 10 and 11. Not affiliated with Microsoft.",
           font=font("Inter-Regular", int(13 * s)), fill=(111, 117, 123))
    im.resize((1280, 640), Image.LANCZOS).save(out / "social-preview.png", optimize=True)


def banner(out):
    s = 2
    W, H = 1280 * s, 400 * s
    im = Image.new("RGB", (W, H), CHARCOAL)
    d = ImageDraw.Draw(im)
    tile_grid(d, 784 * s, 40 * s, 100 * s, 8 * s, s * 0.8)
    headline(d, 72 * s, 52 * s, s, 70, ["Upgrade, build and repair Xbox One", "internal drives on Windows."], 19,
             show_bar=False)
    im.resize((1280, 400), Image.LANCZOS).save(out / "banner.png", optimize=True)


if __name__ == "__main__":
    out = Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "assets")
    out.mkdir(parents=True, exist_ok=True)
    social(out)
    banner(out)
    print("wrote", out / "social-preview.png", out / "banner.png")
