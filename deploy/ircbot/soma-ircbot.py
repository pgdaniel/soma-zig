#!/usr/bin/env python3
"""IRC bot for soma: control playback from chat and announce what's playing.

Standard library only. Talks to soma's HTTP API (see zig/src/web.zig).

Commands (in a channel the bot is in, or by private message):
  !np                     what's playing
  !play [search]          play the best match among SomaFM channels and your
                          library (title / artist / album / filename); no
                          search resumes the selected channel
  !album <search>         play the whole folder of the best-matching track
  !stop  !pause  !next  !prev  !mute
  !vol [0-100 | +N | -N]  show or set the volume
  !help

Env:
  IRC_SERVER     host (required)          IRC_PORT    6667, or 6697 with TLS
  IRC_TLS        1 to use TLS             IRC_TLS_VERIFY  0 for self-signed certs
  IRC_NICK       soma                     IRC_CHANNELS    #music (comma-separated)
  IRC_PASSWORD   server password (PASS), optional
  IRC_ANNOUNCE   1: post each new track to the channels (0 to turn off)
  SOMA_URL       http://127.0.0.1:6680
"""
import json
import os
import socket
import ssl
import sys
import threading
import time
import unicodedata
import urllib.error
import urllib.request

SERVER = os.environ.get("IRC_SERVER", "")
TLS = os.environ.get("IRC_TLS", "0") == "1"
TLS_VERIFY = os.environ.get("IRC_TLS_VERIFY", "1") == "1"
PORT = int(os.environ.get("IRC_PORT", "6697" if TLS else "6667"))
NICK = os.environ.get("IRC_NICK", "soma")
CHANNELS = [c.strip() for c in os.environ.get("IRC_CHANNELS", "#music").split(",") if c.strip()]
PASSWORD = os.environ.get("IRC_PASSWORD", "")
ANNOUNCE = os.environ.get("IRC_ANNOUNCE", "1") == "1"
SOMA = os.environ.get("SOMA_URL", "http://127.0.0.1:6680").rstrip("/")


def log(*a):
    print(*a, file=sys.stderr, flush=True)


# ----------------------------------------------------------------------
# soma API
# ----------------------------------------------------------------------
def api_get(path, as_json=True):
    with urllib.request.urlopen(SOMA + path, timeout=5) as r:
        body = r.read().decode("utf-8", "replace")
    return json.loads(body) if as_json else body.strip()


def api_cmd(line):
    req = urllib.request.Request(SOMA + "/api/cmd", data=line.encode(), method="POST")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.read().decode().strip()
    except urllib.error.HTTPError as e:
        return e.read().decode().strip()


def now_playing():
    return api_get("/api/np", as_json=False)


def fold(s):
    """Lowercase without accents, '_' as space: "Söng_Two" -> "song two"."""
    s = unicodedata.normalize("NFKD", s.replace("_", " "))
    return "".join(ch for ch in s if not unicodedata.combining(ch)).lower()


def fmt_status(st):
    """Same one-liner as soma's /api/np, from a status dict."""
    if not (st.get("playing") or st.get("connecting")):
        return "⏹ Nothing playing"
    icon = "⏸" if st.get("paused") else None
    if st.get("source") == "radio":
        if st.get("track"):
            return f"{icon or '📻'} {st['track']} — {st.get('channel', '')}"
        return f"📻 Tuning in: {st.get('channel', '')}"
    out = f"{icon or '▶'} {st.get('title') or st.get('file', '').rsplit('/', 1)[-1]}"
    if st.get("artist"):
        out += f" — {st['artist']}"
    if st.get("album"):
        out += f" ({st['album']})"
    pos, dur = st.get("position_ms", 0) // 1000, st.get("duration_ms", 0) // 1000
    if dur:
        out += f" [{pos // 60}:{pos % 60:02d}/{dur // 60}:{dur % 60:02d}]"
    return out


