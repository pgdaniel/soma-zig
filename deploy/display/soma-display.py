#!/usr/bin/env python3
"""Show what soma is playing on a Pimoroni Pirate Audio 240x240 LCD (ST7789).

Polls soma's HTTP API and draws cover art / channel artwork with the track,
artist and album, and a progress bar for local files. When nothing plays it
shows the web UI's address, and turns the backlight off after a while.

Uses only Debian packages that Raspberry Pi OS ships: python3-pil,
python3-numpy, python3-spidev, python3-lgpio.

Env:
  SOMA_URL            soma's web address (http://127.0.0.1:6680)
  DISPLAY_ROTATION    0/90/180/270, degrees to rotate the image (90)
  BACKLIGHT_TIMEOUT   seconds idle before the backlight goes off (300, 0 = never)

  soma-display.py --png out.png   render one frame to a file instead (no LCD)
"""
import io
import json
import os
import signal
import socket
import sys
import time
import urllib.parse
import urllib.request

from PIL import Image, ImageDraw, ImageFont

W = H = 240
SOMA_URL = os.environ.get("SOMA_URL", "http://127.0.0.1:6680").rstrip("/")
ROTATION = int(os.environ.get("DISPLAY_ROTATION", "90"))
BACKLIGHT_TIMEOUT = float(os.environ.get("BACKLIGHT_TIMEOUT", "300"))

ACCENT = (94, 224, 192)
MUTED = (170, 176, 190)
BG = (14, 15, 19)


# ----------------------------------------------------------------------
# ST7789 over spidev, DC and backlight through lgpio. Pirate Audio wiring:
# SPI0 CE1, DC = GPIO9, backlight = GPIO13.
# ----------------------------------------------------------------------
class ST7789:
    DC, BL = 9, 13

    def __init__(self):
        import lgpio
        import spidev

        self.lgpio = lgpio
        self.gpio = lgpio.gpiochip_open(0)
        lgpio.gpio_claim_output(self.gpio, self.DC, 0)
        lgpio.gpio_claim_output(self.gpio, self.BL, 1)
        self.spi = spidev.SpiDev(0, 1)
        self.spi.mode = 0
        self.spi.max_speed_hz = 80_000_000
        self._init()

    def cmd(self, c, *data):
        self.lgpio.gpio_write(self.gpio, self.DC, 0)
        self.spi.writebytes([c])
        if data:
            self.lgpio.gpio_write(self.gpio, self.DC, 1)
            self.spi.writebytes(list(data))

    def _init(self):
        self.cmd(0x01)  # SWRESET
        time.sleep(0.15)
        self.cmd(0x36, 0x70)  # MADCTL
        self.cmd(0xB2, 0x0C, 0x0C, 0x00, 0x33, 0x33)  # porch
        self.cmd(0x3A, 0x05)  # 16-bit color
        self.cmd(0xB7, 0x14)
        self.cmd(0xBB, 0x37)
        self.cmd(0xC0, 0x2C)
        self.cmd(0xC2, 0x01)
        self.cmd(0xC3, 0x12)
        self.cmd(0xC4, 0x20)
        self.cmd(0xD6, 0xA1)
        self.cmd(0xC6, 0x0F)
        self.cmd(0xD0, 0xA4, 0xA1)
        self.cmd(0xE0, 0xD0, 0x04, 0x0D, 0x11, 0x13, 0x2B, 0x3F, 0x54, 0x4C, 0x18, 0x0D, 0x0B, 0x1F, 0x23)
        self.cmd(0xE1, 0xD0, 0x04, 0x0C, 0x11, 0x13, 0x2C, 0x3F, 0x44, 0x51, 0x2F, 0x1F, 0x1F, 0x20, 0x23)
        self.cmd(0x21)  # INVON
        self.cmd(0x11)  # SLPOUT
        self.cmd(0x29)  # DISPON
        time.sleep(0.1)

    def backlight(self, on):
        self.lgpio.gpio_write(self.gpio, self.BL, 1 if on else 0)

    def show(self, img):
        import numpy as np

        if ROTATION:
            img = img.rotate(ROTATION)
        a = np.asarray(img.convert("RGB"), dtype=np.uint16)
        px = ((a[..., 0] & 0xF8) << 8) | ((a[..., 1] & 0xFC) << 3) | (a[..., 2] >> 3)
        self.cmd(0x2A, 0, 0, 0, W - 1)  # column range
        self.cmd(0x2B, 0, 0, 0, H - 1)  # row range
        self.cmd(0x2C)  # RAMWR
        self.lgpio.gpio_write(self.gpio, self.DC, 1)
        self.spi.writebytes2(px.astype(">u2").tobytes())


