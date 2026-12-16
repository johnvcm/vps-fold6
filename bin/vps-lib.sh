#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# vps-lib.sh — funções comuns do VPS no Galaxy Z Fold 6
# Carregado por: vpsctl, vps-runner.sh
# Não executar diretamente.
#
# Alvo: Termux + proot-distro >= 5 (containers OCI/Docker, layout
#       $PREFIX/var/lib/proot-distro/containers/<nome>/rootfs).
# ============================================================================

VPS_HOME="${VPS_HOME:-$HOME/vps}"
APPS_DIR="$VPS_HOME/apps"
LOG_DIR="$VPS_HOME/logs"
STATE_DIR="$VPS_HOME/state"
EDGE_DIR="$VPS_HOME/edge"
ETC_DIR="$VPS_HOME/etc"
BACKUP_DIR="$VPS_HOME/backups"
TELA_DIR="$VPS_HOME/tela"

PD_PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
ROOTFS_BASE="$PD_PREFIX/var/lib/proot-distro/containers"
ROOTFS_LEGACY="$PD_PREFIX/var/lib/proot-distro/installed-rootfs"

C_RESET=$'\e[0m'; C_DIM=$'\e[2m'; C_RED=$'\e[31m'
C_GRN=$'\e[32m'; C_YEL=$'\e[33m'; C_CYA=$'\e[36m'; C_BLD=$'\e[1m'

