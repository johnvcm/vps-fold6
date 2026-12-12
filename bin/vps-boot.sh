#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# vps-boot.sh — sobe tudo na ordem certa depois de um boot do Android.
# Chamado por ~/.termux/boot/90-vps.sh (domínio SELinux normal do app).
#
# Ordem: bancos (criam o cluster se faltar) → watchdog.
# Rodar isto de dentro do app importa: processos iniciados por `adb shell
# run-as com.termux` ficam em `runas_app`, e ali o initdb do Postgres trava em
# "selecting default max_connections".
# ============================================================================
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SELF_DIR/vps-lib.sh"

ensure_dirs
load_global
termux-wake-lock >/dev/null 2>&1 || true

# SSH primeiro: é o console. Sem ele, um problema nos bancos me deixa sem acesso.
# (No boot normal quem chama isto já subiu o sshd; rodando na mão, isto cobre.)
if ! pgrep -f "/sshd$" >/dev/null 2>&1 && ! pgrep -x sshd >/dev/null 2>&1; then
  sshd >/dev/null 2>&1 || true
fi

pg_ensure     >> "$LOG_DIR/boot.log" 2>&1 || true
redis_ensure  >> "$LOG_DIR/boot.log" 2>&1 || true

# Tailscale + Funnel (modo público sem domínio). Se o tailscaled já está logado,
# as rotas salvas voltam a valer sozinhas.
ts_ensure >> "$LOG_DIR/boot.log" 2>&1 || true
ts_ready && funnel_sync >> "$LOG_DIR/boot.log" 2>&1 || true

if ! pgrep -f "vps-runner.sh" >/dev/null 2>&1; then
  nohup "$SELF_DIR/vps-runner.sh" >> "$LOG_DIR/boot.log" 2>&1 &
fi
