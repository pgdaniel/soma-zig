#!/usr/bin/env bash
# Build soma for a Raspberry Pi Zero 2 W (64-bit Raspberry Pi OS) and install
# it there as a systemd service.
#
#   deploy/deploy.sh <ssh-host> [service-user]
#
# <ssh-host> is anything ssh accepts (pi@soma.local, an ~/.ssh/config alias).
# [service-user] owns ~/Music and runs the service; defaults to the ssh login.
# Needs passwordless (or interactive) sudo on the Pi.
#
# Env: TARGET (default aarch64-linux-gnu.2.36: bookworm or newer, 64-bit OS;
#      use arm-linux-gnueabihf.2.36 for 32-bit Raspberry Pi OS),
#      NO_DISPLAY=1 to skip the Pirate Audio LCD service (it's enabled when
#      the Pi has SPI and the Python libs it needs),
#      AIRPLAY=1 to install shairport-sync as an AirPlay receiver on the same
#      sound card (AIRPLAY_NAME sets the speaker name, default "Soma <hostname>"),
#      CPU (default cortex_a53-aes-sha2: the Pi's BCM2710/RP3A0 lacks the
#      optional ARMv8 crypto extensions that zig's cortex_a53 model assumes,
#      and std.crypto (TLS) would die with SIGILL), SKIP_WEB=1 to reuse web/dist.
set -euo pipefail

host=${1:?usage: deploy/deploy.sh <ssh-host> [service-user]}
svc_user=${2:-}
target=${TARGET:-aarch64-linux-gnu.2.36}
cpu=${CPU:-cortex_a53-aes-sha2}
root=$(cd "$(dirname "$0")/.." && pwd)
out=$root/zig/zig-out/pi

if [[ -z ${SKIP_WEB:-} ]]; then
  echo "==> building web UI"
  (cd "$root/web" && npm ci --no-audit --no-fund && npm run build)
fi

echo "==> cross-compiling for $target ($cpu)"
(cd "$root/zig" && zig build -Doptimize=ReleaseSafe -Dtarget="$target" -Dcpu="$cpu" --prefix "$out")

if [[ -z $svc_user ]]; then
  svc_user=$(ssh "$host" 'id -un')
fi

echo "==> installing on $host (service user: $svc_user)"
scp -q "$out/bin/soma" "$root/deploy/soma@.service" "$root/deploy/soma-display@.service" \
  "$root/deploy/display/soma-display.py" "$root/deploy/soma-ircbot@.service" \
  "$root/deploy/ircbot/soma-ircbot.py" "$root/deploy/airplay/soma-airplay-hook" \
  "$root/deploy/airplay/shairport-sync.conf" "$host:/tmp/"
ssh -t "$host" "set -e
  sudo install -m 755 /tmp/soma /usr/local/bin/soma
  sudo install -m 644 /tmp/soma@.service /etc/systemd/system/soma@.service
  sudo install -D -m 755 /tmp/soma-display.py /usr/local/lib/soma/soma-display.py
  sudo install -m 644 /tmp/soma-display@.service /etc/systemd/system/soma-display@.service
  sudo install -m 755 /tmp/soma-ircbot.py /usr/local/lib/soma/soma-ircbot.py
  sudo install -m 644 /tmp/soma-ircbot@.service /etc/systemd/system/soma-ircbot@.service
  rm -f /tmp/soma /tmp/soma@.service /tmp/soma-display.py /tmp/soma-display@.service /tmp/soma-ircbot.py /tmp/soma-ircbot@.service
  sudo -u '$svc_user' mkdir -p ~$svc_user/Music
  sudo systemctl daemon-reload
  sudo systemctl enable soma@$svc_user >/dev/null
  sudo systemctl restart soma@$svc_user
  if [ -z '${NO_DISPLAY:-}' ] && [ -e /dev/spidev0.1 ] && python3 -c 'import PIL, numpy, spidev, lgpio' 2>/dev/null; then
    sudo systemctl enable soma-display@$svc_user >/dev/null
    sudo systemctl restart soma-display@$svc_user
    echo 'display service: on'
  fi
  # The IRC bot runs once it's configured (IRC_SERVER in /etc/default/soma-ircbot).
  if grep -qs '^IRC_SERVER=.' /etc/default/soma-ircbot; then
    sudo systemctl enable soma-ircbot@$svc_user >/dev/null
    sudo systemctl restart soma-ircbot@$svc_user
    echo 'irc bot: on'
  fi
  if [ -n '${AIRPLAY:-}' ]; then
    command -v shairport-sync >/dev/null || sudo apt-get install -y shairport-sync
    sudo install -m 755 /tmp/soma-airplay-hook /usr/local/lib/soma/soma-airplay-hook
    # Same card soma uses: the first ALSA card whose name matches SOMA_AUDIO_DEVICE.
    want=\$(sed -n 's/^SOMA_AUDIO_DEVICE=//p' /etc/default/soma 2>/dev/null)
    card=\$(aplay -l | grep -i -- \"\${want:-.}\" | sed -n 's/^card [0-9]*: \\([^ ]*\\) .*/\\1/p' | head -1)
    dev=\${card:+hw:CARD=\$card,DEV=0}
    sed -e \"s|@DEVICE@|\${dev:-default}|\" -e \"s|@NAME@|${AIRPLAY_NAME:-Soma \$(hostname)}|\" \\
      /tmp/shairport-sync.conf | sudo tee /etc/shairport-sync.conf >/dev/null
    sudo systemctl enable shairport-sync >/dev/null
    sudo systemctl restart shairport-sync
    echo \"airplay: on (\${dev:-default})\"
  fi
  rm -f /tmp/soma-airplay-hook /tmp/shairport-sync.conf
  sleep 2
  systemctl --no-pager --lines=5 status soma@$svc_user || true"

echo "==> web UI: http://${host#*@}:6680/"
