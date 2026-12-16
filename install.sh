#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# install.sh — installs the VPS on Termux (idempotent, can run again)
#
#   bash install.sh
#
# What it does:
#   1. installs Termux packages (proot-distro, openssh, curl, git...)
#   2. copies the kit to ~/vps
#   3. downloads caddy and cloudflared (ARM64 static binaries)
#   4. configures SSH by key
#   5. registers automatic boot (Termux:Boot)
#   6. starts the watchdog
# ============================================================================
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VPS_HOME="${VPS_HOME:-$HOME/vps}"
EDGE_DIR="$VPS_HOME/edge"

C_RESET=$'\e[0m'; C_RED=$'\e[31m'; C_GRN=$'\e[32m'
C_YEL=$'\e[33m'; C_CYA=$'\e[36m'; C_BLD=$'\e[1m'
info() { printf '%s›%s %s\n' "$C_CYA" "$C_RESET" "$*"; }
ok()   { printf '%s✔%s %s\n' "$C_GRN" "$C_RESET" "$*"; }
warn() { printf '%s!%s %s\n' "$C_YEL" "$C_RESET" "$*" >&2; }
die()  { printf '%s✖%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

printf '\n%s VPS on the Galaxy Z Fold 6 — installation%s\n' "$C_BLD" "$C_RESET"
printf '%s────────────────────────────────────────%s\n\n' "$C_YEL" "$C_RESET"

# ---------------------------------------------------------------- 0. environment
[ -n "${PREFIX:-}" ] && [ -d "$PREFIX" ] || die "run this inside Termux (not in adb, not in proot)"
command -v pkg >/dev/null 2>&1 || die "pkg not found — is Termux properly installed?"

# ---------------------------------------------------------------- 1. packages
info "updating Termux packages (may take a while)"
apt -o Dpkg::Options::=--force-confold update >/dev/null 2>&1 || warn "apt update failed; continuing"

# 'pkg' requires a chosen mirror (symlink). Anyone editing sources.list by hand
# leaves this link missing and pkg complains. Recreate it pointing to the default.
[ -e "$PREFIX/etc/termux/chosen_mirrors" ] || \
  ln -sf "$PREFIX/etc/termux/mirrors/default" "$PREFIX/etc/termux/chosen_mirrors" 2>/dev/null || true

info "installing proot-distro, openssh, curl, git, tar, nano, procps, termux-api"
PKGS="proot-distro python openssh curl git tar xz-utils nano procps termux-tools termux-api postgresql redis rclone"
apt -o Dpkg::Options::=--force-confold install -y $PKGS >/dev/null 2>&1 \
  || apt -o Dpkg::Options::=--force-confold full-upgrade -y >/dev/null 2>&1 || true

missing=""
for c in proot-distro curl git tar ssh; do
  command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
done
[ -z "$missing" ] || die "missing:$missing — run 'apt update && apt full-upgrade -y' and try again"

# Termux with a partial upgrade: new libcurl + old openssl = "cannot locate
# symbol SSL_set_quic_tls_early_data_enabled". Only a full-upgrade fixes it.
if ! curl -fsSL --max-time 20 https://packages.termux.dev/apt/termux-main/dists/stable/Release -o /dev/null 2>/dev/null; then
  warn "curl broken (partial upgrade) — fixing with apt full-upgrade"
  apt -o Dpkg::Options::=--force-confold full-upgrade -y >/dev/null 2>&1 || true
  curl -fsSL --max-time 20 https://packages.termux.dev/apt/termux-main/dists/stable/Release -o /dev/null 2>/dev/null \
    || die "curl is still broken: run 'apt full-upgrade -y' manually and try again"
fi

# proot-distro 5.x (OCI containers) is required: 4.x uses another layout and
# lacks install --name / copy / ps / kill.
if ! proot-distro ps -q >/dev/null 2>&1; then
  warn "old proot-distro (4.x). Updating..."
  pkg upgrade -y proot-distro >/dev/null 2>&1 || true
  proot-distro ps -q >/dev/null 2>&1 || \
    die "proot-distro 5.x is required. Run: pkg upgrade proot-distro"
fi
ok "packages ready (proot-distro 5.x)"

# ---------------------------------------------------------------- 2. layout
info "copying kit to $VPS_HOME"
mkdir -p "$VPS_HOME"/{bin,etc,apps,logs,state,edge/bin,backups,docs}
cp -R "$KIT/bin/." "$VPS_HOME/bin/"
cp -R "$KIT/etc/." "$VPS_HOME/etc/"
[ -d "$KIT/docs" ] && cp -R "$KIT/docs/." "$VPS_HOME/docs/"
chmod +x "$VPS_HOME/bin/"*
ok "layout at $VPS_HOME"

# ---------------------------------------------------------------- 2b. databases
# Postgres and Redis run NATIVELY in Termux, not inside the container: under proot
# initdb aborts with "data directory has wrong ownership" (proot emulates root
# and the process runs as postgres). Uses the same vpsctl functions, which create
# the cluster if missing, apply the config and start it. Isolation: 1 database/user
# per project (and one Redis index per project).
info "preparing native Postgres and Redis"
# shellcheck disable=SC1091
. "$VPS_HOME/bin/vps-lib.sh"
ensure_dirs
load_global
if pg_ensure; then
  ok "postgres on 127.0.0.1:$PG_PORT"
else
  warn "postgres did not start — see $LOG_DIR/initdb.log and $LOG_DIR/postgresql.log"
fi
if redis_ensure; then
  ok "redis on 127.0.0.1:$REDIS_PORT"
else
  warn "redis did not start — run: pkg install redis"
fi

# ---------------------------------------------------------------- 3. binaries
download() { # url destination name [verify_command]
  local url=$1 dst=$2 name=$3 ver="${4:---version}"
  if [ -x "$dst" ] && "$dst" $ver >/dev/null 2>&1; then
    ok "$3 already installed"
    return 0
  fi
  info "downloading $3"
  curl -fsSL --retry 3 --max-time 300 "$url" -o "$dst.tmp" || { warn "failed to download $3"; rm -f "$dst.tmp"; return 1; }
  chmod +x "$dst.tmp"
  mv "$dst.tmp" "$dst"
  "$dst" $ver >/dev/null 2>&1 || { warn "$3 downloaded but does not execute on this Android"; return 1; }
  ok "$3 ready"
}

download "https://caddyserver.com/api/download?os=linux&arch=arm64" \
         "$EDGE_DIR/bin/caddy" "caddy" "version"
download "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-arm64" \
         "$EDGE_DIR/bin/cloudflared" "cloudflared" "--version"

# Tailscale: it is the way to publish WITHOUT a domain (Funnel). The binary is
# static and runs in userspace mode (no root, no /dev/net/tun). Failure here does
# not block the rest — only the public mode without a domain becomes unavailable.
if [ -x "$EDGE_DIR/bin/tailscaled" ] && "$EDGE_DIR/bin/tailscaled" --version >/dev/null 2>&1; then
  ok "tailscale already installed"
else
  info "downloading tailscale (public mode without a domain)"
  TS_VER=$(curl -fsSL --max-time 30 https://pkgs.tailscale.com/stable/ 2>/dev/null \
             | grep -oE 'tailscale_[0-9.]+_arm64\.tgz' | sed 's/tailscale_//; s/_arm64\.tgz//' \
             | sort -V | tail -1)
  if [ -n "$TS_VER" ]; then
    TS_TMP="${TMPDIR:-$PREFIX/tmp}/ts.tgz"
    if curl -fsSL --retry 2 --max-time 300 \
         "https://pkgs.tailscale.com/stable/tailscale_${TS_VER}_arm64.tgz" -o "$TS_TMP" \
       && tar -xzf "$TS_TMP" -C "$EDGE_DIR/bin" tailscale tailscaled 2>/dev/null; then
      chmod +x "$EDGE_DIR/bin/tailscale" "$EDGE_DIR/bin/tailscaled"
      ok "tailscale $TS_VER installed"
    else
      warn "did not download tailscale — public mode without a domain stays off"
    fi
    rm -f "$TS_TMP"
  else
    warn "could not find the tailscale version (no network?)"
  fi
fi

# ---------------------------------------------------------------- 4. config
if [ -f "$VPS_HOME/etc/global.env" ]; then
  ok "global.env preserved (not overwritten)"
else
  cp "$VPS_HOME/etc/global.env.example" "$VPS_HOME/etc/global.env"
  ok "global.env created (edit it later if you want)"
fi
# global.env holds the owner configuration (and may contain a token): owner-only read.
chmod 600 "$VPS_HOME/etc/global.env" 2>/dev/null || true

# ---------------------------------------------------------------- 5. SSH
info "configuring SSH (port 8022)"
mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
[ -f "$HOME/.ssh/id_ed25519" ] || ssh-keygen -t ed25519 -N "" -f "$HOME/.ssh/id_ed25519" -C "vps-fold6" >/dev/null
touch "$HOME/.ssh/authorized_keys" && chmod 600 "$HOME/.ssh/authorized_keys"

if [ "${VPS_NO_PROMPT:-0}" != "1" ] && [ -t 0 ]; then
  echo
  echo "Paste the public key of YOUR computer (ssh-ed25519 ...) and press Enter."
  echo "Leave empty to skip and use a password (set it with: passwd)."
  printf '> '
  read -r pubkey || true
  if [ -n "${pubkey:-}" ]; then
    grep -qxF "$pubkey" "$HOME/.ssh/authorized_keys" || echo "$pubkey" >> "$HOME/.ssh/authorized_keys"
    ok "key added"
    SSHD_CONF="$PREFIX/etc/ssh/sshd_config"
    if [ -f "$SSHD_CONF" ] && ! grep -q '^PasswordAuthentication no' "$SSHD_CONF"; then
      printf '\nPasswordAuthentication no\n' >> "$SSHD_CONF"
      ok "SSH password disabled (key only)"
    fi
  fi
fi

pkill -f "sshd" 2>/dev/null || true
sshd 2>/dev/null || true
ok "sshd running on port 8022"
IP=$( (ifconfig 2>/dev/null || ip -4 addr 2>/dev/null) | awk '/inet /{print $2}' | grep -v '^127\.' | head -1)
echo "   Local IP:      ${IP:-see Settings > Wi-Fi}"
echo "   public key of this machine:"; sed 's/^/     /' "$HOME/.ssh/id_ed25519.pub"

# ---------------------------------------------------------------- 6. boot
info "registering automatic boot"
mkdir -p "$HOME/.termux/boot"
cp "$VPS_HOME/etc/termux-boot-90-vps.sh" "$HOME/.termux/boot/90-vps.sh"
chmod +x "$HOME/.termux/boot/90-vps.sh"
ok "~/.termux/boot/90-vps.sh installed"
warn "if the Termux:Boot app is not installed, install it from GitHub and open it once —
       without it the VPS does not come back on its own after a reboot"

# ---------------------------------------------------------------- 7. CLI
ln -sf "$VPS_HOME/bin/vpsctl" "$PREFIX/bin/vpsctl"
ok "command 'vpsctl' available"

# ---------------------------------------------------------------- 8. runner
info "starting watchdog"
pkill -f "vps-runner.sh" 2>/dev/null || true
termux-wake-lock >/dev/null 2>&1 || true
nohup "$VPS_HOME/bin/vps-runner.sh" >> "$VPS_HOME/logs/boot.log" 2>&1 &
sleep 3

# ---------------------------------------------------------------- summary
printf '\n%s────────────────────────────────────────%s\n' "$C_YEL" "$C_RESET"
ok "installation complete"
printf '\n%sStart here:%s\n\n' "$C_BLD" "$C_RESET"
cat <<'EOF'
  vpsctl doctor                      # check if everything is up
  vpsctl ls                          # list projects

  # create a Python project with Postgres
  vpsctl new myapp --type python --repo https://github.com/you/myapp.git

  # publish with HTTPS
  vpsctl edge setup                  # configure the Cloudflare Tunnel
  vpsctl expose myapp myapp.example.com

  # access from another computer (Tailscale or same network)
  ssh -p 8022 u0_aXXX@PHONE_IP
EOF
printf '\n%sReminders:%s\n' "$C_BLD" "$C_RESET"
cat <<'EOF'
  • Settings > Battery > Battery protection → Maximum (80%)
  • Settings > Battery → Termux: "Unrestricted"
  • Developer options → "Disable child process restrictions"
  • Termux:Boot installed and opened once
EOF
printf '\n'
