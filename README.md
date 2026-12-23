# soma

A SomaFM radio player and local music player, written in Zig. Run it in a
terminal for the TUI, or headless (on a Raspberry Pi, say) and drive it from
the built-in web UI, a Unix socket, or MQTT.

- **Radio**: every SomaFM channel, with live track titles.
- **Local music**: mp3, FLAC, WAV and Ogg Vorbis files under `~/Music`
  (or `$SOMA_MUSIC_DIR`). Playing a track queues the rest of its folder;
  "Play all" queues a whole folder. Pause, seek and next/previous work.
- **Web UI** (React, embedded in the binary): a phone-friendly remote at
  `http://<host>:6680/`. No auth: it's meant for your own network.

## Build

```sh
(cd web && npm ci && npm run build)   # web UI → web/dist/index.html
cd zig && zig build                    # embeds it; ./zig-out/bin/soma
```

Without the web build, `zig build` embeds a placeholder page and warns.
`zig build test` runs the unit tests.

Web UI development: run soma (`SOMA_HTTP_PORT=6680 ./zig-out/bin/soma`), then
`cd web && npm run dev`. Vite proxies `/api` to `$SOMA_URL`
(default `http://localhost:6680`).

## Running

| | |
|---|---|
| `soma` | TUI in a terminal. The web server is off unless `SOMA_HTTP_PORT` is set. |
| `soma --headless` | No TUI. Also automatic when there's no TTY (systemd). The web server starts on port 6680. |

Environment:

| Variable | Default | |
|---|---|---|
| `SOMA_HTTP_PORT` | 6680 when headless, else off | web UI and API port |
| `SOMA_HTTP_ADDR` | `0.0.0.0` | bind address |
| `SOMA_MUSIC_DIR` | `~/Music` | local music root |
| `SOMA_AUDIO_DEVICE` | default, then first that opens | output device, by name substring (e.g. `hifiberry`) |
| `SOMA_EQ_FILE` | `~/.config/soma/eq.json` | where per-device EQ settings are saved |
| `SOMA_MQTT_HOST` … | off | MQTT bridge, see `zig/src/mqtt_bridge.zig` |

## Control

The socket (`$XDG_RUNTIME_DIR/soma.sock`, else `/tmp/soma-<uid>.sock`),
MQTT `<prefix>/cmd`, and `POST /api/cmd` all take the same command lines:

```
status                     play [channel-id]      stop      toggle
vol <0-100> | vol ±N       mute                   pause
next / prev                surf-next / surf-prev  viz next
file <path>                track-next / track-prev
seek <seconds>             rescan
```

`file` paths are relative to the music root: a file queues its folder from
that track on; a folder queues everything under it; `file` alone plays all.

```sh
curl -d 'play groovesalad' http://pi.local:6680/api/cmd
curl -d 'file Artist/Album' http://pi.local:6680/api/cmd
curl http://pi.local:6680/api/status
```

HTTP API (no auth; meant for your own network):

| | |
|---|---|
| `GET /api/status` | status JSON: playing, source, channel, track, title/artist/album, position, volume, … |
| `GET /api/np` | one line for chat: `▶ Battery — Metallica (Master Of Puppets) [1:02/5:12]` |
| `GET /api/events` | Server-Sent Events: the status JSON on connect and on every change except the play position |
| `GET /api/channels` | SomaFM channels |
| `GET /api/library` | `{root, files: [{path, title, artist, album, track}], scanning}` |
| `GET /api/cover?file=<path>` | cover art for a library file |
| `POST /api/cmd` | body is one command line (above); `ok` or 400 `err …` |
| `GET /api/eq` | 10-band EQ of the current output device: `{device, enabled, preamp, freqs, gains, devices}` |
| `POST /api/eq` | `band <0-9> <dB>`, `bands <dB ×10>`, `preamp <dB>`, `on`, `off` or `reset` (±12 dB); returns the new EQ |

```sh
curl -N http://pi.local:6680/api/events   # watch changes live
```

## IRC bot

