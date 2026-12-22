#!/usr/bin/env python3
"""Draw soma's app icon (a vinyl record with a teal label) into web/public.

Full-bleed square with the artwork inside the central 80% circle, so it
works as an iOS home-screen icon and as an Android "maskable" icon.
Run: python3 web/scripts/make-icons.py   (needs Pillow)
"""
import math
import os

from PIL import Image, ImageDraw, ImageFilter

S = 1024
BG_IN, BG_OUT = (30, 34, 44), (11, 12, 16)
ACCENT = (94, 224, 192)
OUT = os.path.join(os.path.dirname(__file__), "..", "public")


def lerp(a, b, t):
    return tuple(int(x + (y - x) * t) for x, y in zip(a, b))


def draw(size=S):
    img = Image.new("RGB", (size, size))
    px = img.load()
    c = size / 2
    for y in range(size):
        for x in range(size):
            d = math.hypot(x - c, y - c * 0.8) / (size * 0.75)
            px[x, y] = lerp(BG_IN, BG_OUT, min(1, d))

    # Soft shadow under the record.
    sh = Image.new("L", (size, size), 0)
    ImageDraw.Draw(sh).ellipse((c - 340, c - 320, c + 340, c + 360), fill=150)
    sh = sh.filter(ImageFilter.GaussianBlur(40))
    img = Image.composite(Image.new("RGB", img.size, (0, 0, 0)), img, sh)

    d = ImageDraw.Draw(img)
    R = 330
    d.ellipse((c - R, c - R, c + R, c + R), fill=(18, 19, 24))
    for r in range(R - 14, 140, -11):  # grooves
        shade = 28 + (r % 3) * 4
        d.ellipse((c - r, c - r, c + r, c + r), outline=(shade, shade + 2, shade + 8), width=2)

    # Light sheen across the grooves.
    sheen = Image.new("L", (size, size), 0)
    sd = ImageDraw.Draw(sheen)
    sd.pieslice((c - R, c - R, c + R, c + R), 200, 245, fill=70)
    sd.pieslice((c - R, c - R, c + R, c + R), 20, 65, fill=45)
    sheen = sheen.filter(ImageFilter.GaussianBlur(18))
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).ellipse((c - R, c - R, c + R, c + R), fill=255)
    sheen = Image.composite(sheen, Image.new("L", img.size, 0), mask)
    img = Image.composite(Image.new("RGB", img.size, (200, 230, 240)), img, sheen)

    d = ImageDraw.Draw(img)
    L = 128
    d.ellipse((c - L, c - L, c + L, c + L), fill=ACCENT)
    d.ellipse((c - L + 18, c - L + 18, c + L - 18, c + L - 18), outline=(70, 190, 160), width=4)
    d.ellipse((c - 20, c - 20, c + 20, c + 20), fill=(11, 12, 16))
    return img


if __name__ == "__main__":
    big = draw()
    os.makedirs(OUT, exist_ok=True)
    for name, px in (("apple-touch-icon.png", 180), ("icon-192.png", 192), ("icon-512.png", 512), ("favicon.png", 64)):
        big.resize((px, px), Image.LANCZOS).save(os.path.join(OUT, name), optimize=True)
    print("wrote icons to", os.path.normpath(OUT))
