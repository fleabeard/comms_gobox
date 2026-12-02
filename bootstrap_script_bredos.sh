#!/usr/bin/env bash
# bredos-ham-bootstrap.sh — Ham radio / SDR workstation bootstrap for BredOS (Arch Linux ARM, aarch64)
# Target: Indiedroid Nova (RK3588S). Should work on any BredOS / ALARM aarch64 box.
#
# Usage: ./bredos-ham-bootstrap.sh [options]
#   --no-upgrade          Skip the full system upgrade (NOT recommended on Arch: partial upgrades break things)
#   --rtl-v4              Use rtl-sdr-blog-git (required for RTL-SDR Blog V4 dongles) instead of stock rtl-sdr
#   --with-sdrangel       Build SDRangel (long AUR build — expect an hour+ on the Nova)
#   --with-sdrtrunk       Install SDRTrunk aarch64 release to /opt/sdrtrunk
#   --openwebrx           Deploy OpenWebRX+ in Docker on :8073 (will claim whatever dongle it's given)
#   --rtl433-mqtt HOST    Install an rtl_433 -> MQTT systemd service pointed at HOST (e.g. your HA broker)
#   --all                 Everything above except --rtl-v4 and --rtl433-mqtt
#   -h, --help            Show this help
#
# Re-runnable: packages use --needed, configs are overwritten idempotently.
# A log is written to ~/ham-bootstrap-<timestamp>.log

set -uo pipefail

# ---------- options ----------
DO_UPGRADE=1; RTL_V4=0; WITH_SDRANGEL=0; WITH_SDRTRUNK=0; WITH_OWRX=0; MQTT_HOST=""

usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-upgrade)    DO_UPGRADE=0 ;;
    --rtl-v4)        RTL_V4=1 ;;
    --with-sdrangel) WITH_SDRANGEL=1 ;;
    --with-sdrtrunk) WITH_SDRTRUNK=1 ;;
    --openwebrx)     WITH_OWRX=1 ;;
    --rtl433-mqtt)   MQTT_HOST="${2:?--rtl433-mqtt needs a host}"; shift ;;
    --all)           WITH_SDRANGEL=1; WITH_SDRTRUNK=1; WITH_OWRX=1 ;;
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

# ---------- preflight ----------
step "Preflight"
[[ $EUID -eq 0 ]] && die "Run as your normal user, not root. The script uses sudo where needed."
[[ "$(uname -m)" == "aarch64" ]] || die "Expected aarch64, got $(uname -m)."
command -v pacman >/dev/null || die "pacman not found — this is for Arch-based systems."
grep -qi bredos /etc/os-release 2>/dev/null && ok "BredOS detected" || warn "Not BredOS per /etc/os-release — continuing anyway"
MODEL="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo unknown)"
ok "Board: $MODEL"
ok "Kernel: $(uname -r)"

MEM_GB=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 / 1024 ))
NPROC=$(nproc)
# gnuradio / sdrangel C++ builds eat ~1.5GB per job; keep 4GB/8GB Nova variants out of OOM
JOBS=$NPROC
(( MEM_GB < 8 ))  && JOBS=4
(( MEM_GB < 4 ))  && JOBS=2
ok "RAM: ${MEM_GB}GB, cores: $NPROC → MAKEFLAGS=-j$JOBS"

sudo -v || die "sudo required"
# keep sudo alive through long AUR builds
( while kill -0 $$ 2>/dev/null; do sudo -n true; sleep 50; done ) 2>/dev/null &

# ---------- /boot backup ----------
step "Backing up /boot (rolling release + SBC = keep a way back)"
BOOT_BAK="$HOME/boot-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
if sudo tar -czf "$BOOT_BAK" -C / boot 2>/dev/null; then
  sudo chown "$USER:" "$BOOT_BAK"; ok "Saved $BOOT_BAK"
else
  warn "/boot backup failed — make your own before rebooting after upgrades"
fi

# ---------- base system ----------
step "Base packages and system upgrade"
if (( DO_UPGRADE )); then
  sudo pacman -Syu --noconfirm || die "System upgrade failed — fix that before installing anything else"
else
  warn "Skipping upgrade (--no-upgrade). Partial upgrades on Arch can break shared libs."
  sudo pacman -Sy --noconfirm
fi
sudo pacman -S --needed --noconfirm base-devel git curl python-pipx \
  pipewire pipewire-pulse wireplumber pavucontrol qpwgraph mesa-utils usbutils \
  || die "Base packages failed"

# ---------- makepkg tuning (user-level, doesn't touch /etc/makepkg.conf) ----------
step "makepkg: parallel builds"
mkdir -p "$HOME/.config/pacman"
cat > "$HOME/.config/pacman/makepkg.conf" <<EOF
# written by bredos-ham-bootstrap.sh
MAKEFLAGS="-j$JOBS"
EOF
ok "$HOME/.config/pacman/makepkg.conf → MAKEFLAGS=-j$JOBS"

