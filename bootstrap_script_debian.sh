#!/usr/bin/env bash
# debian-ham-bootstrap.sh — Ham radio / SDR workstation bootstrap for Debian 12/13 (also Ubuntu 24.04+)
# Works on amd64 and arm64 (x86 desktops, Pi 5 / RK3588 boards running Debian).
#
# Usage: ./debian-ham-bootstrap.sh [options]
#   --rtl-v4              Build rtl-sdr-blog driver into /usr/local (RTL-SDR Blog V4 dongles)
#   --with-sdrtrunk       Install SDRTrunk release to /opt/sdrtrunk
#   --openwebrx           Deploy OpenWebRX+ in Docker on :8073 (will claim whatever dongle it's given)
#   --adsb                Install readsb + tar1090 via wiedehopf's scripts (claims a dongle)
#   --rtl433-mqtt HOST    Install an rtl_433 -> MQTT systemd service pointed at HOST (e.g. your HA broker)
#   --build-sdrpp         Build SDR++ from source even if a prebuilt .deb exists
#   --all                 --with-sdrtrunk --openwebrx --adsb
#   -h, --help            Show this help
#
# Re-runnable: apt is idempotent, configs are overwritten. Log: ~/ham-bootstrap-<timestamp>.log

set -uo pipefail
export DEBIAN_FRONTEND=noninteractive

# ---------- options ----------
RTL_V4=0; WITH_SDRTRUNK=0; WITH_OWRX=0; WITH_ADSB=0; MQTT_HOST=""; BUILD_SDRPP=0

usage() { sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rtl-v4)        RTL_V4=1 ;;
    --with-sdrtrunk) WITH_SDRTRUNK=1 ;;
    --openwebrx)     WITH_OWRX=1 ;;
    --adsb)          WITH_ADSB=1 ;;
    --rtl433-mqtt)   MQTT_HOST="${2:?--rtl433-mqtt needs a host}"; shift ;;
    --build-sdrpp)   BUILD_SDRPP=1 ;;
    --all)           WITH_SDRTRUNK=1; WITH_OWRX=1; WITH_ADSB=1 ;;
    -h|--help)       usage ;;
    *) echo "Unknown option: $1"; usage ;;
  esac
  shift
done

# ---------- output helpers ----------
LOG="$HOME/ham-bootstrap-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1
c_b=$'\e[1;34m'; c_g=$'\e[1;32m'; c_y=$'\e[1;33m'; c_r=$'\e[1;31m'; c_0=$'\e[0m'
step() { printf '\n%s==> %s%s\n' "$c_b" "$*" "$c_0"; }
ok()   { printf '%s  ✓ %s%s\n' "$c_g" "$*" "$c_0"; }
warn() { printf '%s  ! %s%s\n' "$c_y" "$*" "$c_0"; }
die()  { printf '%s  ✗ %s%s\n' "$c_r" "$*" "$c_0"; exit 1; }
FAILED=()
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# ---------- preflight ----------
step "Preflight"
[[ $EUID -eq 0 ]] && die "Run as your normal user, not root. The script uses sudo where needed."
[[ -r /etc/os-release ]] || die "No /etc/os-release"
# shellcheck disable=SC1091
. /etc/os-release
DISTRO="${ID:-unknown}"; CODENAME="${VERSION_CODENAME:-unknown}"
case "$DISTRO" in
  debian|ubuntu|raspbian) ok "$PRETTY_NAME ($CODENAME)" ;;
  *) [[ "${ID_LIKE:-}" == *debian* ]] && warn "$PRETTY_NAME is Debian-like — continuing" || die "Not Debian-based: $PRETTY_NAME" ;;
esac
ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
  amd64) GH_ARCH_RE='amd64|x86_64|x64'; SDRTRUNK_ARCH='linux-x86_64' ;;
  arm64) GH_ARCH_RE='arm64|aarch64';     SDRTRUNK_ARCH='linux-aarch64' ;;
  *) die "Unsupported architecture: $ARCH (amd64/arm64 only)" ;;
