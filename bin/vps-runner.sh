#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# vps-runner.sh — single VPS watchdog (replaces systemd)
#
# Runs in a loop: if caddy, the tunnel or any project dies, it starts it again.
# Respects ENABLED=0 in meta.env (use 'vpsctl down <name>').
# Started by ~/.termux/boot/90-vps.sh or manually.
# ============================================================================
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SELF_DIR/vps-lib.sh"

ensure_dirs
load_global

BOOT_ONCE=0
[ "${1:-}" = "--once" ] && BOOT_ONCE=1

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_DIR/runner.log"; }

# Keeps the CPU awake: without this Android suspends and the server "dies".
termux-wake-lock >/dev/null 2>&1 || true

# Starts something that should be alive, but only if the last attempt was > 45 s
# ago (avoids a restart loop for an app that crashed). Uses a marker file because
# "stat -c" is not reliable on Android.
ensure() {
  local name=$1; shift
  local marker="$STATE_DIR/$name.try" now last
  pid_alive "$STATE_DIR/$name.pid" && return 0

  now=$(date +%s)
  last=$(cat "$marker" 2>/dev/null || echo 0)
  if [ $((now - last)) -lt 45 ]; then
    return 0
  fi
  echo "$now" > "$marker"
  log "starting $name"
  "$@" || log "failed to start $name"
}

tick() {
  rotate_log "$LOG_DIR/runner.log" 2000000

  # Daily backup: runs on the first tick after the configured hour. Runs in the
  # background so it does not block the watchdog (tar + pg_dump take a few seconds).
  if backup_devido; then
    echo "$(date +%Y-%m-%d)" > "$BACKUP_MARCA"
    log "daily backup started"
    nohup bash -c "source '$SELF_DIR/vps-lib.sh'; ensure_dirs; load_global; backup_rodar" \
      >> "$LOG_DIR/backup.log" 2>&1 &
  fi

  # Shared databases: if they go down, everyone loses connection. They run in
  # Termux (not in the container) — for the same reason explained in vps-lib.sh.
  # Attempt at most every 5 min: if initdb hangs, there must not be two
  # attempts on the same PGDATA.
  if command -v psql >/dev/null 2>&1 && ! pg_running; then
    local marker="$STATE_DIR/postgres.try" now last
    now=$(date +%s); last=$(cat "$marker" 2>/dev/null || echo 0)
    if [ $((now - last)) -ge 300 ]; then
      echo "$now" > "$marker"
      log "postgres down — trying to start it"
      pg_ensure >/dev/null 2>&1 || log "postgres still down"
    fi
  fi
  if command -v redis-server >/dev/null 2>&1 && ! redis_running; then
    redis_ensure >/dev/null 2>&1 || log "redis down"
  fi

  if [ "${EDGE_ENABLED:-1}" = "1" ]; then
    ensure caddy start_caddy
    if [ -n "$TUNNEL_TOKEN" ] || [ -f "$EDGE_DIR/credentials.json" ]; then
      ensure cloudflared start_tunnel
    fi
    # tailscaled goes down with anything on Android: keep it alive, and
    # Funnel reuses the routes saved in the state.
    if ts_ok && ! ts_running; then
      ts_ensure >/dev/null 2>&1 || log "tailscale down"
    fi
  fi

  # OLED panel: once enabled with 'vpsctl panel', comes back up with the
  # server (including after a reboot). Legacy tela.ativo still recognized.
  if [ -f "$STATE_DIR/panel.enabled" ] || [ -f "$STATE_DIR/tela.ativo" ]; then
    ensure panel panel_start
  fi

  local app
  for app in $(list_apps); do
    [ "$(get_meta "$app" ENABLED 2>/dev/null)" = "1" ] || continue
    ensure "$app" start_project "$app"
  done
}

SLEEP=20
log "runner started (pid $$)"

while :; do
  tick
  [ "$BOOT_ONCE" = 1 ] && exit 0
  sleep "$SLEEP"
done