`deploy/ircbot/soma-ircbot.py` (Python standard library only) joins your IRC
server and takes `!np`, `!play <search>` (channels and library; accents and
case don't matter), `!album <search>`, `!pause`, `!stop`, `!next`, `!prev`,
`!vol [n|+n|-n]`, `!mute` and `!help`. It also announces each new track.

On the Pi, `deploy.sh` installs it as `soma-ircbot@<user>`. It starts once
`/etc/default/soma-ircbot` sets `IRC_SERVER`:

```sh
IRC_SERVER=irc.lan
IRC_CHANNELS=#music
IRC_NICK=soma
# IRC_TLS=1  IRC_TLS_VERIFY=0  IRC_PORT=6697  IRC_PASSWORD=…  IRC_ANNOUNCE=0
```

Then `sudo systemctl enable --now soma-ircbot@pi`. The bot can also run on
any other machine: set `SOMA_URL=http://<pi>:6680`.

## Raspberry Pi Zero 2 W

Use 64-bit Raspberry Pi OS Lite (bookworm or newer). Audio goes to ALSA's
default device: HDMI, or a USB/I²S DAC (the Zero has no analog out). Set the
default with `raspi-config` → System → Audio, or in `/etc/asound.conf`.

**Deploy from your laptop (recommended).** Zig cross-compiles, so the Pi
needs no toolchain:

```sh
deploy/deploy.sh pi@soma.local          # build, copy, install, start
rsync -a ~/Music/ pi@soma.local:Music/  # then press Rescan in the web UI
```

This installs `/usr/local/bin/soma` and the `soma@<user>` systemd service
(`deploy/soma@.service`), running as that user with their `~/Music`. Put
overrides like `SOMA_MUSIC_DIR=/mnt/usb/music` in `/etc/default/soma`. Logs:
`journalctl -u soma@pi -f`. For 32-bit Raspberry Pi OS, set
`TARGET=arm-linux-gnueabihf.2.36`.

**AirPlay (stream from an iPhone).** `AIRPLAY=1 deploy/deploy.sh …` installs
Debian's `shairport-sync` and points it at the same card as soma (the one
`SOMA_AUDIO_DEVICE` names). The Pi then shows up in the iPhone's AirPlay menu
as "Soma <hostname>" (`AIRPLAY_NAME` changes it). Only one of them can hold
the card, so `deploy/airplay/soma-airplay-hook` stops soma when an AirPlay
session starts and resumes the station or track (at its old position) when
it ends. AirPlay volume is software-only and leaves soma's level alone.
Playing something in soma during an AirPlay session doesn't stop AirPlay:
disconnect the phone first.

**Pirate Audio screen.** On a Pimoroni Pirate Audio board, the deploy also
installs `soma-display@<user>` (`deploy/display/soma-display.py`). It shows
cover art or channel artwork with the title, artist and album, a progress
bar, and the web UI's address when idle. It uses Raspberry Pi OS's own
python3-pil/numpy/spidev/lgpio and needs SPI enabled (`dtparam=spi=on`).
Set `DISPLAY_ROTATION` (default 90) or `BACKLIGHT_TIMEOUT` (default 300 s)
in `/etc/default/soma-display`, and `NO_DISPLAY=1 deploy/deploy.sh …` skips
it. Preview a frame without the LCD:
`SOMA_URL=http://pi.local:6680 python3 deploy/display/soma-display.py --png out.png`.

**Building on the Pi.** The repo pins Zig in `.tool-versions`, which both
asdf and [mise](https://mise.jdx.dev) read:

```sh
curl https://mise.run | sh && ~/.local/bin/mise activate bash >> ~/.bashrc
cd soma-zig && mise trust && mise install     # installs the pinned zig
cd zig && zig build -Doptimize=ReleaseSafe -Dweb-index=/path/to/index.html
```

A Zero 2 W has only 512 MB of RAM, so add swap (`sudo dphys-swapfile`,
`CONF_SWAPSIZE=1024`) and expect a slow build. Build the web UI on another
machine and copy `web/dist/index.html` over; Node is heavy on a Zero.