esac
ok "Arch: $ARCH, kernel $(uname -r)"
[[ -r /proc/device-tree/model ]] && ok "Board: $(tr -d '\0' < /proc/device-tree/model)"
MEM_GB=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 / 1024 ))
JOBS=$(nproc); (( MEM_GB < 8 )) && JOBS=4; (( MEM_GB < 4 )) && JOBS=2
ok "RAM ${MEM_GB}GB → source builds use -j$JOBS"

sudo -v || die "sudo required"
( while kill -0 $$ 2>/dev/null; do sudo -n true; sleep 50; done ) 2>/dev/null &

# ---------- helpers ----------
# install every package from the list that has an apt candidate; record the rest
apt_group() {
  local label="$1"; shift
  local have=() p cand
  for p in "$@"; do
    cand=$(apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/{print $2}')
    if [[ -n "$cand" && "$cand" != "(none)" ]]; then have+=("$p")
    else warn "not in apt: $p"; FAILED+=("apt:$p"); fi
  done
  ((${#have[@]})) || return 0
  if sudo apt-get install -y --no-install-recommends "${have[@]}"; then ok "$label: ${have[*]}"
  else
    warn "$label: group install failed, retrying one by one"
    for p in "${have[@]}"; do
      sudo apt-get install -y --no-install-recommends "$p" && ok "$p" || { warn "FAILED: $p"; FAILED+=("apt:$p"); }
    done
  fi
}
# first package name in the list with an apt candidate
apt_pick() {
  local p cand
  for p in "$@"; do
    cand=$(apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/{print $2}')
    [[ -n "$cand" && "$cand" != "(none)" ]] && { echo "$p"; return 0; }
  done
  return 1
}
# print first release asset URL matching an extended regex. $1=owner/repo $2=release ("latest" or tag) $3=regex
gh_asset() {
  local api="https://api.github.com/repos/$1/releases/latest"
  [[ "$2" != latest ]] && api="https://api.github.com/repos/$1/releases/tags/$2"
  curl -fsSL "$api" | grep -o '"browser_download_url": *"[^"]*"' | cut -d'"' -f4 | grep -E "$3" | head -1
}
install_deb_url() {   # $1=url $2=label
  local f; f="$WORK/$(basename "$1")"
  curl -fL --retry 3 "$1" -o "$f" && sudo apt-get install -y "$f" && { ok "$2 ($(basename "$1"))"; return 0; }
  warn "FAILED: $2 from $1"; FAILED+=("$2"); return 1
}

# ---------- base ----------
step "System update and base packages"
sudo apt-get update || die "apt update failed"
sudo apt-get -y full-upgrade || warn "full-upgrade had errors — check the log"
apt_group "base" build-essential cmake pkg-config git curl ca-certificates unzip pipx \
  pavucontrol qpwgraph mesa-utils usbutils

# ---------- groups + udev ----------
step "Device access: groups and udev"
for g in dialout plugdev; do
  getent group "$g" >/dev/null && sudo usermod -aG "$g" "$USER" && ok "Added $USER to $g"
done
getent group sdr >/dev/null || sudo groupadd -r sdr
sudo usermod -aG sdr "$USER" && ok "Added $USER to sdr"
sudo tee /etc/udev/rules.d/60-ham-sdr.rules >/dev/null <<'EOF'
# written by debian-ham-bootstrap.sh
# RTL2832U (generic + RTL-SDR Blog)
SUBSYSTEM=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="2838", GROUP="sdr", MODE="0660", TAG+="uaccess"
SUBSYSTEM=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="2832", GROUP="sdr", MODE="0660", TAG+="uaccess"
# HackRF One / rad1o
SUBSYSTEM=="usb", ATTRS{idVendor}=="1d50", ATTRS{idProduct}=="6089", GROUP="sdr", MODE="0660", TAG+="uaccess"
SUBSYSTEM=="usb", ATTRS{idVendor}=="1d50", ATTRS{idProduct}=="cc15", GROUP="sdr", MODE="0660", TAG+="uaccess"
# Airspy R2/Mini, Airspy HF+
SUBSYSTEM=="usb", ATTRS{idVendor}=="1d50", ATTRS{idProduct}=="60a1", GROUP="sdr", MODE="0660", TAG+="uaccess"
SUBSYSTEM=="usb", ATTRS{idVendor}=="03eb", ATTRS{idProduct}=="800c", GROUP="sdr", MODE="0660", TAG+="uaccess"
EOF
sudo tee /etc/modprobe.d/blacklist-rtl-dvb.conf >/dev/null <<'EOF'
# written by debian-ham-bootstrap.sh — keep the DVB-T driver off RTL2832U dongles
blacklist dvb_usb_rtl28xxu
blacklist rtl2832
blacklist rtl2830
EOF
sudo modprobe -r dvb_usb_rtl28xxu 2>/dev/null || true
sudo udevadm control --reload-rules && sudo udevadm trigger
ok "udev rules + DVB blacklist in place"

# ---------- SDR core ----------
step "SDR drivers and core"
apt_group "SDR core" rtl-sdr librtlsdr-dev soapysdr-tools libsoapysdr-dev \
  soapysdr-module-rtlsdr soapysdr-module-hackrf soapysdr-module-airspy \
  hackrf libhackrf-dev airspy libairspy-dev libairspyhf-dev libhamlib-utils

if (( RTL_V4 )); then
  step "rtl-sdr-blog driver (V4) → /usr/local"
  if git clone --depth 1 https://github.com/rtlsdrblog/rtl-sdr-blog "$WORK/rtl-sdr-blog" \
     && cmake -S "$WORK/rtl-sdr-blog" -B "$WORK/rtl-sdr-blog/build" -DINSTALL_UDEV_RULES=OFF -DDETACH_KERNEL_DRIVER=ON \
     && make -C "$WORK/rtl-sdr-blog/build" -j"$JOBS" \
     && sudo make -C "$WORK/rtl-sdr-blog/build" install; then
    sudo ldconfig
    ok "rtl-sdr-blog installed. /usr/local/lib wins over the distro lib; verify with: ldd \$(which rtl_test) | grep rtlsdr"
  else warn "FAILED: rtl-sdr-blog build"; FAILED+=("rtl-sdr-blog"); fi
fi

# ---------- receivers / analysis ----------
step "SDR receivers and analysis"
apt_group "receivers" gnuradio gr-osmosdr gqrx-sdr sdrangel inspectrum
if apt_pick urh >/dev/null; then apt_group "urh" urh
elif pipx install urh; then ok "urh (pipx)"; else warn "FAILED: urh"; FAILED+=("urh"); fi

step "SDR++"
SDRPP_OK=0
if (( ! BUILD_SDRPP )); then
  url=$(gh_asset AlexandreRossi/SDRPlusPlus nightly "sdrpp_${DISTRO}_${CODENAME}_(${GH_ARCH_RE})\.deb$" 2>/dev/null)
  [[ -z "$url" ]] && url=$(gh_asset AlexandreRossi/SDRPlusPlus nightly "${CODENAME}.*(${GH_ARCH_RE})\.deb$" 2>/dev/null)
  if [[ -n "$url" ]]; then install_deb_url "$url" "sdrpp" && SDRPP_OK=1
  else warn "No prebuilt SDR++ .deb for ${DISTRO} ${CODENAME}/${ARCH} — building from source"; fi
fi
if (( ! SDRPP_OK )); then
  VOLK=$(apt_pick libvolk-dev libvolk2-dev) || VOLK=""
  apt_group "SDR++ build deps" libfftw3-dev libglfw3-dev ${VOLK:+"$VOLK"} libzstd-dev \
    librtaudio-dev libiio-dev libad9361-dev
  if git clone --depth 1 https://github.com/AlexandreRossi/SDRPlusPlus "$WORK/sdrpp" \
     && cmake -S "$WORK/sdrpp" -B "$WORK/sdrpp/build" -DCMAKE_BUILD_TYPE=Release \
     && make -C "$WORK/sdrpp/build" -j"$JOBS" \
     && sudo make -C "$WORK/sdrpp/build" install; then
    sudo ldconfig; ok "SDR++ built and installed to /usr"
  else warn "FAILED: SDR++ source build (see log)"; FAILED+=("sdrpp"); fi
fi

# ---------- radio programming ----------
step "Radio programming (Baofeng / AnyTone)"
apt_group "CHIRP deps" python3-wxgtk4.0 python3-serial python3-requests python3-six python3-yattag python3-lark
CHIRP_BASE="https://archive.chirpmyradio.com/chirp_next"
build=$(curl -fsSL "$CHIRP_BASE/" | grep -o 'next-[0-9]\{8\}' | sort -u | tail -1)
whl=""; [[ -n "$build" ]] && whl=$(curl -fsSL "$CHIRP_BASE/$build/" | grep -o 'chirp-[^"<>]*\.whl' | head -1)
if [[ -n "$whl" ]] && curl -fL "$CHIRP_BASE/$build/$whl" -o "$WORK/$whl" \
   && pipx install --force --system-site-packages "$WORK/$whl"; then
  ok "CHIRP-next $build (run: chirp)"
else warn "FAILED: CHIRP-next — grab the wheel manually from $CHIRP_BASE"; FAILED+=("chirp-next"); fi
apt_group "AnyTone" qdmr

# ---------- digital modes / logging ----------
step "Digital modes, rig control, logging"
apt_group "digital modes" wsjtx js8call fldigi flrig flmsg flamp flwrap qsstv
apt_group "logging" qlog trustedqsl

# ---------- packet / APRS / Winlink ----------
step "Packet, APRS, Winlink"
apt_group "packet/APRS" direwolf xastir ax25-tools ax25-apps
if ! command -v pat >/dev/null; then
  url=$(gh_asset la5nta/pat latest "linux_(${GH_ARCH_RE})\.deb$")
  [[ -n "$url" ]] && install_deb_url "$url" "pat" || { warn "FAILED: no Pat .deb for $ARCH"; FAILED+=("pat"); }
else ok "pat (already installed)"; fi

# ---------- decoders / sats / antennas ----------
step "Decoders, satellites, antenna modeling"
apt_group "decoders" rtl-433 multimon-ng
apt_group "sats/antennas" gpredict xnec2c
if apt_pick satdump >/dev/null; then apt_group "satdump" satdump
elif ! command -v satdump >/dev/null; then
  url=$(gh_asset SatDump/SatDump latest "${CODENAME}.*(${GH_ARCH_RE})\.deb$")
  [[ -n "$url" ]] && install_deb_url "$url" "satdump" \
    || { warn "No SatDump package for ${CODENAME}/${ARCH} — build per SatDump README"; FAILED+=("satdump"); }
fi

# ---------- python tools ----------
step "Python tools via pipx"
pipx ensurepath >/dev/null
for p in meshtastic esptool; do
  if pipx list --short 2>/dev/null | grep -q "^$p "; then ok "$p (already installed)"
  elif pipx install "$p"; then ok "$p"
  else warn "FAILED: pipx $p"; FAILED+=("pipx:$p"); fi
done

# ---------- SDRTrunk ----------
if (( WITH_SDRTRUNK )); then
  step "SDRTrunk"
  url=$(gh_asset DSheirer/sdrtrunk latest "${SDRTRUNK_ARCH}[^/]*\.zip$")
  if [[ -n "$url" ]] && curl -fL "$url" -o "$WORK/sdrtrunk.zip" && unzip -q "$WORK/sdrtrunk.zip" -d "$WORK/st"; then
    sudo rm -rf /opt/sdrtrunk
    sudo mv "$WORK"/st/sdr-trunk-* /opt/sdrtrunk
    sudo ln -sf /opt/sdrtrunk/bin/sdr-trunk /usr/local/bin/sdrtrunk
    ok "SDRTrunk → /opt/sdrtrunk (run: sdrtrunk)"
  else warn "FAILED: SDRTrunk download/extract"; FAILED+=("sdrtrunk"); fi
fi

# ---------- ADS-B ----------
if (( WITH_ADSB )); then
  step "readsb + tar1090 (wiedehopf)"
  for s in "readsb:https://raw.githubusercontent.com/wiedehopf/adsb-scripts/master/readsb-install.sh" \
           "tar1090:https://raw.githubusercontent.com/wiedehopf/tar1090/master/install.sh"; do
    name="${s%%:*}"; src="${s#*:}"
    if curl -fsSL "$src" -o "$WORK/$name-install.sh" && sudo bash "$WORK/$name-install.sh"; then ok "$name"
    else warn "FAILED: $name installer"; FAILED+=("$name"); fi
  done
  read -rp "  Station lat,lon for readsb (blank to skip, e.g. 29.90,-81.31): " LL
  if [[ "$LL" =~ ^-?[0-9.]+,-?[0-9.]+$ ]] && command -v readsb-set-location >/dev/null; then
    sudo readsb-set-location "${LL%,*}" "${LL#*,}" && ok "readsb location set"
  fi
  ok "tar1090 at http://$(hostname)/tar1090  (pin readsb to a dongle: --device <serial> in /etc/default/readsb)"
fi

# ---------- OpenWebRX+ ----------
if (( WITH_OWRX )); then
  step "OpenWebRX+ (Docker)"
  if ! command -v docker >/dev/null; then
    apt_group "docker" docker.io
  fi
  if ! sudo docker compose version &>/dev/null && ! command -v docker-compose >/dev/null; then
    DCPKG=$(apt_pick docker-compose-v2 docker-compose) && apt_group "compose" "$DCPKG"
  fi
  sudo systemctl enable --now docker
  sudo usermod -aG docker "$USER"
  if sudo docker compose version &>/dev/null; then DC=(sudo docker compose)
  elif command -v docker-compose >/dev/null; then DC=(sudo docker-compose)
  else DC=(); warn "No docker compose available"; FAILED+=("docker-compose"); fi
  OWRX_DIR="$HOME/ham-stack/openwebrx"
  mkdir -p "$OWRX_DIR/settings"
  if [[ ! -f "$OWRX_DIR/.admin-password" ]]; then
    (umask 077; head -c 24 /dev/urandom | base64 | tr -d '/+=' > "$OWRX_DIR/.admin-password")
  fi
  (umask 077; cat > "$OWRX_DIR/.env" <<EOF
OPENWEBRX_ADMIN_USER=admin
OPENWEBRX_ADMIN_PASSWORD=$(cat "$OWRX_DIR/.admin-password")
EOF
  )
  cat > "$OWRX_DIR/compose.yaml" <<'EOF'
# written by debian-ham-bootstrap.sh
services:
  openwebrx:
    image: slechev/openwebrxplus:latest
    container_name: openwebrx
    restart: unless-stopped
    ports:
      - "8073:8073"
    devices:
      - /dev/bus/usb:/dev/bus/usb
    volumes:
      - ./settings:/var/lib/openwebrx
    env_file: .env
EOF
  if ((${#DC[@]})) && "${DC[@]}" -f "$OWRX_DIR/compose.yaml" up -d; then
    ok "OpenWebRX+ on http://$(hostname):8073  (admin password in $OWRX_DIR/.admin-password)"
  else warn "FAILED: OpenWebRX+ container"; FAILED+=("openwebrx"); fi
fi

# ---------- rtl_433 -> MQTT ----------
if [[ -n "$MQTT_HOST" ]]; then
  step "rtl_433 → MQTT service ($MQTT_HOST)"
  command -v rtl_433 >/dev/null || warn "rtl_433 isn't installed — the service will fail until it is"
  read -rp "  MQTT username (blank for none): " MQ_USER
  MQ_PASS=""
  [[ -n "$MQ_USER" ]] && { read -rsp "  MQTT password: " MQ_PASS; echo; }
  read -rp "  rtl_433 device (index like 0, or :SERIAL — set serials with rtl_eeprom -s) [0]: " MQ_DEV
  MQ_DEV="${MQ_DEV:-0}"
  sudo mkdir -p /etc/rtl_433
  sudo install -m 640 -g sdr /dev/null /etc/rtl_433/mqtt.env
  sudo tee /etc/rtl_433/mqtt.env >/dev/null <<EOF
MQTT_HOST=$MQTT_HOST
MQTT_PORT=1883
MQTT_USER=$MQ_USER
MQTT_PASS=$MQ_PASS
RTL433_DEVICE=$MQ_DEV
EOF
  sudo tee /usr/local/bin/rtl433-mqtt >/dev/null <<'EOF'
#!/usr/bin/env bash
# written by debian-ham-bootstrap.sh
set -euo pipefail
url="mqtt://${MQTT_HOST}:${MQTT_PORT:-1883},retain=0,devices=rtl_433[/model][/id]"
[[ -n "${MQTT_USER:-}" ]] && url+=",user=${MQTT_USER},pass=${MQTT_PASS}"
exec rtl_433 -d "${RTL433_DEVICE:-0}" -M time:iso -M level -M protocol -F "$url"
EOF
  sudo chmod 755 /usr/local/bin/rtl433-mqtt
  sudo tee /etc/systemd/system/rtl433-mqtt.service >/dev/null <<EOF
# written by debian-ham-bootstrap.sh
[Unit]
Description=rtl_433 to MQTT
After=network-online.target
Wants=network-online.target

[Service]
User=$USER
Group=sdr
EnvironmentFile=/etc/rtl_433/mqtt.env
ExecStart=/usr/local/bin/rtl433-mqtt
Restart=on-failure
RestartSec=10
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK

[Install]
WantedBy=multi-user.target
EOF
  sudo systemctl daemon-reload
  sudo systemctl enable rtl433-mqtt.service
  ok "rtl433-mqtt.service enabled (starts after reboot; check: journalctl -u rtl433-mqtt -f)"
fi

# ---------- summary ----------
step "GPU check (SDR++ / SDRangel need working GL)"
if command -v glxinfo >/dev/null && [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
  glxinfo -B 2>/dev/null | grep -E 'OpenGL renderer|OpenGL version' | sed 's/^/  /'
  glxinfo -B 2>/dev/null | grep -qi 'llvmpipe' && warn "Software rendering (llvmpipe) — waterfalls will be slow. Check your GPU driver."
else
  warn "No display session — run 'glxinfo -B' from the desktop later."
fi

step "Done"
ok "Log: $LOG"
if ((${#FAILED[@]})); then
  warn "These didn't install (often just not packaged for ${CODENAME} — see notes):"
  printf '    - %s\n' "${FAILED[@]}"
fi
cat <<'EOF'

  Next steps:
    1. REBOOT (group membership, udev rules, DVB blacklist all need it)
    2. Plug in a dongle and run: rtl_test -t     (V4 should say "RTL-SDR Blog V4 Detected")
    3. Multiple dongles: give each a unique serial (rtl_eeprom -d 0 -s 00000433) and address by serial
       in rtl_433 (-d :00000433), readsb (--device), SDR++ and OpenWebRX+
    4. pipx tools (chirp, meshtastic, esptool) need a new shell for PATH
    5. Not automated: Dire Wolf / Pat station config (callsign, audio device), dsd-fme (source build),
       JS8Call/qdmr if your release doesn't package them (upstream .deb / AppImage)
EOF