def search(query):
    """Best channel or library track for `query`: ("channel"|"file", id/path, label)."""
    q = fold(query).strip()
    words = q.split()
    best, best_score = None, 0

    def score(fields, exact_keys=()):
        fields = [fold(f) for f in fields if f]
        text = " ".join(fields)
        if not all(w in text for w in words):
            return 0
        s = 10
        if any(fold(k) == q for k in exact_keys if k):
            s += 100
        if any(f.startswith(q) for f in fields):
            s += 20
        if q in text:
            s += 10
        return s

    for c in api_get("/api/channels"):
        s = score([c["title"], c["id"], c["genre"], c["description"]], (c["id"], c["title"]))
        if s > best_score:
            best, best_score = ("channel", c["id"], c["title"]), s
    for t in api_get("/api/library").get("files", []):
        name = t["path"].rsplit("/", 1)[-1]
        s = score([t["title"], t["artist"], t["album"], t["path"]], (t["title"],))
        if s > best_score:
            label = t["title"] or name
            if t["artist"]:
                label += f" — {t['artist']}"
            best, best_score = ("file", t["path"], label), s
    return best


# ----------------------------------------------------------------------
# IRC
# ----------------------------------------------------------------------
class Bot:
    def __init__(self):
        self.sock = None
        self.lock = threading.Lock()
        self.nick = NICK
        self.last_send = 0.0
        self.joined = threading.Event()

    def send(self, line):
        with self.lock:
            if not self.sock:
                return
            # Gentle flood control: most servers throttle bursts.
            wait = self.last_send + 0.6 - time.monotonic()
            if wait > 0:
                time.sleep(wait)
            self.sock.sendall((line[:500] + "\r\n").encode("utf-8", "replace"))
            self.last_send = time.monotonic()

    def say(self, target, text):
        for ln in str(text).splitlines() or [""]:
            self.send(f"PRIVMSG {target} :{ln}")

    def connect(self):
        raw = socket.create_connection((SERVER, PORT), timeout=30)
        if TLS:
            ctx = ssl.create_default_context()
            if not TLS_VERIFY:
                ctx.check_hostname = False
                ctx.verify_mode = ssl.CERT_NONE
            raw = ctx.wrap_socket(raw, server_hostname=SERVER)
        raw.settimeout(300)
        self.sock = raw
        if PASSWORD:
            self.send(f"PASS {PASSWORD}")
        self.send(f"NICK {self.nick}")
        self.send(f"USER {NICK} 0 * :soma music bot")

    def run(self):
        backoff = 5
        while True:
            try:
                log(f"connecting to {SERVER}:{PORT}{' (tls)' if TLS else ''}")
                self.connect()
                backoff = 5
                self.loop()
            except Exception as e:
                log("irc:", e)
            self.joined.clear()
            with self.lock:
                if self.sock:
                    try:
                        self.sock.close()
                    except OSError:
                        pass
                self.sock = None
            time.sleep(backoff)
            backoff = min(backoff * 2, 120)

    def loop(self):
        buf = b""
        while True:
            data = self.sock.recv(4096)
            if not data:
                raise ConnectionError("server closed the connection")
            buf += data
            while b"\r\n" in buf or b"\n" in buf:
                sep = b"\r\n" if b"\r\n" in buf else b"\n"
                line, buf = buf.split(sep, 1)
                self.handle(line.decode("utf-8", "replace"))

    def handle(self, line):
        prefix = ""
        if line.startswith(":"):
            prefix, _, line = line[1:].partition(" ")
        cmd, _, rest = line.partition(" ")
        if cmd == "PING":
            self.send(f"PONG {rest}")
        elif cmd == "001":  # welcome
            for c in CHANNELS:
                self.send(f"JOIN {c}")
            self.joined.set()
            log("registered as", self.nick)
        elif cmd == "433":  # nick in use
            self.nick += "_"
            self.send(f"NICK {self.nick}")
        elif cmd == "PRIVMSG":
            target, _, msg = rest.partition(" :")
            sender = prefix.split("!", 1)[0]
            reply_to = sender if target == self.nick else target
            if msg.startswith("!"):
                threading.Thread(target=self.command, args=(reply_to, msg), daemon=True).start()

    def command(self, to, msg):
        word, _, arg = msg[1:].partition(" ")
        word, arg = word.lower(), arg.strip()
        try:
            if word in ("np", "nowplaying", "song"):
                self.say(to, now_playing())
            elif word == "play":
                if not arg:
                    api_cmd("play")
                    time.sleep(0.4)
                    self.say(to, now_playing())
                    return
                hit = search(arg)
                if not hit:
                    self.say(to, f"No match for “{arg}”.")
                    return
                kind, ident, label = hit
                api_cmd(f"play {ident}" if kind == "channel" else f"file {ident}")
                # With announcements on, the announcer posts local tracks; a
                # radio channel's track title only shows up a moment later.
                if kind == "channel" or not ANNOUNCE:
                    self.say(to, f"{'📻' if kind == 'channel' else '▶'} {label}")
            elif word == "album":
                hit = search(arg) if arg else None
                if not hit or hit[0] != "file":
                    self.say(to, f"No track matching “{arg}”.")
                    return
                folder = hit[1].rsplit("/", 1)[0] if "/" in hit[1] else ""
                api_cmd(f"file {folder}".strip())
                if not ANNOUNCE:
                    time.sleep(0.4)
                    self.say(to, now_playing())
            elif word == "stop":
                api_cmd("stop")
                self.say(to, "⏹ Stopped")
            elif word == "pause":
                api_cmd("pause")
                time.sleep(0.3)
                self.say(to, now_playing())
            elif word in ("next", "skip", "prev"):
                st = api_get("/api/status")
                fwd = word != "prev"
                if st.get("source") == "file":
                    api_cmd("track-next" if fwd else "track-prev")
                    if ANNOUNCE:
                        return
                else:
                    api_cmd("surf-next" if fwd else "surf-prev")
                time.sleep(0.6)
                self.say(to, now_playing())
            elif word in ("vol", "volume"):
                if arg:
                    r = api_cmd(f"vol {arg}")
                    if r != "ok":
                        self.say(to, "Usage: !vol 0-100 | +N | -N")
                        return
                    time.sleep(0.2)
                self.say(to, f"🔊 {api_get('/api/status')['volume']}%")
            elif word == "mute":
                api_cmd("mute")
                time.sleep(0.2)
                self.say(to, f"🔊 {api_get('/api/status')['volume']}%")
            elif word == "help":
                self.say(to, "!np · !play [search] · !album <search> · !pause · !stop · !next · !prev · !vol [n|+n|-n] · !mute")
        except Exception as e:
            log("command failed:", e)
            self.say(to, "soma isn't answering right now.")


def announcer(bot):
    """Follow /api/events; post the now-playing line when the track changes."""
    last_id = None
    while True:
        try:
            with urllib.request.urlopen(SOMA + "/api/events", timeout=60) as r:
                for raw in r:
                    line = raw.decode("utf-8", "replace").strip()
                    if not line.startswith("data: "):
                        continue
                    st = json.loads(line[6:])
                    playing = st.get("playing") and not st.get("connecting")
                    ident = (st.get("source"), st.get("channel_id"), st.get("track"), st.get("file")) if playing else None
                    first = last_id is None and ident is not None
                    if ident and ident != last_id and not first and bot.joined.is_set():
                        if st.get("source") != "radio" or st.get("track"):
                            text = fmt_status(st)
                            for c in CHANNELS:
                                bot.say(c, text)
                    last_id = ident if ident else ("stopped",)
        except Exception as e:
            log("events:", e)
            time.sleep(5)


def main():
    if not SERVER:
        sys.exit("set IRC_SERVER (and IRC_CHANNELS, IRC_NICK, ...)")
    bot = Bot()
    if ANNOUNCE:
        threading.Thread(target=announcer, args=(bot,), daemon=True).start()
    bot.run()


if __name__ == "__main__":
    main()
