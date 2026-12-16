#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# vps-boot.sh — starts everything in the right order after an Android boot.
# Called by ~/.termux/boot/90-vps.sh (normal SELinux domain of the app).
#
# Order: databases (create the cluster if missing) → watchdog.
# Running this from inside the app matters: processes started by `adb shell
# run-as com.termux` stay in `runas_app`, and there the Postgres initdb hangs at
# "selecting default max_connections".
# ============================================================================
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SELF_DIR/vps-lib.sh"

ensure_dirs
load_global
migrate_legacy_layout >/dev/null 2>&1 || true
termux-wake-lock >/dev/null 2>&1 || true

# SSH first: it is the console. Without it, a database problem leaves me locked out.
# (On a normal boot whoever calls this already started sshd; running manually, this covers it.)
if ! pgrep -f "/sshd$" >/dev/null 2>&1 && ! pgrep -x sshd >/dev/null 2>&1; then
  sshd >/dev/null 2>&1 || true
fi

pg_ensure     >> "$LOG_DIR/boot.log" 2>&1 || true
redis_ensure  >> "$LOG_DIR/boot.log" 2>&1 || true

# Tailscale + Funnel (public mode without a domain). If tailscaled is already
# logged in, the saved routes come back on their own.
ts_ensure >> "$LOG_DIR/boot.log" 2>&1 || true
ts_ready && funnel_sync >> "$LOG_DIR/boot.log" 2>&1 || true

if ! pgrep -f "vps-runner.sh" >/dev/null 2>&1; then
  nohup "$SELF_DIR/vps-runner.sh" >> "$LOG_DIR/boot.log" 2>&1 &
fi
