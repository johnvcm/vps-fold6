#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# vps-runner.sh — watchdog único do VPS (substitui o systemd)
#
# Fica em loop: se caddy, túnel ou algum projeto morrer, sobe de novo.
# Respeita ENABLED=0 em meta.env (use 'vpsctl down <nome>').
# Iniciado por ~/.termux/boot/90-vps.sh ou manualmente.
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

# Mantém a CPU acordada: sem isso o Android suspende e o servidor "morre".
termux-wake-lock >/dev/null 2>&1 || true

# Sobe algo que deveria estar vivo, mas só se a última tentativa foi há > 45 s
# (evita loop de restart num app que quebrou). Usa um arquivo marcador porque
# o "stat -c" não é confiável no Android.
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
  log "subindo $name"
  "$@" || log "falha ao subir $name"
}

tick() {
  rotate_log "$LOG_DIR/runner.log" 2000000

  # Backup diário: roda no primeiro tick depois da hora configurada. Fica em
  # background para não segurar o watchdog (tar + pg_dump levam alguns segundos).
  if backup_devido; then
    echo "$(date +%Y-%m-%d)" > "$BACKUP_MARCA"
    log "backup diário iniciado"
    nohup bash -c "source '$SELF_DIR/vps-lib.sh'; ensure_dirs; load_global; backup_rodar" \
      >> "$LOG_DIR/backup.log" 2>&1 &
  fi

  # Bancos compartilhados: se caírem, todo mundo perde conexão. Ficam no Termux
  # (não no container) — pela mesma razão explicada em vps-lib.sh.
  # Tentativa no máximo a cada 5 min: se o initdb travar, não pode haver duas
  # tentativas em cima do mesmo PGDATA.
  if command -v psql >/dev/null 2>&1 && ! pg_running; then
    local marker="$STATE_DIR/postgres.try" now last
    now=$(date +%s); last=$(cat "$marker" 2>/dev/null || echo 0)
    if [ $((now - last)) -ge 300 ]; then
      echo "$now" > "$marker"
      log "postgres fora do ar — tentando subir"
      pg_ensure >/dev/null 2>&1 || log "postgres continua fora"
    fi
  fi
  if command -v redis-server >/dev/null 2>&1 && ! redis_running; then
    redis_ensure >/dev/null 2>&1 || log "redis fora do ar"
  fi

  if [ "${EDGE_ENABLED:-1}" = "1" ]; then
    ensure caddy start_caddy
    if [ -n "$TUNNEL_TOKEN" ] || [ -f "$EDGE_DIR/credentials.json" ]; then
      ensure cloudflared start_tunnel
    fi
    # tailscaled cai junto com qualquer coisa no Android: mantém vivo, e o
    # Funnel reaproveita as rotas salvas no estado.
    if ts_ok && ! ts_running; then
      ts_ensure >/dev/null 2>&1 || log "tailscale fora do ar"
    fi
  fi

  # Painel OLED: depois de ativado com 'vpsctl tela', volta a subir com o
  # servidor (inclusive após reboot).
  if [ -f "$STATE_DIR/tela.ativo" ]; then
    ensure tela tela_start
  fi

  local app
  for app in $(list_apps); do
    [ "$(get_meta "$app" ENABLED 2>/dev/null)" = "1" ] || continue
    ensure "$app" start_project "$app"
  done
}

SLEEP=20
log "runner iniciado (pid $$)"

while :; do
  tick
  [ "$BOOT_ONCE" = 1 ] && exit 0
  sleep "$SLEEP"
done