# ---------- AUR helper ----------
step "AUR helper (yay)"
if ! command -v yay >/dev/null; then
  if ! sudo pacman -S --needed --noconfirm yay 2>/dev/null; then
    tmp=$(mktemp -d)
    git clone --depth 1 https://aur.archlinux.org/yay.git "$tmp/yay" \
      && (cd "$tmp/yay" && makepkg -si --noconfirm --ignorearch) \
      || die "Could not build yay"
    rm -rf "$tmp"
  fi
fi
ok "yay $(yay --version | awk '{print $2}')"

YAY=(yay -S --needed --noconfirm --answerdiff None --answerclean None --removemake --mflags "--ignorearch")

# install first package name that works from a space-separated list of alternatives
pkg() {
  local alt
  for alt in "$@"; do
    if "${YAY[@]}" "$alt"; then ok "$alt"; return 0; fi
  done
  warn "FAILED: $*"; FAILED+=("$1"); return 1
}

# ---------- groups + udev ----------
step "Device access: groups and udev"
sudo usermod -aG uucp "$USER" && ok "Added $USER to uucp (serial programming cables, Digirig CAT)"
getent group sdr >/dev/null || sudo groupadd -r sdr
sudo usermod -aG sdr "$USER" && ok "Added $USER to sdr"
# Deterministic rules so headless services (not just the logged-in seat) can open the dongles
sudo tee /etc/udev/rules.d/60-ham-sdr.rules >/dev/null <<'EOF'
# written by bredos-ham-bootstrap.sh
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
# written by bredos-ham-bootstrap.sh — keep the DVB-T driver off RTL2832U dongles
blacklist dvb_usb_rtl28xxu
blacklist rtl2832
blacklist rtl2830
EOF
sudo modprobe -r dvb_usb_rtl28xxu 2>/dev/null || true
sudo udevadm control --reload-rules && sudo udevadm trigger
ok "udev rules + DVB blacklist in place"

# ---------- SDR core ----------
step "SDR drivers and core"
if (( RTL_V4 )); then
  pacman -Qq rtl-sdr &>/dev/null && sudo pacman -Rdd --noconfirm rtl-sdr
  pkg rtl-sdr-blog-git rtl-sdr-blog
else
  pkg rtl-sdr
fi
pkg soapysdr
pkg soapyrtlsdr soapyrtlsdr-git
pkg hackrf
pkg soapyhackrf soapyhackrf-git
pkg hamlib

step "SDR receivers and analysis"
pkg gnuradio
pkg gnuradio-osmosdr gr-osmosdr-git
pkg gqrx
pkg sdrpp-git sdrplusplus-git
pkg inspectrum inspectrum-git
(( WITH_SDRANGEL )) && pkg sdrangel sdrangel-git

# ---------- radio programming ----------
step "Radio programming (Baofeng / AnyTone)"
pkg chirp-next chirp-daily
pkg qdmr qdmr-git

# ---------- digital modes / logging ----------
step "Digital modes, rig control, logging"
pkg wsjtx wsjtx-improved
pkg js8call js8call-git
pkg fldigi
pkg flrig
pkg flmsg
pkg flamp
pkg qlog qlog-git
pkg qsstv

# ---------- packet / APRS / Winlink ----------
step "Packet, APRS, Winlink"
pkg direwolf direwolf-git
pkg xastir xastir-git
pkg pat pat-git

# ---------- decoders / sats / antennas ----------
step "Decoders, satellites, antenna modeling"
pkg rtl_433 rtl_433-git
pkg multimon-ng multimon-ng-git
pkg dsd-fme-git dsd-fme
pkg readsb readsb-git
pkg satdump satdump-git
pkg gpredict
pkg xnec2c

# ---------- python tools ----------
step "Python tools via pipx"
pipx ensurepath >/dev/null
for p in meshtastic esptool urh; do
  if pipx list --short 2>/dev/null | grep -q "^$p "; then ok "$p (already installed)"
  elif pipx install "$p"; then ok "$p"
  else warn "FAILED: pipx $p"; FAILED+=("pipx:$p"); fi
done

# ---------- SDRTrunk ----------
if (( WITH_SDRTRUNK )); then
  step "SDRTrunk (aarch64 release)"
  url=$(curl -fsSL https://api.github.com/repos/DSheirer/sdrtrunk/releases/latest \
        | grep -o '"browser_download_url": *"[^"]*linux-aarch64[^"]*\.zip"' | head -1 | cut -d'"' -f4)
  if [[ -n "$url" ]]; then
    tmp=$(mktemp -d)
    if curl -fL "$url" -o "$tmp/sdrtrunk.zip" && (cd "$tmp" && bsdtar -xf sdrtrunk.zip); then
      sudo rm -rf /opt/sdrtrunk
      sudo mv "$tmp"/sdr-trunk-* /opt/sdrtrunk
      sudo ln -sf /opt/sdrtrunk/bin/sdr-trunk /usr/local/bin/sdrtrunk
      ok "SDRTrunk → /opt/sdrtrunk (run: sdrtrunk)"
    else warn "FAILED: SDRTrunk download/extract"; FAILED+=("sdrtrunk"); fi
    rm -rf "$tmp"
  else warn "FAILED: no linux-aarch64 asset found in latest SDRTrunk release"; FAILED+=("sdrtrunk"); fi