# ----------------------------------------------------------------------
# Data
# ----------------------------------------------------------------------
def get_json(path, timeout=3):
    with urllib.request.urlopen(SOMA_URL + path, timeout=timeout) as r:
        return json.load(r)


_img_cache = {}


def fetch_image(url):
    """Square-cropped 240x240 image from `url`, cached; None on failure."""
    if url in _img_cache:
        return _img_cache[url]
    img = None
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "soma-display/1.0"})
        with urllib.request.urlopen(req, timeout=6) as r:
            img = Image.open(io.BytesIO(r.read())).convert("RGB")
        s = min(img.size)
        img = img.crop(((img.width - s) // 2, (img.height - s) // 2, (img.width + s) // 2, (img.height + s) // 2))
        img = img.resize((W, H), Image.LANCZOS)
    except Exception:
        img = None
    if len(_img_cache) > 24:
        _img_cache.clear()
    _img_cache[url] = img
    return img


def local_ip():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("192.0.2.1", 9))  # no packets sent; just picks the route
        ip = s.getsockname()[0]
        s.close()
        return ip
    except OSError:
        return "?"


# ----------------------------------------------------------------------
# Drawing
# ----------------------------------------------------------------------
def load_font(bold, size):
    names = (
        ["DejaVuSans-Bold.ttf", "NotoSans-Bold.ttf"] if bold else ["DejaVuSans.ttf", "NotoSans-Regular.ttf"]
    )
    dirs = ["/usr/share/fonts/truetype/dejavu", "/usr/share/fonts/TTF", "/usr/share/fonts/noto", "/usr/share/fonts/truetype/noto"]
    for d in dirs:
        for n in names:
            p = os.path.join(d, n)
            if os.path.exists(p):
                return ImageFont.truetype(p, size)
    return ImageFont.load_default()


F_TITLE = load_font(True, 22)
F_SUB = load_font(False, 15)
F_SMALL = load_font(False, 13)
F_BIG = load_font(True, 40)

# Bottom-up shade so text reads over any artwork.
_SHADE = Image.new("L", (W, H), 0)
for y in range(H):
    t = max(0.0, (y - 70) / (H - 70))
    _SHADE.paste(int(235 * min(1.0, t * 1.25)), (0, y, W, y + 1))
_BLACK = Image.new("RGB", (W, H), BG)


def wrap(draw, text, font, width, max_lines):
    words, lines, cur = text.split(), [], ""
    for w in words:
        trial = f"{cur} {w}".strip()
        if draw.textlength(trial, font=font) <= width:
            cur = trial
        else:
            if cur:
                lines.append(cur)
            cur = w
    if cur:
        lines.append(cur)
    if len(lines) > max_lines:
        lines = lines[:max_lines]
        lines[-1] += "…"
    out = []
    for ln in lines:
        while draw.textlength(ln, font=font) > width and len(ln) > 1:
            ln = ln[:-2] + "…"
        out.append(ln)
    return out


def ellipsize(draw, text, font, width):
    return wrap(draw, text.replace("\n", " "), font, width, 1)[0] if text.strip() else ""


def fmt(ms):
    s = int(ms // 1000)
    return f"{s // 60}:{s % 60:02d}"


def pretty_file(path):
    name = path.rsplit("/", 1)[-1]
    return name.rsplit(".", 1)[0].replace("_", " ")


def render(st, channels, vol_flash):
    playing = st and (st.get("playing") or st.get("connecting"))
    if not st:
        img = _BLACK.copy()
        d = ImageDraw.Draw(img)
        d.text((W // 2, H // 2), "Waiting for soma…", font=F_SUB, fill=MUTED, anchor="mm")
        return img

    if not playing:
        img = _BLACK.copy()
        d = ImageDraw.Draw(img)
        d.text((W // 2, 92), "soma", font=F_BIG, fill=ACCENT, anchor="mm")
        d.text((W // 2, 136), "Nothing playing", font=F_SUB, fill=MUTED, anchor="mm")
        d.text((W // 2, 200), f"{local_ip()}:{urllib.parse.urlparse(SOMA_URL).port or 80}", font=F_SMALL, fill=MUTED, anchor="mm")
        return img

    if st.get("source") == "file":
        art = fetch_image(f"{SOMA_URL}/api/cover?file={urllib.parse.quote(st['file'], safe='')}")
        title = st.get("title") or pretty_file(st["file"])
        sub = " — ".join(x for x in (st.get("artist"), st.get("album")) if x)
    else:
        ch = next((c for c in channels if c["id"] == st.get("channel_id")), None)
        art = fetch_image(ch["image"]) if ch and ch.get("image") else None
        title = st.get("track") or st.get("channel") or ""
        sub = st.get("channel", "") if st.get("track") else ("Connecting…" if st.get("connecting") else "")

    img = art.copy() if art else _BLACK.copy()
    img = Image.composite(_BLACK, img, _SHADE)
    d = ImageDraw.Draw(img)

    is_file = st.get("source") == "file" and st.get("duration_ms", 0) > 0
    bottom = H - (34 if is_file else 14)
    sub_line = ellipsize(d, sub, F_SUB, W - 24) if sub else ""
    lines = wrap(d, title, F_TITLE, W - 24, 2)
    y = bottom - (20 if sub_line else 0) - 26 * len(lines)
    for ln in lines:
        d.text((12, y), ln, font=F_TITLE, fill=(255, 255, 255))
        y += 26
    if sub_line:
        d.text((12, y + 2), sub_line, font=F_SUB, fill=MUTED)

    if is_file:
        pos, dur = st.get("position_ms", 0), st["duration_ms"]
        d.rectangle((12, H - 22, W - 12, H - 19), fill=(60, 64, 74))
        d.rectangle((12, H - 22, 12 + int((W - 24) * min(1, pos / dur)), H - 19), fill=ACCENT)
        d.text((12, H - 16), fmt(pos), font=F_SMALL, fill=MUTED)
        d.text((W - 12, H - 16), fmt(dur), font=F_SMALL, fill=MUTED, anchor="ra")

    if st.get("paused"):
        d.rounded_rectangle((W - 48, 12, W - 12, 48), radius=8, fill=(0, 0, 0))
        d.rectangle((W - 39, 21, W - 34, 39), fill=(255, 255, 255))
        d.rectangle((W - 26, 21, W - 21, 39), fill=(255, 255, 255))

    if vol_flash is not None:
        d.rounded_rectangle((12, 12, 132, 40), radius=8, fill=(0, 0, 0))
        d.text((20, 26), f"Vol {vol_flash}", font=F_SMALL, fill=(255, 255, 255), anchor="lm")
        d.rectangle((70, 24, 124, 28), fill=(60, 64, 74))
        d.rectangle((70, 24, 70 + int(54 * vol_flash / 100), 28), fill=ACCENT)
    return img


# ----------------------------------------------------------------------
def poll():
    try:
        return get_json("/api/status")
    except Exception:
        return None


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--png":
        st = poll()
        channels = get_json("/api/channels") if st else []
        render(st, channels, None).save(sys.argv[2])
        return

    lcd = ST7789()

    def bye(*_):
        lcd.backlight(False)
        sys.exit(0)

    signal.signal(signal.SIGTERM, bye)
    signal.signal(signal.SIGINT, bye)

    channels, last_key, last_draw = [], None, 0.0
    last_vol, vol_until = None, 0.0
    idle_since, backlight = time.monotonic(), True
    while True:
        st = poll()
        now = time.monotonic()
        if st and not channels:
            try:
                channels = get_json("/api/channels")
            except Exception:
                pass

        if st:
            if last_vol is not None and st["volume"] != last_vol:
                vol_until = now + 2.0
            last_vol = st["volume"]
        flash = last_vol if now < vol_until else None

        active = bool(st and (st.get("playing") or st.get("connecting")))
        if active:
            idle_since = now
        want_light = active or BACKLIGHT_TIMEOUT <= 0 or now - idle_since < BACKLIGHT_TIMEOUT
        if want_light != backlight:
            lcd.backlight(want_light)
            backlight = want_light

        key = json.dumps([st and {k: v for k, v in st.items() if k not in ("position_ms", "message")}, flash])
        ticking = active and st.get("source") == "file" and not st.get("paused")
        if backlight and (key != last_key or (ticking and now - last_draw >= 1.0)):
            lcd.show(render(st, channels, flash))
            last_key, last_draw = key, now
        time.sleep(0.25)


if __name__ == "__main__":
    main()