info() { printf '%s›%s %s\n' "$C_CYA" "$C_RESET" "$*"; }
ok()   { printf '%s✔%s %s\n' "$C_GRN" "$C_RESET" "$*"; }
warn() { printf '%s!%s %s\n' "$C_YEL" "$C_RESET" "$*" >&2; }
note() { printf '%s•%s %s\n' "$C_DIM" "$C_RESET" "$*"; }
die()  { printf '%s✖%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
hr()   { printf '%s────────────────────────────────────────────────────────%s\n' "$C_DIM" "$C_RESET"; }

# ---------------------------------------------------------------- configuração
load_global() {
  if [ -f "$ETC_DIR/global.env" ]; then
    set -a
    # shellcheck disable=SC1091
    . "$ETC_DIR/global.env"
    set +a
  fi
  : "${DEFAULT_DISTRO:=debian}"
  : "${EDGE_HTTP_PORT:=8080}"
  : "${TUNNEL_TOKEN:=}"
  : "${TUNNEL_NAME:=vps-fold6}"
  : "${RCLONE_REMOTE:=}"
  : "${EDGE_ENABLED:=1}"
  : "${APP_PORT_BASE:=9001}"
  : "${TZ_APP:=America/Sao_Paulo}"
  : "${PG_PORT:=5432}"
  : "${REDIS_PORT:=6379}"
  # acesso direto (port forward): HTTPS em 8443, porque o Android não abre <1024
  : "${EDGE_HTTPS_PORT:=8443}"
  # backup diário
  : "${BACKUP_HORA:=3}"          # hora local (0-23) em que o backup deve rodar
  : "${BACKUP_DIAS:=14}"         # retenção do modo .tgz (sem restic)
  # restic: snapshots deduplicados. Ex.: rclone:gdrive:backups/fold6
  : "${RESTIC_REPOSITORY:=}"
  : "${RESTIC_KEEP_DAILY:=7}"
  : "${RESTIC_KEEP_WEEKLY:=4}"
  : "${RESTIC_KEEP_MONTHLY:=6}"
  # Hosts extras do túnel, no formato "host=porta host2=porta2". Servem para
  # expor um mesmo app num segundo nome (ex.: auth.dominio -> porta do app)
  # sem passar pelo Caddy por caminho.
  : "${EXTRA_HOSTS:=}"
  # Onde deixar a cópia de recuperação (senha do repositório + instruções).
  # Fica FORA do repositório restic, num diretório próprio.
  : "${BACKUP_RECOVERY_REMOTE:=}"
  : "${EDGE_TLS_HOST:=}"
  : "${EDGE_TLS_CERT:=}"
  : "${EDGE_TLS_KEY:=}"
  export DEFAULT_DISTRO EDGE_HTTP_PORT EDGE_HTTPS_PORT TUNNEL_TOKEN TUNNEL_NAME \
         RCLONE_REMOTE EDGE_ENABLED APP_PORT_BASE TZ_APP PG_PORT REDIS_PORT \
         EDGE_TLS_HOST EDGE_TLS_CERT EDGE_TLS_KEY \
         BACKUP_HORA BACKUP_DIAS RESTIC_REPOSITORY \
         RESTIC_KEEP_DAILY RESTIC_KEEP_WEEKLY RESTIC_KEEP_MONTHLY \
         BACKUP_RECOVERY_REMOTE EXTRA_HOSTS
}

# ------------------------------------------------------------------ bancos nativos
# Postgres e Redis rodam no Termux, FORA do container. Motivo concreto: dentro
# do proot o initdb aborta com "data directory has wrong ownership", porque o
# proot emula root (uid 0) enquanto o processo roda como postgres (uid 101) —
# as duas visões de dono nunca batem. Nativo não tem esse problema, e ainda
# economiza (~80 MB de RAM por app) num aparelho onde RAM é o recurso escasso.
#
# Isolamento continua por projeto: um banco e um usuário Postgres por app, e um
# índice de Redis por app.
PG_DATA="${PG_DATA:-$PD_PREFIX/var/lib/postgresql}"
REDIS_DATA="${REDIS_DATA:-$PD_PREFIX/var/lib/redis}"

pg_running() { pg_isready -h 127.0.0.1 -p "$PG_PORT" -q >/dev/null 2>&1; }

redis_running() {
  command -v redis-cli >/dev/null 2>&1 || return 1
  [ "$(redis-cli -h 127.0.0.1 -p "$REDIS_PORT" ping 2>/dev/null)" = "PONG" ]
}

# um cluster só é válido quando tem global/pg_control; PG_VERSION sozinho pode
# ser resto de um initdb interrompido (foi o que aconteceu no aparelho).
pg_cluster_ok() { [ -f "$PG_DATA/PG_VERSION" ] && [ -f "$PG_DATA/global/pg_control" ]; }

pg_configure() {
  local conf="$PG_DATA/postgresql.conf"
  local sock="$PD_PREFIX/tmp"
  [ -f "$conf" ] || return 0
  # No Android não existe /tmp gravável: o socket tem que ir para $PREFIX/tmp,
  # senão o postgres morre com `could not create lock file "/tmp/.s.PGSQL.5432.lock"`.
  mkdir -p "$sock" 2>/dev/null || true
  if grep -q 'kit vps-fold6' "$conf"; then
    # já configurado antes: só garante que os valores estão certos (idempotente,
    # inclusive para clusters criados por versões antigas do kit)
    sed -i "s|^listen_addresses *=.*|listen_addresses = '127.0.0.1'|" "$conf"
    sed -i "s|^port *=.*|port = $PG_PORT|" "$conf"
    sed -i "s|^unix_socket_directories *=.*|unix_socket_directories = '$sock'|" "$conf"
    sed -i "s|^max_connections *=.*|max_connections = 40|" "$conf"
    return 0
  fi
  {
    printf '\n# --- configurado pelo kit vps-fold6 ---\n'
    printf "listen_addresses = '127.0.0.1'\n"
    printf 'port = %s\n' "$PG_PORT"
    printf "unix_socket_directories = '%s'\n" "$sock"
    printf 'max_connections = 40\n'
    printf 'shared_buffers = 24MB\n'
  } >> "$conf"
}

# cria o cluster se (e só se) não existir um válido
pg_init_cluster() {
  pg_cluster_ok && { pg_configure; return 0; }
  command -v initdb >/dev/null 2>&1 || { warn "postgres não instalado (rode: bash install.sh)"; return 1; }
  info "criando cluster postgres (initdb)"
  mkdir -p "$LOG_DIR" "$PG_DATA"
  rm -rf "$PG_DATA"; mkdir -p "$PG_DATA"
  if timeout 900 initdb -D "$PG_DATA" -A trust -U postgres --encoding=UTF8 --locale=C \
       </dev/null >> "$LOG_DIR/initdb.log" 2>&1; then
    ok "cluster postgres criado"
  else
    warn "initdb falhou/travou — veja $LOG_DIR/initdb.log"
    return 1
  fi
  pg_configure
}

pg_ensure() {
  pg_running && return 0
  pg_init_cluster || return 1
  info "subindo postgres :$PG_PORT"
  pg_ctl -D "$PG_DATA" -l "$LOG_DIR/postgresql.log" -w -t 60 start >/dev/null 2>&1 || true
  pg_running
}

redis_ensure() {
  redis_running && return 0
  command -v redis-server >/dev/null 2>&1 || { warn "redis não instalado (rode: bash install.sh)"; return 1; }
  info "subindo redis :$REDIS_PORT"
  mkdir -p "$REDIS_DATA"
  redis-server --daemonize yes --port "$REDIS_PORT" --bind 127.0.0.1 \
    --dir "$REDIS_DATA" --save '' --appendonly no >/dev/null 2>&1 || true
  sleep 1
  redis_running
}

# consultas administrativas (auth 'trust' em loopback no cluster do Termux)
psql_admin() { psql -h 127.0.0.1 -p "$PG_PORT" -U postgres -tAc "$1" 2>/dev/null; }
pg_db_exists()   { [ "$(psql_admin "SELECT 1 FROM pg_database WHERE datname='$1'")" = "1" ]; }
pg_role_exists() { [ "$(psql_admin "SELECT 1 FROM pg_roles WHERE rolname='$1'")" = "1" ]; }

redis_next_db() {
  local used n
  used=$(grep -hE '^REDIS_DB=' "$APPS_DIR"/*/meta.env 2>/dev/null | cut -d= -f2 | tr -d '"' || true)
  for n in $(seq 0 15); do
    printf '%s\n' "$used" | grep -qx "$n" || { echo "$n"; return 0; }
  done
  echo 0
}

# cria usuário + banco do projeto e imprime a DATABASE_URL
db_create_project() {
  local nome=$1 user db pass idx
  user="$nome"; db="${nome}db"
  pg_ensure || return 1
  pass=$(openssl rand -hex 16 2>/dev/null || od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
  pg_role_exists "$user" || psql_admin "CREATE ROLE \"$user\" LOGIN" >/dev/null
  psql_admin "ALTER ROLE \"$user\" WITH LOGIN PASSWORD '$pass'" >/dev/null
  pg_db_exists "$db" || psql_admin "CREATE DATABASE \"$db\" OWNER \"$user\"" >/dev/null
  idx=$(redis_next_db)
  set_meta "$nome" PG_DB "$db"
  set_meta "$nome" PG_USER "$user"
  set_meta "$nome" PG_PASS "$pass"
  set_meta "$nome" REDIS_DB "$idx"
  printf 'postgresql://%s:%s@127.0.0.1:%s/%s' "$user" "$pass" "$PG_PORT" "$db"
}

# grava /etc/vps/banco.env dentro do rootfs do projeto
write_banco_env() {
  local nome=$1 rf=$2 db user pass idx
  db=$(get_meta "$nome" PG_DB || true)
  [ -n "$db" ] || return 0
  user=$(get_meta "$nome" PG_USER || true)
  pass=$(get_meta "$nome" PG_PASS || true)
  idx=$(get_meta "$nome" REDIS_DB || true)
  mkdir -p "$rf/etc/vps"
  cat > "$rf/etc/vps/banco.env" <<EOF
DATABASE_URL=postgresql://$user:$pass@127.0.0.1:$PG_PORT/$db
PGHOST=127.0.0.1
PGPORT=$PG_PORT
PGUSER=$user
PGPASSWORD=$pass
PGDATABASE=$db
REDIS_URL=redis://127.0.0.1:$REDIS_PORT/${idx:-0}
EOF
  chmod 600 "$rf/etc/vps/banco.env"
}

db_drop_project() {
  local nome=$1 db user
  db=$(get_meta "$nome" PG_DB || true)
  user=$(get_meta "$nome" PG_USER || true)
  pg_running || return 0
  [ -n "$db" ] && { psql_admin "DROP DATABASE IF EXISTS \"$db\" WITH (FORCE)" >/dev/null 2>&1 \
      || psql_admin "DROP DATABASE IF EXISTS \"$db\"" >/dev/null 2>&1; }
  [ -n "$user" ] && psql_admin "DROP ROLE IF EXISTS \"$user\"" >/dev/null 2>&1 || true
}

ensure_dirs() {
  mkdir -p "$APPS_DIR" "$LOG_DIR" "$STATE_DIR" "$EDGE_DIR/bin" "$ETC_DIR" "$BACKUP_DIR"
}

# proot-distro 5 tem "ps" e "copy"; a 4.x (bash) não tem.
pd_v5() { proot-distro ps -q >/dev/null 2>&1; }

# --------------------------------------------------------------------- metadados
list_apps() { ls -1 "$APPS_DIR" 2>/dev/null | grep -v '^\.' || true; }

get_meta() {
  local f="$APPS_DIR/$1/meta.env"
  [ -f "$f" ] || return 1
  grep -E "^$2=" "$f" 2>/dev/null | head -n1 | cut -d= -f2-
}

set_meta() {
  local f="$APPS_DIR/$1/meta.env" k="$2" v="$3" tmp
  mkdir -p "$APPS_DIR/$1"
  touch "$f"
  tmp="$f.tmp"
  # sem sed: evita diferença GNU/BSD e problemas com caracteres especiais
  awk -v k="$k" -v v="$v" '
    BEGIN { done = 0 }
    $0 ~ "^" k "=" { print k "=" v; done = 1; next }
    { print }
    END { if (!done) print k "=" v }
  ' "$f" > "$tmp" && mv "$tmp" "$f"
}

# Lê uma chave de app.env. Para projetos com rootfs, o arquivo vive dentro do
# container (/srv/app.env); estáticos e imagens guardam do lado do Termux.
get_app_env() {
  local f
  if [ -f "$(rootfs_of "$1")/srv/app.env" ] && [ "$(get_meta "$1" TIPO)" != "imagem" ]; then
    f="$(rootfs_of "$1")/srv/app.env"
  elif [ -f "$APPS_DIR/$1/app.env" ]; then
    f="$APPS_DIR/$1/app.env"
  else
    return 1
  fi
  local v
  v=$(grep -E "^$2=" "$f" 2>/dev/null | head -n1 | cut -d= -f2-)
  # os valores são gravados entre aspas (ver env_line); tira-as ao ler
  case "$v" in
    \"*\") v=${v#\"}; v=${v%\"} ;;
    \'*\') v=${v#\'}; v=${v%\'} ;;
  esac
  printf '%s\n' "$v"
  return 0
}

# Escreve KEY="valor" em app.env. As aspas são obrigatórias: o start.sh faz
# `source` do arquivo, e sem elas `START_CMD=python3 /srv/app/app.py` não é
# atribuição nenhuma — o bash atribui START_CMD=python3 e TENTA EXECUTAR
# /srv/app/app.py (foi o que quebrou o primeiro projeto no aparelho).
env_line() {
  local k=$1 v=${2-}
  v=${v//\\/\\\\}
  v=${v//\"/\\\"}
  printf '%s="%s"\n' "$k" "$v"
}

# app.env do projeto (caminho editável pelo usuário)
app_env_path() {
  if [ "$(get_meta "$1" TIPO)" = "static" ] || [ "$(get_meta "$1" TIPO)" = "imagem" ]; then
    echo "$APPS_DIR/$1/app.env"
  else
    echo "$(rootfs_of "$1")/srv/app.env"
  fi
}

container_of() { echo "vps-$1"; }
alias_of()     { container_of "$1"; }

rootfs_of() {
  local a; a=$(container_of "$1")
  if [ -d "$ROOTFS_BASE/$a/rootfs" ]; then
    echo "$ROOTFS_BASE/$a/rootfs"
  elif [ -d "$ROOTFS_LEGACY/$a" ]; then      # layout antigo (proot-distro 4)
    echo "$ROOTFS_LEGACY/$a"
  else
    echo "$ROOTFS_BASE/$a/rootfs"
  fi
}
rootfs_ok() { [ -d "$(rootfs_of "$1")/etc" ]; }

# ------------------------------------------------------------------ tailscale
# Sem domínio próprio, a saída é o Tailscale Funnel: URL pública fixa
# (https://<host>.<tailnet>.ts.net) com TLS válido e sem comprar nada.
#
# Dois detalhes de Android que obrigam o jeito de subir:
#  1. o binário é Go e lê /etc/resolv.conf, que NÃO existe aqui (o Termux usa
#     $PREFIX/etc/resolv.conf) → `proot -b` monta o arquivo;
#  2. sem CA no caminho que o Go espera → SSL_CERT_FILE aponta para o cert.pem
#     do Termux.
# `--tun=userspace-networking` porque sem root não há /dev/net/tun.
TS_DIR="${TS_DIR:-$HOME/.ts}"
TS_BIN="${TS_BIN:-$EDGE_DIR/bin/tailscale}"
TSD_BIN="${TSD_BIN:-$EDGE_DIR/bin/tailscaled}"
TS_SOCK="$TS_DIR/tailscaled.sock"

ts_ok()      { [ -x "$TS_BIN" ] && [ -x "$TSD_BIN" ]; }
ts()         { "$TS_BIN" --socket="$TS_SOCK" "$@"; }
# O daemon roda dentro de proot, então o nome do processo/argv muda. Procura
# pelo argumento estável ("tailscaled --tun") e, como reforço, pelo pidfile.
ts_running() {
  pgrep -f "tailscaled --tun" >/dev/null 2>&1 && return 0
  local p=""
  [ -s "$STATE_DIR/tailscaled.pid" ] && p=$(cat "$STATE_DIR/tailscaled.pid" 2>/dev/null)
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}
ts_ready()   { ts_running && ts status >/dev/null 2>&1; }

ts_host() {
  ts status --json 2>/dev/null | tr ',' '\n' \
    | grep -o '"DNSName": *"[^"]*"' | head -1 \
    | sed 's/.*"\([^"]*\)"$/\1/' | sed 's/\.$//'
}

ts_ensure() {
  mkdir -p "$TS_DIR" 2>/dev/null || true
  chmod 700 "$TS_DIR" 2>/dev/null || true
  ts_ok || { warn "tailscale não instalado — rode: bash install.sh"; return 1; }
  ts_running && return 0
  info "subindo tailscaled (modo userspace, sem root)"
  mkdir -p "$TS_DIR" "$LOG_DIR"
  SSL_CERT_FILE="${PREFIX:-/data/data/com.termux/files/usr}/etc/tls/cert.pem" \
  nohup proot -b "${PREFIX:-/data/data/com.termux/files/usr}/etc/resolv.conf:/etc/resolv.conf" \
    "$TSD_BIN" \
      --tun=userspace-networking \
      --state="$TS_DIR/tailscaled.state" \
      --statedir="$TS_DIR" \
      --socket="$TS_SOCK" \
      --socks5-server=127.0.0.1:1055 \
      --outbound-http-proxy-listen=127.0.0.1:1056 \
      --port=41641 >> "$LOG_DIR/tailscaled.log" 2>&1 &
  echo $! > "$STATE_DIR/tailscaled.pid"
  sleep 3
  ts_running
}

# Reaplica TODAS as rotas de Funnel a partir do meta.env (campo PATH).
# Cada rota vai direto para a porta do projeto, porque o Funnel REMOVE o prefixo
# antes de encaminhar (/teste/x chega como /x). Mandar para o Caddy não
# funcionaria: ele receberia "/x" sem saber de qual projeto se trata.
funnel_sync() {
  ts_ready || { warn "tailscale não está logado — rode: vpsctl edge tailscale"; return 1; }
  local name path port alvo out rc link="" falta=0
  # limpa rotas antigas (o formato antigo de "off" pode não existir; ignora)
  timeout 20 "$TS_BIN" --socket="$TS_SOCK" funnel --bg 443 off >/dev/null 2>&1 || true

  for name in $(list_apps); do
    path=$(get_meta "$name" PATH 2>/dev/null || true)
    [ -n "$path" ] || continue
    [ "$(get_meta "$name" ENABLED 2>/dev/null)" = "1" ] || continue

    port=$(get_meta "$name" PORT 2>/dev/null || true)
    if [ -z "$port" ]; then
      warn "$name sem porta definida — não dá para publicar por caminho"
      continue
    fi
    # estático é servido por um caddy próprio na mesma porta (ver start_static)
    alvo="http://127.0.0.1:$port"

    # `timeout` porque o CLI entra em espera quando o Funnel não está habilitado
    # na tailnet — sem isso, o comando fica pendurado para sempre.
    out=$(timeout 30 "$TS_BIN" --socket="$TS_SOCK" funnel --bg --set-path "$path" "$alvo" 2>&1)
    rc=$?
    case "$out" in
      *"not enabled"*|*"not available"*)
        falta=1
        link=$(printf '%s' "$out" | grep -oE 'https://login\.tailscale\.com/[^ ]+' | head -1)
        break ;;
    esac
    [ "$rc" = 0 ] || warn "falha ao publicar $name em $path: $(printf '%s' "$out" | head -1)"
  done

  if [ "$falta" = 1 ]; then
    warn "o Funnel não está habilitado nesta tailnet"
    echo
    if [ -n "$link" ]; then
      echo "  habilite (uma vez, no navegador):"
      echo "    $link"
    else
      echo "  habilite em: https://login.tailscale.com/admin/acls (atributo \"funnel\")"
    fi
    echo
    note "as rotas já estão salvas: quando habilitar, 'vpsctl publico' aplica tudo"
    return 1
  fi
}

funnel_urls() {
  local name path host
  host=$(ts_host)
  [ -n "$host" ] || return 1
  for name in $(list_apps); do
    path=$(get_meta "$name" PATH 2>/dev/null || true)
    [ -n "$path" ] || continue
    printf '%s\thttps://%s%s\n' "$name" "$host" "$path"
  done
}

# ---------------------------------------------------------------- cloudflared
# Todo uso do cloudflared passa por aqui. No Android ele NÃO funciona direto:
#  1. sendo binário Go, lê /etc/resolv.conf — que não existe (o Termux usa
#     $PREFIX/etc/resolv.conf) → proot -b resolve;
#  2. sem a CA no caminho que o Go espera → SSL_CERT_FILE;
#  3. ele lê TUNNEL_NAME/TUNNEL_TOKEN do ambiente e, achando que é um túnel
#     NOMEADO, falha com "Error locating origin cert" → env -u.
CF_BIN="$EDGE_DIR/bin/cloudflared"

cf() {
  SSL_CERT_FILE="${PREFIX:-/data/data/com.termux/files/usr}/etc/tls/cert.pem" \
  env -u TUNNEL_NAME -u TUNNEL_TOKEN \
    proot -b "${PREFIX:-/data/data/com.termux/files/usr}/etc/resolv.conf:/etc/resolv.conf" \
    "$CF_BIN" "$@"
}

# idem, para rodar em background com log
cf_bg() {
  local log=$1; shift
  SSL_CERT_FILE="${PREFIX:-/data/data/com.termux/files/usr}/etc/tls/cert.pem" \
  nohup env -u TUNNEL_NAME -u TUNNEL_TOKEN \
    proot -b "${PREFIX:-/data/data/com.termux/files/usr}/etc/resolv.conf:/etc/resolv.conf" \
    "$CF_BIN" "$@" >> "$log" 2>&1 < /dev/null &
  echo $!
}

# Cloudflare Tunnel sem conta e sem domínio. Serve para webhook/demo: a URL é
# aleatória e MUDA a cada restart (não é endereço fixo de VPS).
#
# Dois ajustes obrigatórios no Android, iguais aos do tailscaled:
#  - proot -b para o resolv.conf (o binário Go não acha /etc/resolv.conf);
#  - SSL_CERT_FILE, senão dá "x509: certificate signed by unknown authority".
QUICK_PID="$STATE_DIR/quicktunnel.pid"
QUICK_LOG="$LOG_DIR/quicktunnel.log"

quick_url() {
  grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$QUICK_LOG" 2>/dev/null \
    | grep -v api | tail -1
}

quick_running() { pid_alive "$QUICK_PID"; }

quick_start() {
  local porta=$1 url="" i
  [ -x "$EDGE_DIR/bin/cloudflared" ] || { warn "cloudflared não instalado (bash install.sh)"; return 1; }
  quick_running && { quick_url; return 0; }
  : > "$QUICK_LOG"
  cf_bg "$QUICK_LOG" tunnel --url "http://127.0.0.1:$porta" --no-autoupdate > "$QUICK_PID"
  for i in $(seq 1 45); do
    sleep 1
    url=$(quick_url)
    [ -n "$url" ] && break
    pid_alive "$QUICK_PID" || break
  done
  [ -n "$url" ] || { warn "o túnel não subiu — veja $QUICK_LOG"; return 1; }
  echo "$url"
}

quick_stop() { stop_pidfile "$QUICK_PID"; rm -f "$QUICK_PID"; }

# ------------------------------------------------------------------ portas
alloc_port() {
  local p="${1:-$APP_PORT_BASE}" used
  used=$(grep -hE '^(PORT|PG_PORT|REDIS_PORT)=' "$APPS_DIR"/*/meta.env 2>/dev/null | cut -d= -f2 | tr -d '"' || true)
  while printf '%s\n' "$used" | grep -qx "$p"; do p=$((p + 1)); done
  [ "$p" = "$EDGE_HTTP_PORT" ] && p=$((p + 1))
  echo "$p"
}

port_open() {
  (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && { exec 3>&-; return 0; }
  return 1
}

# Porta que o proot expõe no host quando a imagem escuta em porta privilegiada
# (proot --redirect-ports: 22→2022, 80→2080, 443→2443).
redirect_port() {
  case "$1" in
    22)  echo 2022 ;;
    80)  echo 2080 ;;
    443) echo 2443 ;;
    *)   echo "$1" ;;
  esac
}