fi

# ---------- OpenWebRX+ ----------
if (( WITH_OWRX )); then
  step "OpenWebRX+ (Docker)"
  sudo pacman -S --needed --noconfirm docker docker-compose || { FAILED+=("docker"); warn "docker install failed"; }
  sudo systemctl enable --now docker
  sudo usermod -aG docker "$USER"
  OWRX_DIR="$HOME/ham-stack/openwebrx"
  mkdir -p "$OWRX_DIR/settings"
  if [[ ! -f "$OWRX_DIR/.admin-password" ]]; then
    (umask 077; head -c 24 /dev/urandom | base64 | tr -d '/+=' > "$OWRX_DIR/.admin-password")
  fi
  cat > "$OWRX_DIR/.env" <<EOF
OPENWEBRX_ADMIN_USER=admin
OPENWEBRX_ADMIN_PASSWORD=$(cat "$OWRX_DIR/.admin-password")
EOF
  chmod 600 "$OWRX_DIR/.env"
  cat > "$OWRX_DIR/compose.yaml" <<'EOF'
# written by bredos-ham-bootstrap.sh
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
  if sudo docker compose -f "$OWRX_DIR/compose.yaml" up -d; then
    ok "OpenWebRX+ on http://$(hostname):8073  (admin password in $OWRX_DIR/.admin-password)"
  else warn "FAILED: OpenWebRX+ container"; FAILED+=("openwebrx"); fi
fi

# ---------- rtl_433 -> MQTT ----------
if [[ -n "$MQTT_HOST" ]]; then
  step "rtl_433 → MQTT service ($MQTT_HOST)"
  read -rp "  MQTT username (blank for none): " MQ_USER
  MQ_PASS=""
  [[ -n "$MQ_USER" ]] && { read -rsp "  MQTT password: " MQ_PASS; echo; }
  read -rp "  rtl_433 device (index like 0, or :SERIAL — set serials with rtl_eeprom -s) [0]: " MQ_DEV
  MQ_DEV="${MQ_DEV:-0}"
  sudo mkdir -p /etc/rtl_433
  sudo tee /etc/rtl_433/mqtt.env >/dev/null <<EOF
MQTT_HOST=$MQTT_HOST
MQTT_PORT=1883
MQTT_USER=$MQ_USER
MQTT_PASS=$MQ_PASS
RTL433_DEVICE=$MQ_DEV
EOF
  sudo chmod 640 /etc/rtl_433/mqtt.env
  sudo chgrp sdr /etc/rtl_433/mqtt.env
  sudo tee /usr/local/bin/rtl433-mqtt >/dev/null <<'EOF'
#!/usr/bin/env bash
# written by bredos-ham-bootstrap.sh
set -euo pipefail
url="mqtt://${MQTT_HOST}:${MQTT_PORT:-1883},retain=0,devices=rtl_433[/model][/id]"
[[ -n "${MQTT_USER:-}" ]] && url+=",user=${MQTT_USER},pass=${MQTT_PASS}"
exec /usr/bin/rtl_433 -d "${RTL433_DEVICE:-0}" -M time:iso -M level -M protocol -F "$url"
EOF
  sudo chmod 755 /usr/local/bin/rtl433-mqtt
  sudo tee /etc/systemd/system/rtl433-mqtt.service >/dev/null <<EOF
# written by bredos-ham-bootstrap.sh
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
  glxinfo -B 2>/dev/null | grep -qi 'llvmpipe' && warn "Software rendering (llvmpipe) — waterfalls will be slow. Check Panthor/Mesa on your kernel."
else
  warn "No display session — run 'glxinfo -B' from the desktop later. Want 'Mali-G610 (Panthor)' as the renderer."
fi

step "Done"
ok "Log: $LOG"
ok "/boot backup: $BOOT_BAK"
if ((${#FAILED[@]})); then
  warn "These didn't install (try 'yay -Ss <name>' for current package names):"
  printf '    - %s\n' "${FAILED[@]}"
fi
cat <<'EOF'

  Next steps:
    1. REBOOT (group membership, udev rules, DVB blacklist, and any new kernel all need it)
    2. Plug in a dongle and run: rtl_test -t     (V4 should say "RTL-SDR Blog V4 Detected")
    3. If you'll run several dongles, give each a unique serial: rtl_eeprom -d 0 -s 00000433
       then address by serial (rtl_433 -d :00000433, SDR++/OpenWebRX by serial)
    4. pipx tools need a new shell (or: source ~/.bashrc) for PATH
    5. Not automated: tar1090 (its installer assumes apt), readsb service config, Pat/Dire Wolf station config
EOF