# ------------------------------------------------------------------ processos
pid_alive() {
  local pf="$1" pid
  [ -s "$pf" ] || return 1
  pid=$(cat "$pf" 2>/dev/null) || return 1
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

stop_pidfile() {
  local pf="$1" pid
  [ -s "$pf" ] || return 0
  pid=$(cat "$pf")
  kill "$pid" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
  done
  kill -9 "$pid" 2>/dev/null || true
  rm -f "$pf"
}

# ------------------------------------------------------------------ edge / caddy
# Um único listener (:PORT) roteando por Host. Sem ambiguidade de porta em
# site address, sem depender de header vindo do túnel.
gen_caddyfile() {
  local out="$EDGE_DIR/Caddyfile" name domain port tipo m cpath
  local acme_dir="$ETC_DIR/acme" tls_host tls_cert tls_key tls_line
  mkdir -p "$acme_dir"

  tls_host=$(load_global >/dev/null 2>&1; echo "${EDGE_TLS_HOST:-}")
  tls_cert="${EDGE_TLS_CERT:-$HOME/.acme.sh/${tls_host}_ecc/fullchain.cer}"
  tls_key="${EDGE_TLS_KEY:-$HOME/.acme.sh/${tls_host}_ecc/${tls_host}.key}"
  if [ -n "$tls_host" ] && [ -f "$tls_cert" ] && [ -f "$tls_key" ]; then
    tls_line="tls $tls_cert $tls_key"
  else
    # sem certificado ainda: usa o CA interno do Caddy (browser avisa, mas
    # serve para provar o encaminhamento de porta antes do domínio existir)
    tls_line="tls internal"
  fi

  {
    cat <<EOF
{
	admin 127.0.0.1:2019
	auto_https off
	log {
		output file $LOG_DIR/caddy-access.log {
			roll_size 10mb
			roll_keep 3
		}
		# json: o painel (vpsctl tela) lê o log de acesso para contar uso por projeto
		format json
	}
}

# Rotas comuns ao HTTP interno (:8080) e ao HTTPS direto (:8443).
# O mesmo conjunto é usado nos dois porque o modo sem domínio (Funnel) aponta
# direto para a porta do projeto, e o modo direto/LAN usa estes caminhos.
(rotas) {
	encode zstd gzip

	# health check local (usado por: vpsctl doctor)
	@health path /__vps/health
	handle @health {
		respond "ok" 200
	}

	# painel OLED local (vpsctl tela): página e stats.json gerados pelo coletor.
	# Só existe no :8080/:8443 de localhost e da tailnet (o guard bloqueia a LAN)
	# — não é rota de domínio.
	@tela_redir path /__vps/tela
	handle @tela_redir {
		redir * /__vps/tela/ 308
	}
	@tela_manifest path /__vps/tela/manifest.webmanifest
	handle @tela_manifest {
		root * $TELA_DIR
		rewrite * /manifest.webmanifest
		header Content-Type "application/manifest+json; charset=utf-8"
		header Cache-Control "no-store"
		file_server
	}
	handle_path /__vps/tela/* {
		root * $TELA_DIR
		header Cache-Control "no-store"
		file_server
	}
	@tela_stats path /__vps/stats.json
	handle @tela_stats {
		root * $TELA_DIR
		rewrite * /stats.json
		header Cache-Control "no-store"
		file_server
	}

	# desafio do Let's Encrypt (acme.sh --webroot)
	handle /.well-known/acme-challenge/* {
		root * $acme_dir
		file_server
	}
EOF
    for name in $(list_apps); do
      [ "$(get_meta "$name" ENABLED)" = "1" ] || continue
      domain=$(get_meta "$name" DOMAIN || true)
      port=$(get_meta "$name" PORT || true)
      tipo=$(get_meta "$name" TIPO || true)
      cpath=$(get_meta "$name" PATH 2>/dev/null || true)

      if [ -n "$domain" ]; then
        # nomes de matcher do Caddy permitem só [A-Za-z0-9_]
        m="@$(printf '%s' "$name" | tr '-' '_')"
        cat <<EOF

	# ---- $name ($tipo) por domínio: $domain ------------------------------
	$m host $domain
	handle $m {
EOF
        if [ "$tipo" = "static" ]; then
          cat <<EOF
		root * $APPS_DIR/$name/site
		try_files {path} /index.html
		file_server
EOF
        else
          cat <<EOF
		reverse_proxy 127.0.0.1:$port {
			flush_interval -1
			transport http {
				read_timeout 20m
				write_timeout 20m
			}
		}
EOF
        fi
        echo "	}"
      fi

      # rota por caminho: tailnet (http://<host-tailnet>:8080/app) e acesso
      # direto (https://dominio:8443/app). Aqui o prefixo É removido pelo Caddy.
      if [ -n "$cpath" ]; then
        cat <<EOF

	# ---- $name ($tipo) por caminho: $cpath -------------------------------
	handle $cpath {
		redir * $cpath/ 308
	}
	handle_path $cpath/* {
EOF
        if [ "$tipo" = "static" ]; then
          cat <<EOF
		root * $APPS_DIR/$name/site
		try_files {path} /index.html
		file_server
EOF
        else
          cat <<EOF
		reverse_proxy 127.0.0.1:$port {
			flush_interval -1
			transport http {
				read_timeout 20m
				write_timeout 20m
			}
		}
EOF
        fi
        echo "	}"
      fi
    done

    cat <<EOF

	handle {
		respond 404
	}
}

# Interno: túnel Cloudflare e Tailscale (sem TLS, para não expor 443).
# O guard de remote_ip fica dentro de um route para rodar ANTES de qualquer
# handle: só localhost e a tailnet (100.64.0.0/10 + ULA do Tailscale) passam;
# o resto — inclusive quem está na mesma Wi-Fi — recebe 403.
http://:$EDGE_HTTP_PORT {
	log
	route {
		@fora not remote_ip 127.0.0.1/32 ::1/128 100.64.0.0/10 fd7a:115c:a1e0::/48
		respond @fora "acesso restrito: use a tailnet ou o domínio público" 403
		import rotas
	}
}

# Direto pela internet: externo 443 -> 8443 (via port forward/UPnP)
https://:$EDGE_HTTPS_PORT {
	$tls_line
	log
	route {
		@fora not remote_ip 127.0.0.1/32 ::1/128 100.64.0.0/10 fd7a:115c:a1e0::/48
		respond @fora "acesso restrito: use a tailnet ou o domínio público" 403
		import rotas
	}
}
EOF
  } > "$out"
  echo "$out"
}

gen_tunnel_config() {
  [ -f "$EDGE_DIR/credentials.json" ] || return 0
  local out="$EDGE_DIR/cloudflared.yml" name domain uuid
  uuid=$(cat "$EDGE_DIR/tunnel-id" 2>/dev/null || true)
  [ -n "$uuid" ] || return 0
  {
    echo "tunnel: $uuid"
    echo "credentials-file: $EDGE_DIR/credentials.json"
    echo "no-autoupdate: true"
    echo "loglevel: info"
    # sem "metrics": se uma instância antiga ainda estiver viva, o cloudflared
    # novo morre com "bind: address already in use" e o túnel fica 530.
    echo "ingress:"
    for name in $(list_apps); do
      [ "$(get_meta "$name" ENABLED)" = "1" ] || continue
      domain=$(get_meta "$name" DOMAIN || true)
      [ -n "$domain" ] || continue
      echo "  - hostname: $domain"
      echo "    service: http://127.0.0.1:$EDGE_HTTP_PORT"
      echo "    originRequest:"
      echo "      httpHostHeader: $domain"
      echo "      connectTimeout: 30s"
      echo "      disableChunkedEncoding: false"
    done
    # hosts extras: "auth.dominio=9004" -> direto na porta do app
    for par in ${EXTRA_HOSTS:-}; do
      local host=${par%%=*} porta=${par##*=}
      [ -n "$host" ] && [ -n "$porta" ] && [ "$host" != "$porta" ] || continue
      echo "  - hostname: $host"
      echo "    service: http://127.0.0.1:$porta"
      echo "    originRequest:"
      echo "      connectTimeout: 30s"
    done
    echo "  - service: http_status:404"
  } > "$out"
  echo "$out"
}

start_caddy() {
  pid_alive "$STATE_DIR/caddy.pid" && return 0
  [ -x "$EDGE_DIR/bin/caddy" ] || { warn "caddy não instalado (rode: bash install.sh)"; return 1; }
  gen_caddyfile >/dev/null
  info "subindo caddy na :$EDGE_HTTP_PORT"
  nohup "$EDGE_DIR/bin/caddy" run --config "$EDGE_DIR/Caddyfile" --adapter caddyfile \
    >> "$LOG_DIR/caddy.log" 2>&1 &
  echo $! > "$STATE_DIR/caddy.pid"
  sleep 1
  pid_alive "$STATE_DIR/caddy.pid" || { warn "caddy morreu — veja $LOG_DIR/caddy.log"; return 1; }
}

reload_caddy() {
  pid_alive "$STATE_DIR/caddy.pid" || { start_caddy || true; return 0; }
  gen_caddyfile >/dev/null
  if ! "$EDGE_DIR/bin/caddy" reload --config "$EDGE_DIR/Caddyfile" --adapter caddyfile \
      --address 127.0.0.1:2019 >> "$LOG_DIR/caddy.log" 2>&1; then
    warn "reload do caddy falhou — reiniciando"
    stop_pidfile "$STATE_DIR/caddy.pid"
    start_caddy || true
  fi
  return 0
}

# ------------------------------------------------------------------ painel OLED (tela)
# O coletor (vps-tela.py) escreve stats.json a cada 2 s; o Caddy serve a página
# em /__vps/tela/ e o JSON em /__vps/stats.json, só no endereço local da borda.
tela_url() {
  local porta="${EDGE_HTTP_PORT:-8080}"
  printf 'http://127.0.0.1:%s/__vps/tela/' "$porta"
}

tela_start() {
  ensure_dirs
  mkdir -p "$TELA_DIR"
  [ -f "$VPS_HOME/bin/vps-tela.html" ] && cp "$VPS_HOME/bin/vps-tela.html" "$TELA_DIR/index.html"
  pid_alive "$STATE_DIR/tela.pid" && return 0
  command -v python3 >/dev/null 2>&1 || { warn "python3 ausente (pkg install python)"; return 1; }
  setsid nohup python3 "$VPS_HOME/bin/vps-tela.py" >> "$LOG_DIR/tela.log" 2>&1 </dev/null &
  echo $! > "$STATE_DIR/tela.pid"
  sleep 1
  if ! pid_alive "$STATE_DIR/tela.pid"; then
    warn "coletor do painel não subiu — veja $LOG_DIR/tela.log"
    return 1
  fi
}

tela_stop() {
  stop_pidfile "$STATE_DIR/tela.pid"
}

start_tunnel() {
  pid_alive "$STATE_DIR/cloudflared.pid" && return 0
  [ -x "$CF_BIN" ] || { warn "cloudflared não instalado"; return 1; }
  local pid
  if [ -n "$TUNNEL_TOKEN" ]; then
    # token: o próprio cloudflared lê TUNNEL_TOKEN, então aqui não usamos env -u
    pid=$(cf_bg "$LOG_DIR/cloudflared.log" tunnel --no-autoupdate run --token "$TUNNEL_TOKEN")
  elif [ -f "$EDGE_DIR/credentials.json" ]; then
    gen_tunnel_config >/dev/null
    pid=$(cf_bg "$LOG_DIR/cloudflared.log" tunnel --no-autoupdate \
            --config "$EDGE_DIR/cloudflared.yml" run)
  else
    warn "nenhum túnel configurado (rode: vpsctl edge setup)"
    return 1
  fi
  echo "$pid" > "$STATE_DIR/cloudflared.pid"
  sleep 2
  pid_alive "$STATE_DIR/cloudflared.pid"
}

# ------------------------------------------------------------------ projetos
start_project() {
  local name=$1 alias tipo
  alias=$(container_of "$name")
  pid_alive "$STATE_DIR/$name.pid" && return 0
  tipo=$(get_meta "$name" TIPO)

  # Estático não tem container: é servido pelo próprio caddy, numa porta só
  # dele. Assim o Funnel (que remove o prefixo do caminho) pode apontar direto
  # para essa porta, e o projeto mantém o fallback de SPA (try_files).
  if [ "$tipo" = "static" ]; then
    start_static "$name"
    return $?
  fi

  rootfs_ok "$name" || { warn "$name: container ausente"; return 1; }

  info "subindo $name"

  if [ "$tipo" = "imagem" ]; then
    # Imagem Docker/OCI: roda o entrypoint definido pela própria imagem.
    local args envs binds b e opts=()
    args=$(get_app_env "$name" IMAGE_ARGS  || true)
    envs=$(get_app_env "$name" IMAGE_ENV   || true)
    binds=$(get_app_env "$name" IMAGE_BINDS || true)
    opts+=(--redirect-ports)
    for b in $binds; do opts+=(-b "$b"); done
    for e in $envs;  do opts+=(-e "$e"); done
    # shellcheck disable=SC2086
    nohup proot-distro run "$alias" "${opts[@]}" ${args:+-- $args} \
      >> "$LOG_DIR/$name.log" 2>&1 < /dev/null &
  else
    nohup proot-distro login "$alias" -- /usr/bin/supervisord -n \
      -c /etc/supervisor/supervisord.conf >> "$LOG_DIR/$name.log" 2>&1 < /dev/null &
  fi

  echo $! > "$STATE_DIR/$name.pid"
  sleep 2
  pid_alive "$STATE_DIR/$name.pid" || { warn "$name morreu na subida — veja $LOG_DIR/$name.log"; return 1; }
}

stop_project() {
  local name=$1 alias
  alias=$(container_of "$name")
  info "parando $name"
  # derruba a árvore inteira do container (proot-distro 5)
  [ "$(get_meta "$name" TIPO 2>/dev/null)" = "static" ] || proot-distro kill "$alias" >/dev/null 2>&1 || true
  stop_pidfile "$STATE_DIR/$name.pid"
  return 0
}

# Caddy dedicado a um site estático (porta própria, com fallback de SPA).
start_static() {
  local name=$1 port cfg
  port=$(get_meta "$name" PORT 2>/dev/null || true)
  if [ -z "$port" ]; then
    warn "$name (estático) sem porta — recrie com: vpsctl new $name --tipo static"
    return 1
  fi
  pid_alive "$STATE_DIR/$name.pid" && return 0
  [ -x "$EDGE_DIR/bin/caddy" ] || { warn "caddy não instalado (rode: bash install.sh)"; return 1; }
  mkdir -p "$APPS_DIR/$name/site"
  cfg="$APPS_DIR/$name/Caddyfile"
  cat > "$cfg" <<EOF
{
	admin off
	auto_https off
}
http://:$port {
	encode zstd gzip
	root * $APPS_DIR/$name/site
	try_files {path} /index.html
	file_server
}
EOF
  info "subindo $name (estático na :$port)"
  nohup "$EDGE_DIR/bin/caddy" run --config "$cfg" --adapter caddyfile \
    >> "$LOG_DIR/$name.log" 2>&1 < /dev/null &
  echo $! > "$STATE_DIR/$name.pid"
  sleep 1
  pid_alive "$STATE_DIR/$name.pid" || { warn "$name não subiu — veja $LOG_DIR/$name.log"; return 1; }
  return 0
}

restart_project() {
  local name=$1 tipo
  tipo=$(get_meta "$name" TIPO)
  if [ "$tipo" = "imagem" ]; then
    stop_project "$name"
    start_project "$name"
    return $?
  fi
  if rootfs_ok "$name"; then
    proot-distro login "$(container_of "$name")" -- supervisorctl restart app \
      >/dev/null 2>&1 || true
  fi
}

# ------------------------------------------------------------------ utilidades
mem_total_mb()     { awk '/MemTotal/     {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0; }
mem_available_mb() { awk '/MemAvailable/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0; }

rotate_log() {
  local f=$1 max=$2 sz
  [ -f "$f" ] || return 0
  sz=$(wc -c < "$f" 2>/dev/null || echo 0)
  [ "$sz" -gt "$max" ] && mv -f "$f" "$f.1"
}

disk_free_gb() {
  df -k "$HOME" 2>/dev/null | awk 'NR==2 {printf "%d", $4/1024/1024}'
}

# defaults seguros mesmo se quem carregou a lib não chamar load_global()
load_global


# ------------------------------------------------------------------ backup
# Um backup por dia, disparado pelo watchdog (não depende de cron, que no
# Android morre junto com o app se não houver wake-lock).
BACKUP_MARCA="$STATE_DIR/backup.ultimo"
BACKUP_OK_LOCAL="$STATE_DIR/backup.ok.local"
BACKUP_OK_REMOTO="$STATE_DIR/backup.ok.remoto"
BACKUP_FALHA="$STATE_DIR/backup.falha"

backup_ultimo_dia() { cat "$BACKUP_MARCA" 2>/dev/null || echo ""; }

backup_devido() {
  local hoje; hoje=$(date +%Y-%m-%d)
  local hora; hora=$(date +%H)
  [ "$(backup_ultimo_dia)" = "$hoje" ] && return 1
  # 10# evita "08" ser lido como octal
  [ $((10#$hora)) -ge $((10#$BACKUP_HORA)) ]
}

RESTIC_PASS="$ETC_DIR/restic.pass"

restic_ok() { command -v restic >/dev/null 2>&1 && [ -n "${RESTIC_REPOSITORY:-}" ] && [ -s "$RESTIC_PASS" ]; }

restic_env() {
  export RESTIC_REPOSITORY="$RESTIC_REPOSITORY"
  export RESTIC_PASSWORD_FILE="$RESTIC_PASS"
}

# Um snapshot deduplicado. Monta um diretório efêmero com dumps e segredos e
# manda junto com /srv de cada projeto; o restic guarda só o que mudou.
backup_restic() {
  restic_env
  local stage="$STATE_DIR/backup-stage" app
  rm -rf "$stage"; mkdir -p "$stage"

  cp "$ETC_DIR/global.env" "$stage/global.env" 2>/dev/null || true
  cp "$EDGE_DIR/Caddyfile" "$stage/Caddyfile" 2>/dev/null || true
  cp "$EDGE_DIR/cloudflared.yml" "$stage/cloudflared.yml" 2>/dev/null || true
  cp "$EDGE_DIR/tunnel-id" "$stage/tunnel-id" 2>/dev/null || true
  mkdir -p "$stage/segredos"
  cp "$HOME/.cloudflared/cert.pem" "$stage/segredos/" 2>/dev/null || true
  cp "$HOME/.ts/tailscaled.state" "$stage/segredos/tailscaled.state" 2>/dev/null || true
  cp "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/authorized_keys" "$stage/segredos/" 2>/dev/null || true
  cp "$EDGE_DIR/credentials.json" "$stage/segredos/" 2>/dev/null || true
  chmod -R go-rwx "$stage" 2>/dev/null || true

  for app in $(list_apps); do
    cp "$APPS_DIR/$app/meta.env" "$stage/$app.meta.env" 2>/dev/null || true
    [ "$(get_meta "$app" TIPO)" = "static" ] && continue
    rootfs_ok "$app" || continue
    local pg pgdb pguser pgpass
    pg=$(get_meta "$app" PG_PORT 2>/dev/null || true)
    if [ -n "$pg" ] && pg_running; then
      pgdb=$(get_meta "$app" PG_DB || true); pguser=$(get_meta "$app" PG_USER || true)
      pgpass=$(get_meta "$app" PG_PASS || true)
      [ -n "$pgdb" ] && PGPASSWORD="$pgpass" pg_dump -h 127.0.0.1 -p "$pg" -U "$pguser" "$pgdb" \
        2>/dev/null | gzip > "$stage/$app.sql.gz" || rm -f "$stage/$app.sql.gz"
    fi
  done

  local alvos=("$stage" "$APPS_DIR")
  for app in $(list_apps); do
    [ "$(get_meta "$app" TIPO)" = "static" ] && continue
    [ -d "$(rootfs_of "$app")/srv" ] && alvos+=("$(rootfs_of "$app")/srv")
  done

  # O Android nega xattr em /data (user.serial): o restic avisa e sai com
  # código 3 mesmo tendo salvo o snapshot. Por isso 0 e 3 são sucesso.
  local rc=0
  restic backup --tag vps-fold6 --host fold6 \
    --exclude node_modules --exclude .venv --exclude .git --exclude '*.log' \
    "${alvos[@]}" >> "$LOG_DIR/backup.log" 2>&1 || rc=$?
  # 0 = ok; 3 = salvou, mas algo não pôde ser lido (aviso). Outros = falha real.
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
    printf '%s restic backup saiu com %s\n' "$(date '+%Y-%m-%d %H:%M')" "$rc" >> "$LOG_DIR/backup.log"
    return 1
  fi

  # forget é barato; prune (que reescreve pacotes) custa ~1 min. Roda aos
  # domingos, quando o custo não incomoda.
  if [ "$(date +%u)" = "7" ]; then
    restic forget --prune \
      --keep-daily "$RESTIC_KEEP_DAILY" --keep-weekly "$RESTIC_KEEP_WEEKLY" \
      --keep-monthly "$RESTIC_KEEP_MONTHLY" >> "$LOG_DIR/backup.log" 2>&1 || true
  else
    restic forget \
      --keep-daily "$RESTIC_KEEP_DAILY" --keep-weekly "$RESTIC_KEEP_WEEKLY" \
      --keep-monthly "$RESTIC_KEEP_MONTHLY" >> "$LOG_DIR/backup.log" 2>&1 || true
  fi

  rm -rf "$stage"
  date +%s > "$BACKUP_OK_LOCAL"
  printf '%s snapshot restic ok\n' "$(date '+%Y-%m-%d %H:%M')" >> "$LOG_DIR/backup.log"
}

backup_rodar() {
  if restic_ok; then
    if backup_restic; then
      echo "$(date +%Y-%m-%d)" > "$BACKUP_MARCA"
      return 0
    fi
    printf '%s restic FALHOU, caindo para .tgz\n' "$(date '+%Y-%m-%d %H:%M')" >> "$LOG_DIR/backup.log"
  fi
  backup_tgz
}

backup_tgz() {
  local stamp dir app pg size
  stamp=$(date +%Y%m%d-%H%M%S)
  dir="$BACKUP_DIR/$stamp"
  mkdir -p "$dir" || return 1

  # configuração e borda (sem os binários, que são grandes e baixáveis)
  cp "$ETC_DIR/global.env" "$dir/global.env" 2>/dev/null || true
  cp "$EDGE_DIR/Caddyfile" "$dir/Caddyfile" 2>/dev/null || true
  cp "$EDGE_DIR/cloudflared.yml" "$dir/cloudflared.yml" 2>/dev/null || true
  cp "$EDGE_DIR/tunnel-id" "$dir/tunnel-id" 2>/dev/null || true

  # credenciais: sem elas o restore não reconecta túnel, tailnet nem SSH
  tar -czf "$dir/segredos.tgz" -C "$HOME" \
    .cloudflared/cert.pem \
    .ts/tailscaled.state \
    .ssh/id_ed25519 .ssh/id_ed25519.pub .ssh/authorized_keys \
    vps/edge/credentials.json 2>/dev/null || true
  chmod 600 "$dir/segredos.tgz" 2>/dev/null || true

  for app in $(list_apps); do
    cp "$APPS_DIR/$app/meta.env" "$dir/$app.meta.env" 2>/dev/null || true
    tar -czf "$dir/$app-apps.tgz" -C "$APPS_DIR/$app" . 2>/dev/null || true

    [ "$(get_meta "$app" TIPO)" = "static" ] && continue
    rootfs_ok "$app" || continue

    pg=$(get_meta "$app" PG_PORT 2>/dev/null || true)
    if [ -n "$pg" ] && pg_running; then
      local pgdb pguser pgpass
      pgdb=$(get_meta "$app" PG_DB || true)
      pguser=$(get_meta "$app" PG_USER || true)
      pgpass=$(get_meta "$app" PG_PASS || true)
      if [ -n "$pgdb" ]; then
        PGPASSWORD="$pgpass" pg_dump -h 127.0.0.1 -p "$pg" -U "$pguser" "$pgdb" 2>/dev/null \
          | gzip > "$dir/$app.sql.gz" || rm -f "$dir/$app.sql.gz"
      fi
    fi

    if [ -d "$(rootfs_of "$app")/srv" ]; then
      tar -czf "$dir/$app-srv.tgz" \
        --exclude='./app/node_modules' --exclude='./app/.venv' --exclude='./app/.git' \
        -C "$(rootfs_of "$app")/srv" . 2>/dev/null || true
    fi
  done

  # tudo num arquivo só: mais fácil de copiar e de enviar
  tar -czf "$BACKUP_DIR/$stamp.tgz" -C "$BACKUP_DIR" "$stamp" 2>/dev/null && rm -rf "$dir"

  size=$(du -sh "$BACKUP_DIR/$stamp.tgz" 2>/dev/null | cut -f1)
  echo "$(date +%Y-%m-%d)" > "$BACKUP_MARCA"
  date +%s > "$BACKUP_OK_LOCAL"
  printf '%s backup %s (%s)\n' "$(date '+%Y-%m-%d %H:%M')" "$stamp.tgz" "${size:-?}" >> "$LOG_DIR/backup.log"

  backup_enviar "$stamp.tgz"
  backup_limpar
}

backup_enviar() {
  local arq=$1
  [ -n "${RCLONE_REMOTE:-}" ] || return 0
  command -v rclone >/dev/null 2>&1 || {
    printf '%s rclone ausente: backup só local\n' "$(date '+%Y-%m-%d %H:%M')" >> "$LOG_DIR/backup.log"
    return 0
  }
  if rclone copy "$BACKUP_DIR/$arq" "$RCLONE_REMOTE" --no-traverse >> "$LOG_DIR/backup.log" 2>&1; then
    date +%s > "$BACKUP_OK_REMOTO"
    printf '%s enviado para %s\n' "$(date '+%Y-%m-%d %H:%M')" "$RCLONE_REMOTE" >> "$LOG_DIR/backup.log"
  else
    date +%s > "$BACKUP_FALHA"
    printf '%s FALHOU o envio para %s\n' "$(date '+%Y-%m-%d %H:%M')" "$RCLONE_REMOTE" >> "$LOG_DIR/backup.log"
  fi
}

backup_limpar() {
  local dias="${BACKUP_DIAS:-14}"
  # Em modo restic, o repositório NUNCA pode ser tocado por retenção baseada em
  # idade: o restic já poda por política (forget --prune). Um delete por idade
  # aqui destruiria o repositório.
  if restic_ok; then
    find "$BACKUP_DIR" -maxdepth 1 -name '*.tgz' -mtime "+$dias" -delete 2>/dev/null || true
    return 0
  fi
  # local: apaga .tgz mais velhos que N dias
  find "$BACKUP_DIR" -maxdepth 1 -name '*.tgz' -mtime "+$dias" -delete 2>/dev/null || true
  # pastas do formato antigo (AAAAmmdd-HHMMSS), nunca um repositório restic
  find "$BACKUP_DIR" -maxdepth 1 -type d -mtime "+$dias" -name '[0-9]*-[0-9]*' \
    -exec rm -rf {} + 2>/dev/null || true
  # remoto: mesma janela
  if [ -n "${RCLONE_REMOTE:-}" ] && command -v rclone >/dev/null 2>&1; then
    rclone delete "$RCLONE_REMOTE" --min-age "${dias}d" >> "$LOG_DIR/backup.log" 2>&1 || true
  fi
}

# Horas desde o carimbo (epoch) de um arquivo. Falha se não existir.
backup_idade_horas() {
  local f=$1 ts
  [ -s "$f" ] || return 1
  ts=$(cat "$f" 2>/dev/null) || return 1
  case "$ts" in *[!0-9]*) return 1 ;; esac
  echo $(( ( $(date +%s) - ts ) / 3600 ))
}

backup_status() {
  local ultimo; ultimo=$(backup_ultimo_dia)
  printf '%-14s %s\n' "último" "${ultimo:-nunca}"
  printf '%-14s %s\n' "agendado" "todo dia às ${BACKUP_HORA}h (pelo watchdog)"
  if restic_ok; then
    restic_env
    local n; n=$(restic snapshots --json 2>/dev/null | grep -o '"short_id"' | wc -l | tr -d ' ')
    printf '%-14s %s\n' "modo" "restic (deduplicado, incremental)"
    printf '%-14s %s\n' "repositório" "$RESTIC_REPOSITORY"
    printf '%-14s %s\n' "snapshots" "${n:-?}"
    printf '%-14s %s\n' "retenção" "${RESTIC_KEEP_DAILY} diários · ${RESTIC_KEEP_WEEKLY} semanais · ${RESTIC_KEEP_MONTHLY} mensais"
  else
    printf '%-14s %s\n' "modo" "tgz (completo por dia)"
    printf '%-14s %s\n' "retenção" "${BACKUP_DIAS} dias"
  fi
  if restic_ok; then
    :
  else
    printf '%-14s %s\n' "destino" "${RCLONE_REMOTE:-só local ($BACKUP_DIR)}"
  fi
  printf '%-14s %s\n' "tamanho" "$(du -sh "$BACKUP_DIR" 2>/dev/null | cut -f1 || echo -)"
  local h
  local rotulo="local ok"
  restic_ok && rotulo="último snap"
  if h=$(backup_idade_horas "$BACKUP_OK_LOCAL"); then
    printf '%-14s %s\n' "$rotulo" "há ${h}h"
  else
    printf '%-14s %s\n' "$rotulo" "nunca"
  fi
  if [ -n "${RCLONE_REMOTE:-}" ] && ! restic_ok; then
    if h=$(backup_idade_horas "$BACKUP_OK_REMOTO"); then
      printf '%-14s %s\n' "drive ok" "há ${h}h"
    else
      printf '%-14s %s\n' "drive ok" "nunca"
    fi
    if h=$(backup_idade_horas "$BACKUP_FALHA"); then
      # falha só importa se for mais recente que o último sucesso
      local ok_h; ok_h=$(backup_idade_horas "$BACKUP_OK_REMOTO" || echo 999999)
      [ "$h" -lt "${ok_h:-999999}" ] && printf '%-14s %s\n' "última falha" "há ${h}h (veja logs/backup.log)"
    fi
  fi
}


# ------------------------------------------------------- recuperação do backup
# A senha do repositório restic só existe no aparelho. Se ele morrer, os
# snapshots no Drive ficam ilegíveis. Esta rotina publica uma cópia para
# recuperação num diretório separado do repositório.
#
# Trade-off explícito: com a senha ao lado do backup, quem obtiver acesso ao
# Drive consegue ler tudo. Ela protege contra Google, contra arquivo vazado
# isoladamente e contra aparelho roubado — não contra conta do Drive
# comprometida. Por isso o diretório de recuperação é separado e pode ser
# movido para outro provedor depois.
backup_recovery_publicar() {
  local destino="${BACKUP_RECOVERY_REMOTE:-}" senha
  [ -s "$RESTIC_PASS" ] || { warn "senha do repositório não existe (rode: vpsctl backup init)"; return 1; }
  senha=$(cat "$RESTIC_PASS")

  echo "${C_BLD}SENHA DO REPOSITÓRIO (guarde também no gerenciador de senhas):${C_RESET}"
  echo
  echo "    $senha"
  echo

  if [ -z "$destino" ]; then
    note "BACKUP_RECOVERY_REMOTE não configurado — só mostrei a senha."
    note "para publicar: echo 'BACKUP_RECOVERY_REMOTE=gdrive:backups/fold6-recuperacao' >> $ETC_DIR/global.env"
    return 0
  fi
  command -v rclone >/dev/null 2>&1 || { warn "rclone não instalado"; return 1; }

  local tmp; tmp=$(mktemp -d)
  printf '%s\n' "$senha" > "$tmp/restic.pass"
  cat > "$tmp/COMO-RESTAURAR.txt" <<EOF
RECUPERAÇÃO DO BACKUP DO FOLD
=============================

Este diretório contém a senha do repositório restic dos backups do celular.

REPOSITÓRIO: ${RESTIC_REPOSITORY}
SENHA:       ver restic.pass (ao lado)

RESTAURAR (em qualquer computador com restic e rclone):

  # 1. configure o rclone com a MESMA conta Google
  rclone config

  # 2. aponte para o repositório e informe a senha
  export RESTIC_REPOSITORY="${RESTIC_REPOSITORY}"
  export RESTIC_PASSWORD_FILE=./restic.pass

  # 3. veja o que existe
  restic snapshots

  # 4. restaure tudo para uma pasta
  restic restore latest --target ./restaurado

  # 5. banco de um projeto (o dump está dentro do snapshot)
  restic dump latest "/data/data/com.termux/files/home/vps/state/backup-stage/meuapp.sql.gz" | gunzip | psql ...

 Observação: os caminhos dentro do snapshot são do celular
 (/data/data/com.termux/files/home/...). Use --target e navegue.

Publicado em: $(date '+%Y-%m-%d %H:%M')
EOF
  if rclone copy "$tmp" "$destino" --no-traverse >/dev/null 2>&1; then
    ok "cópia de recuperação publicada em $destino"
    printf '%s recuperação publicada em %s\n' "$(date '+%Y-%m-%d %H:%M')" "$destino" >> "$LOG_DIR/backup.log"
  else
    warn "falhou publicar a recuperação em $destino"
    rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
}
