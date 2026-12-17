#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# vps-lib.sh — common functions for the VPS on the Galaxy Z Fold 6
# Loaded by: vpsctl, vps-runner.sh
# Do not run directly.
#
# Target: Termux + proot-distro >= 5 (OCI/Docker containers, layout
#       $PREFIX/var/lib/proot-distro/containers/<name>/rootfs).
# ============================================================================

VPS_HOME="${VPS_HOME:-$HOME/vps}"
APPS_DIR="$VPS_HOME/apps"
LOG_DIR="$VPS_HOME/logs"
STATE_DIR="$VPS_HOME/state"
EDGE_DIR="$VPS_HOME/edge"
ETC_DIR="$VPS_HOME/etc"
BACKUP_DIR="$VPS_HOME/backups"
PANEL_DIR="$VPS_HOME/panel"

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

# ---------------------------------------------------------------- configuration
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
  # direct access (port forward): HTTPS on 8443, because Android does not open <1024
  : "${EDGE_HTTPS_PORT:=8443}"
  # daily backup
  # English names are canonical; the legacy Portuguese names are still read
  # from older global.env files / restored backups.
  : "${BACKUP_HOUR:=${BACKUP_HORA:-3}}"    # local hour (0-23) when the backup should run
  : "${BACKUP_DAYS:=${BACKUP_DIAS:-14}}"   # .tgz mode retention (without restic)
  # restic: deduplicated snapshots. E.g.: rclone:gdrive:backups/fold6
  : "${RESTIC_REPOSITORY:=}"
  : "${RESTIC_KEEP_DAILY:=7}"
  : "${RESTIC_KEEP_WEEKLY:=4}"
  : "${RESTIC_KEEP_MONTHLY:=6}"
  # Extra tunnel hosts, in the "host=port host2=port2" format. Used to
  # expose the same app under a second name (e.g.: auth.domain -> app port)
  # without going through Caddy by path.
  : "${EXTRA_HOSTS:=}"
  # Public status dashboard: hostname exposed by the tunnel and the loopback
  # port where vps-panel.py serves the code-protected page + stats.json.
  : "${PANEL_DOMAIN:=${TELA_DOMAIN:-}}"
  : "${PANEL_PORT:=${TELA_PORT:-8081}}"
  # Where to store the recovery copy (repository password + instructions).
  # Stays OUTSIDE the restic repository, in its own directory.
  : "${BACKUP_RECOVERY_REMOTE:=}"
  # Extra absolute paths included in every snapshot (space-separated, no
  # spaces inside a path). Use it for project data that lives outside
  # ~/vps/apps and the containers' /srv, e.g. local voice models or deploy
  # staging directories.
  : "${BACKUP_EXTRA_PATHS:=}"
  : "${EDGE_TLS_HOST:=}"
  : "${EDGE_TLS_CERT:=}"
  : "${EDGE_TLS_KEY:=}"
  export DEFAULT_DISTRO EDGE_HTTP_PORT EDGE_HTTPS_PORT TUNNEL_TOKEN TUNNEL_NAME \
         RCLONE_REMOTE EDGE_ENABLED APP_PORT_BASE TZ_APP PG_PORT REDIS_PORT \
         EDGE_TLS_HOST EDGE_TLS_CERT EDGE_TLS_KEY \
         BACKUP_HOUR BACKUP_DAYS RESTIC_REPOSITORY \
         RESTIC_KEEP_DAILY RESTIC_KEEP_WEEKLY RESTIC_KEEP_MONTHLY \
         BACKUP_RECOVERY_REMOTE EXTRA_HOSTS PANEL_DOMAIN PANEL_PORT \
         BACKUP_EXTRA_PATHS
}

# ------------------------------------------------------------------ native databases
# Postgres and Redis run in Termux, OUTSIDE the container. Concrete reason: inside
# proot initdb aborts with "data directory has wrong ownership", because proot
# emulates root (uid 0) while the process runs as postgres (uid 101) —
# the two owner views never match. Native does not have this problem, and also
# saves (~80 MB of RAM per app) on a device where RAM is the scarce resource.
#
# Isolation remains per project: one Postgres database and user per app, and one
# Redis index per app.
PG_DATA="${PG_DATA:-$PD_PREFIX/var/lib/postgresql}"
REDIS_DATA="${REDIS_DATA:-$PD_PREFIX/var/lib/redis}"

pg_running() { pg_isready -h 127.0.0.1 -p "$PG_PORT" -q >/dev/null 2>&1; }

redis_running() {
  command -v redis-cli >/dev/null 2>&1 || return 1
  [ "$(redis-cli -h 127.0.0.1 -p "$REDIS_PORT" ping 2>/dev/null)" = "PONG" ]
}

# a cluster is only valid when it has global/pg_control; PG_VERSION alone may
# be leftover from an interrupted initdb (that is what happened on the device).
pg_cluster_ok() { [ -f "$PG_DATA/PG_VERSION" ] && [ -f "$PG_DATA/global/pg_control" ]; }

pg_configure() {
  local conf="$PG_DATA/postgresql.conf"
  local sock="$PD_PREFIX/tmp"
  [ -f "$conf" ] || return 0
  # On Android there is no writable /tmp: the socket must go to $PREFIX/tmp,
  # otherwise postgres dies with `could not create lock file "/tmp/.s.PGSQL.5432.lock"`.
  mkdir -p "$sock" 2>/dev/null || true
  if grep -qE 'kit vps-fold6|vps-fold6 kit' "$conf"; then
    # already configured before: just ensure the values are right (idempotent,
    # including clusters created by older versions of the kit)
    sed -i "s|^listen_addresses *=.*|listen_addresses = '127.0.0.1'|" "$conf"
    sed -i "s|^port *=.*|port = $PG_PORT|" "$conf"
    sed -i "s|^unix_socket_directories *=.*|unix_socket_directories = '$sock'|" "$conf"
    sed -i "s|^max_connections *=.*|max_connections = 40|" "$conf"
    return 0
  fi
  {
    printf '\n# --- configured by vps-fold6 kit ---\n'
    printf "listen_addresses = '127.0.0.1'\n"
    printf 'port = %s\n' "$PG_PORT"
    printf "unix_socket_directories = '%s'\n" "$sock"
    printf 'max_connections = 40\n'
    printf 'shared_buffers = 24MB\n'
  } >> "$conf"
}

# creates the cluster if (and only if) a valid one does not exist
pg_init_cluster() {
  pg_cluster_ok && { pg_configure; return 0; }
  command -v initdb >/dev/null 2>&1 || { warn "postgres not installed (run: bash install.sh)"; return 1; }
  info "creating postgres cluster (initdb)"
  mkdir -p "$LOG_DIR" "$PG_DATA"
  rm -rf "$PG_DATA"; mkdir -p "$PG_DATA"
  if timeout 900 initdb -D "$PG_DATA" -A trust -U postgres --encoding=UTF8 --locale=C \
       </dev/null >> "$LOG_DIR/initdb.log" 2>&1; then
    ok "postgres cluster created"
  else
    warn "initdb failed/hung — see $LOG_DIR/initdb.log"
    return 1
  fi
  pg_configure
}

pg_ensure() {
  pg_running && return 0
  pg_init_cluster || return 1
  info "starting postgres :$PG_PORT"
  pg_ctl -D "$PG_DATA" -l "$LOG_DIR/postgresql.log" -w -t 60 start >/dev/null 2>&1 || true
  pg_running
}

redis_ensure() {
  redis_running && return 0
  command -v redis-server >/dev/null 2>&1 || { warn "redis not installed (run: bash install.sh)"; return 1; }
  info "starting redis :$REDIS_PORT"
  mkdir -p "$REDIS_DATA"
  redis-server --daemonize yes --port "$REDIS_PORT" --bind 127.0.0.1 \
    --dir "$REDIS_DATA" --save '' --appendonly no >/dev/null 2>&1 || true
  sleep 1
  redis_running
}

# administrative queries ('trust' auth on loopback in the Termux cluster)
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

# creates the project user + database and prints DATABASE_URL
db_create_project() {
  local name=$1 user db pass idx
  user="$name"; db="${name}db"
  pg_ensure || return 1
  pass=$(openssl rand -hex 16 2>/dev/null || od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
  pg_role_exists "$user" || psql_admin "CREATE ROLE \"$user\" LOGIN" >/dev/null
  psql_admin "ALTER ROLE \"$user\" WITH LOGIN PASSWORD '$pass'" >/dev/null
  pg_db_exists "$db" || psql_admin "CREATE DATABASE \"$db\" OWNER \"$user\"" >/dev/null
  idx=$(redis_next_db)
  set_meta "$name" PG_DB "$db"
  set_meta "$name" PG_USER "$user"
  set_meta "$name" PG_PASS "$pass"
  set_meta "$name" REDIS_DB "$idx"
  printf 'postgresql://%s:%s@127.0.0.1:%s/%s' "$user" "$pass" "$PG_PORT" "$db"
}

# writes /etc/vps/db.env inside the project rootfs
write_db_env() {
  local name=$1 rf=$2 db user pass idx
  db=$(get_meta "$name" PG_DB || true)
  [ -n "$db" ] || return 0
  user=$(get_meta "$name" PG_USER || true)
  pass=$(get_meta "$name" PG_PASS || true)
  idx=$(get_meta "$name" REDIS_DB || true)
  mkdir -p "$rf/etc/vps"
  cat > "$rf/etc/vps/db.env" <<EOF
DATABASE_URL=postgresql://$user:$pass@127.0.0.1:$PG_PORT/$db
PGHOST=127.0.0.1
PGPORT=$PG_PORT
PGUSER=$user
PGPASSWORD=$pass
PGDATABASE=$db
REDIS_URL=redis://127.0.0.1:$REDIS_PORT/${idx:-0}
EOF
  chmod 600 "$rf/etc/vps/db.env"
  # backward compatibility: old scaffold/templates source /etc/vps/banco.env
  ln -sf db.env "$rf/etc/vps/banco.env" 2>/dev/null || true
}

db_drop_project() {
  local name=$1 db user
  db=$(get_meta "$name" PG_DB || true)
  user=$(get_meta "$name" PG_USER || true)
  pg_running || return 0
  [ -n "$db" ] && { psql_admin "DROP DATABASE IF EXISTS \"$db\" WITH (FORCE)" >/dev/null 2>&1 \
      || psql_admin "DROP DATABASE IF EXISTS \"$db\"" >/dev/null 2>&1; }
  [ -n "$user" ] && psql_admin "DROP ROLE IF EXISTS \"$user\"" >/dev/null 2>&1 || true
}

ensure_dirs() {
  mkdir -p "$APPS_DIR" "$LOG_DIR" "$STATE_DIR" "$EDGE_DIR/bin" "$ETC_DIR" "$BACKUP_DIR"
}

# proot-distro 5 has "ps" and "copy"; 4.x (bash) does not.
pd_v5() { proot-distro ps -q >/dev/null 2>&1; }

# --------------------------------------------------------------------- metadata
list_apps() { ls -1 "$APPS_DIR" 2>/dev/null | grep -v '^\.' || true; }

# meta.env keys are English now; older installs/backups use these Portuguese
# names (read with fallback).
_meta_legacy_key() {
  case "$1" in
    NAME) echo "NOME" ;;
    TYPE) echo "TIPO" ;;
    CREATED) echo "CRIADO" ;;
    IMAGE) echo "IMAGEM" ;;
    *) echo "" ;;
  esac
}

get_meta() {
  local f="$APPS_DIR/$1/meta.env" key="$2" legacy value
  [ -f "$f" ] || return 1
  value=$(grep -E "^$key=" "$f" 2>/dev/null | head -n1 | cut -d= -f2-)
  if [ -z "$value" ]; then
    legacy=$(_meta_legacy_key "$key")
    if [ -n "$legacy" ]; then
      value=$(grep -E "^$legacy=" "$f" 2>/dev/null | head -n1 | cut -d= -f2-)
    fi
  fi
  # old TYPE value: imagem -> image
  if [ "$key" = "TYPE" ] && [ "$value" = "imagem" ]; then
    value="image"
  fi
  printf '%s\n' "$value"
  [ -n "$value" ]
}

set_meta() {
  local f="$APPS_DIR/$1/meta.env" k="$2" v="$3" tmp legacy
  mkdir -p "$APPS_DIR/$1"
  touch "$f"
  tmp="$f.tmp"
  legacy=$(_meta_legacy_key "$k")
  # no sed: avoids GNU/BSD differences and issues with special characters
  awk -v k="$k" -v v="$v" -v legacy="$legacy" '
    BEGIN { done = 0 }
    $0 ~ "^" k "=" { print k "=" v; done = 1; next }
    legacy != "" && $0 ~ "^" legacy "=" { next }
    { print }
    END { if (!done) print k "=" v }
  ' "$f" > "$tmp" && mv "$tmp" "$f"
}

# Rewrites an old meta.env (NOME/TIPO/CRIADO/IMAGEM, TIPO=imagem) into the
# English keys. Idempotent; used by migrate_legacy_layout.
migrate_meta_file() {
  local f="$1" tmp
  [ -f "$f" ] || return 0
  tmp="$f.tmp"
  awk '
    /^NOME=/    { print "NAME=" substr($0, 6); next }
    /^TIPO=/    { v = substr($0, 6); if (v == "imagem") v = "image"; print "TYPE=" v; next }
    /^IMAGEM=/  { print "IMAGE=" substr($0, 8); next }
    /^CRIADO=/  { print "CREATED=" substr($0, 8); next }
    { print }
  ' "$f" > "$tmp" && mv "$tmp" "$f"
}

# Migrates old on-disk names/layout from the Portuguese releases so existing
# installs and restored backups keep working. Safe to call repeatedly.
migrate_legacy_layout() {
  ensure_dirs
  local app f rf
  # global.env config keys (portable rewrite, no sed -i)
  if [ -f "$ETC_DIR/global.env" ] && \
     grep -qE '^(BACKUP_HORA|BACKUP_DIAS|TELA_DOMAIN|TELA_PORT)=' "$ETC_DIR/global.env"; then
    local g="$ETC_DIR/global.env" line tmpg="$ETC_DIR/global.env.tmp"
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        BACKUP_HORA=*)  line="BACKUP_HOUR=${line#*=}" ;;
        BACKUP_DIAS=*)  line="BACKUP_DAYS=${line#*=}" ;;
        TELA_DOMAIN=*)  line="PANEL_DOMAIN=${line#*=}" ;;
        TELA_PORT=*)    line="PANEL_PORT=${line#*=}" ;;
      esac
      printf '%s\n' "$line"
    done < "$g" > "$tmpg" && mv "$tmpg" "$g"
    chmod 600 "$g" 2>/dev/null || true
  fi
  # meta.env keys
  for app in $(list_apps); do
    migrate_meta_file "$APPS_DIR/$app/meta.env"
  done
  # runtime state files
  [ -f "$STATE_DIR/backup.ultimo" ] && mv -f "$STATE_DIR/backup.ultimo" "$STATE_DIR/backup.last" 2>/dev/null || true
  [ -f "$STATE_DIR/backup.ok.remoto" ] && mv -f "$STATE_DIR/backup.ok.remoto" "$STATE_DIR/backup.ok.remote" 2>/dev/null || true
  [ -f "$STATE_DIR/backup.falha" ] && mv -f "$STATE_DIR/backup.falha" "$STATE_DIR/backup.failed" 2>/dev/null || true
  [ -f "$STATE_DIR/tela.ativo" ] && mv -f "$STATE_DIR/tela.ativo" "$STATE_DIR/panel.enabled" 2>/dev/null || true
  if [ -f "$STATE_DIR/tela.pid" ] && [ ! -f "$STATE_DIR/panel.pid" ]; then
    mv -f "$STATE_DIR/tela.pid" "$STATE_DIR/panel.pid" 2>/dev/null || true
  fi
  [ -f "$STATE_DIR/tela.try" ] && mv -f "$STATE_DIR/tela.try" "$STATE_DIR/panel.try" 2>/dev/null || true
  if [ -d "$VPS_HOME/tela" ] && [ ! -d "$PANEL_DIR" ]; then
    mv "$VPS_HOME/tela" "$PANEL_DIR" 2>/dev/null || true
  fi
  [ -f "$ETC_DIR/tela.code" ] && [ ! -f "$ETC_DIR/panel.code" ] && mv "$ETC_DIR/tela.code" "$ETC_DIR/panel.code" 2>/dev/null || true
  if [ -f "$LOG_DIR/tela-auth.log" ] && [ ! -f "$LOG_DIR/panel-auth.log" ]; then
    mv "$LOG_DIR/tela-auth.log" "$LOG_DIR/panel-auth.log" 2>/dev/null || true
  fi
  # inside containers: /etc/vps/banco.env -> db.env (+ legacy symlink)
  for app in $(list_apps); do
    [ "$(get_meta "$app" TYPE)" = "static" ] && continue
    [ "$(get_meta "$app" TYPE)" = "image" ] && continue
    rf=$(rootfs_of "$app")
    [ -d "$rf/etc/vps" ] || continue
    if [ -f "$rf/etc/vps/banco.env" ] && [ ! -e "$rf/etc/vps/db.env" ]; then
      mv "$rf/etc/vps/banco.env" "$rf/etc/vps/db.env" 2>/dev/null || true
      ln -sf db.env "$rf/etc/vps/banco.env" 2>/dev/null || true
    fi
    [ -f "$rf/etc/vps/provisionado" ] && [ ! -e "$rf/etc/vps/provisioned" ] && \
      mv "$rf/etc/vps/provisionado" "$rf/etc/vps/provisioned" 2>/dev/null || true
  done
  return 0
}

# Reads a key from app.env. For projects with a rootfs, the file lives inside
# the container (/srv/app.env); static sites and images keep it on the Termux side.
get_app_env() {
  local f
  if [ -f "$(rootfs_of "$1")/srv/app.env" ] && [ "$(get_meta "$1" TYPE)" != "image" ]; then
    f="$(rootfs_of "$1")/srv/app.env"
  elif [ -f "$APPS_DIR/$1/app.env" ]; then
    f="$APPS_DIR/$1/app.env"
  else
    return 1
  fi
  local v
  v=$(grep -E "^$2=" "$f" 2>/dev/null | head -n1 | cut -d= -f2-)
  # values are written in quotes (see env_line); strip them on read
  case "$v" in
    \"*\") v=${v#\"}; v=${v%\"} ;;
    \'*\') v=${v#\'}; v=${v%\'} ;;
  esac
  printf '%s\n' "$v"
  return 0
}

# Writes KEY="value" to app.env. Quotes are mandatory: start.sh does
# `source` on the file, and without them `START_CMD=python3 /srv/app/app.py` is
# not an assignment at all — bash assigns START_CMD=python3 and TRIES TO RUN
# /srv/app/app.py (that is what broke the first project on the device).
env_line() {
  local k=$1 v=${2-}
  v=${v//\\/\\\\}
  v=${v//\"/\\\"}
  printf '%s="%s"\n' "$k" "$v"
}

# project app.env (user-editable path)
app_env_path() {
  if [ "$(get_meta "$1" TYPE)" = "static" ] || [ "$(get_meta "$1" TYPE)" = "image" ]; then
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
  elif [ -d "$ROOTFS_LEGACY/$a" ]; then      # old layout (proot-distro 4)
    echo "$ROOTFS_LEGACY/$a"
  else
    echo "$ROOTFS_BASE/$a/rootfs"
  fi
}
rootfs_ok() { [ -d "$(rootfs_of "$1")/etc" ]; }

# ------------------------------------------------------------------ tailscale
# Without a domain of your own, the way out is Tailscale Funnel: a fixed public
# URL (https://<host>.<tailnet>.ts.net) with valid TLS and nothing to buy.
#
# Two Android details that force how it starts:
#  1. the binary is Go and reads /etc/resolv.conf, which does NOT exist here
#     (Termux uses $PREFIX/etc/resolv.conf) → `proot -b` mounts the file;
#  2. no CA in the path Go expects → SSL_CERT_FILE points to the Termux cert.pem.
# `--tun=userspace-networking` because there is no /dev/net/tun without root.
TS_DIR="${TS_DIR:-$HOME/.ts}"
TS_BIN="${TS_BIN:-$EDGE_DIR/bin/tailscale}"
TSD_BIN="${TSD_BIN:-$EDGE_DIR/bin/tailscaled}"
TS_SOCK="$TS_DIR/tailscaled.sock"

ts_ok()      { [ -x "$TS_BIN" ] && [ -x "$TSD_BIN" ]; }
ts()         { "$TS_BIN" --socket="$TS_SOCK" "$@"; }
# The daemon runs inside proot, so the process/argv name changes. Looks for
# the stable argument ("tailscaled --tun") and, as a fallback, the pidfile.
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
  ts_ok || { warn "tailscale not installed — run: bash install.sh"; return 1; }
  ts_running && return 0
  info "starting tailscaled (userspace mode, no root)"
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

# Reapplies ALL Funnel routes from meta.env (PATH field).
# Each route goes straight to the project port, because Funnel REMOVES the prefix
# before forwarding (/test/x arrives as /x). Sending it to Caddy would not
# work: it would receive "/x" without knowing which project it belongs to.
funnel_sync() {
  ts_ready || { warn "tailscale is not logged in — run: vpsctl edge tailscale"; return 1; }
  local name path port target out rc link="" missing=0
  # clears old routes (the old "off" form may not exist; ignore it)
  timeout 20 "$TS_BIN" --socket="$TS_SOCK" funnel --bg 443 off >/dev/null 2>&1 || true

  for name in $(list_apps); do
    path=$(get_meta "$name" PATH 2>/dev/null || true)
    [ -n "$path" ] || continue
    [ "$(get_meta "$name" ENABLED 2>/dev/null)" = "1" ] || continue

    port=$(get_meta "$name" PORT 2>/dev/null || true)
    if [ -z "$port" ]; then
      warn "$name has no port set — cannot publish by path"
      continue
    fi
    # static sites are served by their own caddy on the same port (see start_static)
    target="http://127.0.0.1:$port"

    # `timeout` because the CLI waits when Funnel is not enabled
    # in the tailnet — without it, the command hangs forever.
    out=$(timeout 30 "$TS_BIN" --socket="$TS_SOCK" funnel --bg --set-path "$path" "$target" 2>&1)
    rc=$?
    case "$out" in
      *"not enabled"*|*"not available"*)
        missing=1
        link=$(printf '%s' "$out" | grep -oE 'https://login\.tailscale\.com/[^ ]+' | head -1)
        break ;;
    esac
    [ "$rc" = 0 ] || warn "failed to publish $name at $path: $(printf '%s' "$out" | head -1)"
  done

  if [ "$missing" = 1 ]; then
    warn "Funnel is not enabled in this tailnet"
    echo
    if [ -n "$link" ]; then
      echo "  enable it (once, in the browser):"
      echo "    $link"
    else
      echo "  enable at: https://login.tailscale.com/admin/acls (\"funnel\" attribute)"
    fi
    echo
    note "the routes are already saved: once enabled, 'vpsctl publico' applies everything"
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
# Every cloudflared use goes through here. On Android it does NOT work directly:
#  1. being a Go binary, it reads /etc/resolv.conf — which does not exist (Termux
#     uses $PREFIX/etc/resolv.conf) → proot -b fixes it;
#  2. no CA in the path Go expects → SSL_CERT_FILE;
#  3. it reads TUNNEL_NAME/TUNNEL_TOKEN from the environment and, thinking it is a
#     NAMED tunnel, fails with "Error locating origin cert" → env -u.
CF_BIN="$EDGE_DIR/bin/cloudflared"

cf() {
  SSL_CERT_FILE="${PREFIX:-/data/data/com.termux/files/usr}/etc/tls/cert.pem" \
  env -u TUNNEL_NAME -u TUNNEL_TOKEN \
    proot -b "${PREFIX:-/data/data/com.termux/files/usr}/etc/resolv.conf:/etc/resolv.conf" \
    "$CF_BIN" "$@"
}

# same, to run in the background with a log
cf_bg() {
  local log=$1; shift
  SSL_CERT_FILE="${PREFIX:-/data/data/com.termux/files/usr}/etc/tls/cert.pem" \
  nohup env -u TUNNEL_NAME -u TUNNEL_TOKEN \
    proot -b "${PREFIX:-/data/data/com.termux/files/usr}/etc/resolv.conf:/etc/resolv.conf" \
    "$CF_BIN" "$@" >> "$log" 2>&1 < /dev/null &
  echo $!
}

# Cloudflare Tunnel without an account or domain. Good for webhooks/demos: the URL
# is random and CHANGES on every restart (not a fixed VPS address).
#
# Two mandatory tweaks on Android, the same as for tailscaled:
#  - proot -b for resolv.conf (the Go binary does not find /etc/resolv.conf);
#  - SSL_CERT_FILE, otherwise "x509: certificate signed by unknown authority".
QUICK_PID="$STATE_DIR/quicktunnel.pid"
QUICK_LOG="$LOG_DIR/quicktunnel.log"

quick_url() {
  grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$QUICK_LOG" 2>/dev/null \
    | grep -v api | tail -1
}

quick_running() { pid_alive "$QUICK_PID"; }

quick_start() {
  local port=$1 url="" i
  [ -x "$EDGE_DIR/bin/cloudflared" ] || { warn "cloudflared not installed (bash install.sh)"; return 1; }
  quick_running && { quick_url; return 0; }
  : > "$QUICK_LOG"
  cf_bg "$QUICK_LOG" tunnel --url "http://127.0.0.1:$port" --no-autoupdate > "$QUICK_PID"
  for i in $(seq 1 45); do
    sleep 1
    url=$(quick_url)
    [ -n "$url" ] && break
    pid_alive "$QUICK_PID" || break
  done
  [ -n "$url" ] || { warn "the tunnel did not come up — see $QUICK_LOG"; return 1; }
  echo "$url"
}

quick_stop() { stop_pidfile "$QUICK_PID"; rm -f "$QUICK_PID"; }

# ------------------------------------------------------------------ ports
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

# Port that proot exposes on the host when the image listens on a privileged
# port (proot --redirect-ports: 22→2022, 80→2080, 443→2443).
redirect_port() {
  case "$1" in
    22)  echo 2022 ;;
    80)  echo 2080 ;;
    443) echo 2443 ;;
    *)   echo "$1" ;;
  esac
}

# ------------------------------------------------------------------ processes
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
# A single listener (:PORT) routing by Host. No port ambiguity in the
# site address, and no dependence on a header coming from the tunnel.
gen_caddyfile() {
  local out="$EDGE_DIR/Caddyfile" name domain port type m cpath
  local acme_dir="$ETC_DIR/acme" tls_host tls_cert tls_key tls_line
  local public_hosts="" panel_guard=""
  mkdir -p "$acme_dir"

  tls_host=$(load_global >/dev/null 2>&1; echo "${EDGE_TLS_HOST:-}")
  tls_cert="${EDGE_TLS_CERT:-$HOME/.acme.sh/${tls_host}_ecc/fullchain.cer}"
  tls_key="${EDGE_TLS_KEY:-$HOME/.acme.sh/${tls_host}_ecc/${tls_host}.key}"
  if [ -n "$tls_host" ] && [ -f "$tls_cert" ] && [ -f "$tls_key" ]; then
    tls_line="tls $tls_cert $tls_key"
  else
    # no certificate yet: uses the Caddy internal CA (the browser warns, but
    # it proves port forwarding works before the domain exists)
    tls_line="tls internal"
  fi

  # Public hostnames reach Caddy through cloudflared, so remote_ip is 127.0.0.1
  # and cannot distinguish them from local/tailnet requests. Collect every
  # configured domain (and the public panel host, if any) to deny the local
  # panel/JSON on those Host values.
  for name in $(list_apps); do
    domain=$(get_meta "$name" DOMAIN 2>/dev/null || true)
    [ -n "$domain" ] && public_hosts="$public_hosts $domain"
  done
  [ -n "${PANEL_DOMAIN:-}" ] && public_hosts="$public_hosts $PANEL_DOMAIN"
  public_hosts="${public_hosts# }"
  if [ -n "$public_hosts" ]; then
    panel_guard=$(printf '\n\t@panel_public {\n\t\thost %s\n\t\tpath /__vps/panel* /__vps/tela* /__vps/stats.json\n\t}\n\thandle @panel_public {\n\t\trespond 404\n\t}\n' "$public_hosts")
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
		# json: the panel (vpsctl panel) reads the access log to count usage per project
		format json
	}
}

# Routes common to internal HTTP (:8080) and direct HTTPS (:8443).
# The same set is used in both because the no-domain mode (Funnel) points
# straight to the project port, and direct/LAN mode uses these paths.
(routes) {
	encode zstd gzip

	# local health check (used by: vpsctl doctor)
	@health path /__vps/health
	handle @health {
		respond "ok" 200
	}
$panel_guard
	# local OLED panel (vpsctl panel): page and stats.json generated by the collector.
	# Only exists on :8080/:8443 from localhost and the tailnet (the guard blocks the LAN)
	# — it is not a domain route. The tunnel also comes from 127.0.0.1, so deny
	# the panel paths explicitly when the Host is a public domain.
	@panel_redir path /__vps/panel /__vps/tela
	handle @panel_redir {
		redir * /__vps/panel/ 308
	}
	@panel_manifest path /__vps/panel/manifest.webmanifest /__vps/tela/manifest.webmanifest
	handle @panel_manifest {
		root * $PANEL_DIR
		rewrite * /manifest.webmanifest
		header Content-Type "application/manifest+json; charset=utf-8"
		header Cache-Control "no-store"
		file_server
	}
	handle_path /__vps/panel/* {
		root * $PANEL_DIR
		header Cache-Control "no-store"
		file_server
	}
	handle_path /__vps/tela/* {
		root * $PANEL_DIR
		header Cache-Control "no-store"
		file_server
	}
	@panel_stats path /__vps/stats.json
	handle @panel_stats {
		root * $PANEL_DIR
		rewrite * /stats.json
		header Cache-Control "no-store"
		file_server
	}

	# Let's Encrypt challenge (acme.sh --webroot)
	handle /.well-known/acme-challenge/* {
		root * $acme_dir
		file_server
	}
EOF
    for name in $(list_apps); do
      [ "$(get_meta "$name" ENABLED)" = "1" ] || continue
      domain=$(get_meta "$name" DOMAIN || true)
      port=$(get_meta "$name" PORT || true)
      type=$(get_meta "$name" TYPE || true)
      cpath=$(get_meta "$name" PATH 2>/dev/null || true)

      if [ -n "$domain" ]; then
        # Caddy matcher names allow only [A-Za-z0-9_]
        m="@$(printf '%s' "$name" | tr '-' '_')"
        cat <<EOF

	# ---- $name ($type) by domain: $domain ------------------------------
	$m host $domain
	handle $m {
EOF
        if [ "$type" = "static" ]; then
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

      # route by path: tailnet (http://<host-tailnet>:8080/app) and direct
      # access (https://domain:8443/app). Here the prefix IS stripped by Caddy.
      if [ -n "$cpath" ]; then
        cat <<EOF

	# ---- $name ($type) by path: $cpath -------------------------------
	handle $cpath {
		redir * $cpath/ 308
	}
	handle_path $cpath/* {
EOF
        if [ "$type" = "static" ]; then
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

# Internal: Cloudflare tunnel and Tailscale (no TLS, to avoid exposing 443).
# The remote_ip guard sits inside a route to run BEFORE any
# handle: only localhost and the tailnet (100.64.0.0/10 + Tailscale ULA) pass;
# the rest — including anyone on the same Wi-Fi — gets 403.
http://:$EDGE_HTTP_PORT {
	log
	route {
		@denied not remote_ip 127.0.0.1/32 ::1/128 100.64.0.0/10 fd7a:115c:a1e0::/48
		respond @denied "restricted access: use the tailnet or the public domain" 403
		import routes
	}
}

# Direct from the internet: external 443 -> 8443 (via port forward/UPnP)
https://:$EDGE_HTTPS_PORT {
	$tls_line
	log
	route {
		@denied not remote_ip 127.0.0.1/32 ::1/128 100.64.0.0/10 fd7a:115c:a1e0::/48
		respond @denied "restricted access: use the tailnet or the public domain" 403
		import routes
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
    # no "metrics": if an old instance is still alive, the new cloudflared
    # dies with "bind: address already in use" and the tunnel returns 530.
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
    # public status dashboard: tunnel -> the loopback auth server in vps-panel.py
    if [ -n "${PANEL_DOMAIN:-}" ]; then
      echo "  - hostname: $PANEL_DOMAIN"
      echo "    service: http://127.0.0.1:${PANEL_PORT:-8081}"
      echo "    originRequest:"
      echo "      connectTimeout: 30s"
    fi
    # extra hosts: "auth.domain=9004" -> straight to the app port
    for par in ${EXTRA_HOSTS:-}; do
      local host=${par%%=*} port=${par##*=}
      [ -n "$host" ] && [ -n "$port" ] && [ "$host" != "$port" ] || continue
      echo "  - hostname: $host"
      echo "    service: http://127.0.0.1:$port"
      echo "    originRequest:"
      echo "      connectTimeout: 30s"
    done
    echo "  - service: http_status:404"
  } > "$out"
  echo "$out"
}

start_caddy() {
  pid_alive "$STATE_DIR/caddy.pid" && return 0
  [ -x "$EDGE_DIR/bin/caddy" ] || { warn "caddy not installed (run: bash install.sh)"; return 1; }
  gen_caddyfile >/dev/null
  info "starting caddy on :$EDGE_HTTP_PORT"
  nohup "$EDGE_DIR/bin/caddy" run --config "$EDGE_DIR/Caddyfile" --adapter caddyfile \
    >> "$LOG_DIR/caddy.log" 2>&1 &
  echo $! > "$STATE_DIR/caddy.pid"
  sleep 1
  pid_alive "$STATE_DIR/caddy.pid" || { warn "caddy died — see $LOG_DIR/caddy.log"; return 1; }
}

reload_caddy() {
  pid_alive "$STATE_DIR/caddy.pid" || { start_caddy || true; return 0; }
  gen_caddyfile >/dev/null
  if ! "$EDGE_DIR/bin/caddy" reload --config "$EDGE_DIR/Caddyfile" --adapter caddyfile \
      --address 127.0.0.1:2019 >> "$LOG_DIR/caddy.log" 2>&1; then
    warn "caddy reload failed — restarting"
    stop_pidfile "$STATE_DIR/caddy.pid"
    start_caddy || true
  fi
  return 0
}

# ------------------------------------------------------------------ OLED panel
# The collector (vps-panel.py) writes stats.json every 2 s; Caddy serves the page
# at /__vps/panel/ (legacy alias /__vps/tela/) and the JSON at /__vps/stats.json,
# only on the edge local address.
panel_url() {
  local port="${EDGE_HTTP_PORT:-8080}"
  printf 'http://127.0.0.1:%s/__vps/panel/' "$port"
}

panel_start() {
  ensure_dirs
  migrate_legacy_layout >/dev/null 2>&1 || true
  mkdir -p "$PANEL_DIR"
  [ -f "$VPS_HOME/bin/vps-panel.html" ] && cp "$VPS_HOME/bin/vps-panel.html" "$PANEL_DIR/index.html"
  pid_alive "$STATE_DIR/panel.pid" && return 0
  command -v python3 >/dev/null 2>&1 || { warn "python3 missing (pkg install python)"; return 1; }
  PANEL_PORT="${PANEL_PORT:-8081}" setsid nohup python3 "$VPS_HOME/bin/vps-panel.py" >> "$LOG_DIR/panel.log" 2>&1 </dev/null &
  echo $! > "$STATE_DIR/panel.pid"
  sleep 1
  if ! pid_alive "$STATE_DIR/panel.pid"; then
    warn "panel collector did not start — see $LOG_DIR/panel.log"
    return 1
  fi
}

panel_stop() {
  stop_pidfile "$STATE_DIR/panel.pid"
}

# cloudflared runs as a child of proot: killing only the wrapper pid in the
# state file leaves the real cloudflared alive and connected (orphan), and a
# new start then adds a second connector with an old config. Kill them all.
_kill_tunnel_procs() {
  local signal=$1 pid line
  while read -r pid line; do
    [ -n "$pid" ] || continue
    case "$line" in
      *"$CF_BIN"*"tunnel"*"--config"*)
        case "$line" in
          *bash*|*grep*) continue ;;
        esac
        kill "-$signal" "$pid" 2>/dev/null || true
        ;;
    esac
  done < <(ps -A -o pid,args 2>/dev/null | tail -n +2)
  return 0
}

stop_tunnel() {
  stop_pidfile "$STATE_DIR/cloudflared.pid"
  _kill_tunnel_procs TERM
  local _i
  for _i in 1 2 3 4 5 6; do
    ps -A -o args 2>/dev/null | grep -F "$CF_BIN tunnel" | grep -v grep >/dev/null || return 0
    sleep 0.5
  done
  _kill_tunnel_procs KILL
  return 0
}

start_tunnel() {
  pid_alive "$STATE_DIR/cloudflared.pid" && return 0
  [ -x "$CF_BIN" ] || { warn "cloudflared not installed"; return 1; }
  local pid
  _kill_tunnel_procs TERM
  sleep 0.5
  if [ -n "$TUNNEL_TOKEN" ]; then
    # token: cloudflared itself reads TUNNEL_TOKEN, so we do not use env -u here
    pid=$(cf_bg "$LOG_DIR/cloudflared.log" tunnel --no-autoupdate run --token "$TUNNEL_TOKEN")
  elif [ -f "$EDGE_DIR/credentials.json" ]; then
    gen_tunnel_config >/dev/null
    pid=$(cf_bg "$LOG_DIR/cloudflared.log" tunnel --no-autoupdate \
            --config "$EDGE_DIR/cloudflared.yml" run)
  else
    warn "no tunnel configured (run: vpsctl edge setup)"
    return 1
  fi
  echo "$pid" > "$STATE_DIR/cloudflared.pid"
  sleep 2
  pid_alive "$STATE_DIR/cloudflared.pid"
}

# ------------------------------------------------------------------ projects
start_project() {
  local name=$1 alias type
  alias=$(container_of "$name")
  pid_alive "$STATE_DIR/$name.pid" && return 0
  type=$(get_meta "$name" TYPE)

  # Static has no container: it is served by Caddy itself, on a port of its
  # own. That way Funnel (which strips the path prefix) can point straight
  # to that port, and the project keeps the SPA fallback (try_files).
  if [ "$type" = "static" ]; then
    start_static "$name"
    return $?
  fi

  rootfs_ok "$name" || { warn "$name: container missing"; return 1; }

  info "starting $name"

  if [ "$type" = "image" ]; then
    # Docker/OCI image: runs the entrypoint defined by the image itself.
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
  pid_alive "$STATE_DIR/$name.pid" || { warn "$name died while starting — see $LOG_DIR/$name.log"; return 1; }
}

stop_project() {
  local name=$1 alias
  alias=$(container_of "$name")
  info "stopping $name"
  # kills the whole container tree (proot-distro 5)
  [ "$(get_meta "$name" TYPE 2>/dev/null)" = "static" ] || proot-distro kill "$alias" >/dev/null 2>&1 || true
  stop_pidfile "$STATE_DIR/$name.pid"
  return 0
}

# Dedicated Caddy for a static site (own port, with SPA fallback).
start_static() {
  local name=$1 port cfg
  port=$(get_meta "$name" PORT 2>/dev/null || true)
  if [ -z "$port" ]; then
    warn "$name (static) has no port — recreate with: vpsctl new $name --type static"
    return 1
  fi
  pid_alive "$STATE_DIR/$name.pid" && return 0
  [ -x "$EDGE_DIR/bin/caddy" ] || { warn "caddy not installed (run: bash install.sh)"; return 1; }
  mkdir -p "$APPS_DIR/$name/site"
  cfg="$APPS_DIR/$name/Caddyfile"
  cat > "$cfg" <<EOF
{
	admin off
	auto_https off
}
http://:$port {
	bind 127.0.0.1
	encode zstd gzip
	root * $APPS_DIR/$name/site
	try_files {path} /index.html
	file_server
}
EOF
  info "starting $name (static on 127.0.0.1:$port)"
  nohup "$EDGE_DIR/bin/caddy" run --config "$cfg" --adapter caddyfile \
    >> "$LOG_DIR/$name.log" 2>&1 < /dev/null &
  echo $! > "$STATE_DIR/$name.pid"
  sleep 1
  pid_alive "$STATE_DIR/$name.pid" || { warn "$name did not start — see $LOG_DIR/$name.log"; return 1; }
  return 0
}

restart_project() {
  local name=$1 type
  type=$(get_meta "$name" TYPE)
  if [ "$type" = "image" ]; then
    stop_project "$name"
    start_project "$name"
    return $?
  fi
  if rootfs_ok "$name"; then
    proot-distro login "$(container_of "$name")" -- supervisorctl restart app \
      >/dev/null 2>&1 || true
  fi
}

# ------------------------------------------------------------------ utilities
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

# safe defaults even if whoever loaded the lib does not call load_global()
load_global


# ------------------------------------------------------------------ backup
# One backup per day, triggered by the watchdog (does not depend on cron, which
# on Android dies with the app if there is no wake-lock).
BACKUP_MARK="$STATE_DIR/backup.last"
BACKUP_OK_LOCAL="$STATE_DIR/backup.ok.local"
BACKUP_OK_REMOTE="$STATE_DIR/backup.ok.remote"
BACKUP_FAILURE="$STATE_DIR/backup.failed"

backup_last_day() { cat "$BACKUP_MARK" 2>/dev/null || echo ""; }

backup_due() {
  local today; today=$(date +%Y-%m-%d)
  local hour; hour=$(date +%H)
  [ "$(backup_last_day)" = "$today" ] && return 1
  # 10# prevents "08" from being read as octal
  [ $((10#$hour)) -ge $((10#$BACKUP_HOUR)) ]
}

RESTIC_PASS="$ETC_DIR/restic.pass"

restic_ok() { command -v restic >/dev/null 2>&1 && [ -n "${RESTIC_REPOSITORY:-}" ] && [ -s "$RESTIC_PASS" ]; }

restic_env() {
  export RESTIC_REPOSITORY="$RESTIC_REPOSITORY"
  export RESTIC_PASSWORD_FILE="$RESTIC_PASS"
}

# One deduplicated snapshot. Builds an ephemeral directory with dumps and secrets
# and sends it along with each project /srv; restic stores only what changed.
backup_restic() {
  restic_env
  local stage="$STATE_DIR/backup-stage" app
  rm -rf "$stage"; mkdir -p "$stage"

  cp "$ETC_DIR/global.env" "$stage/global.env" 2>/dev/null || true
  cp "$EDGE_DIR/Caddyfile" "$stage/Caddyfile" 2>/dev/null || true
  cp "$EDGE_DIR/cloudflared.yml" "$stage/cloudflared.yml" 2>/dev/null || true
  cp "$EDGE_DIR/tunnel-id" "$stage/tunnel-id" 2>/dev/null || true
  mkdir -p "$stage/secrets"
  cp "$HOME/.cloudflared/cert.pem" "$stage/secrets/" 2>/dev/null || true
  cp "$HOME/.ts/tailscaled.state" "$stage/secrets/tailscaled.state" 2>/dev/null || true
  cp "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/authorized_keys" "$stage/secrets/" 2>/dev/null || true
  cp "$EDGE_DIR/credentials.json" "$stage/secrets/" 2>/dev/null || true
  chmod -R go-rwx "$stage" 2>/dev/null || true

  # Full cluster dump: roles, grants and every database (including test DBs).
  # The per-app dumps below stay for selective restores.
  if pg_running && command -v pg_dumpall >/dev/null 2>&1; then
    if pg_dumpall -h 127.0.0.1 -p "$PG_PORT" -U postgres 2>/dev/null \
         | gzip > "$stage/postgres-all.sql.gz"; then
      [ -s "$stage/postgres-all.sql.gz" ] || rm -f "$stage/postgres-all.sql.gz"
    else
      rm -f "$stage/postgres-all.sql.gz"
    fi
  fi

  # Redis: save and copy the RDB so sessions/queues survive a restore.
  if redis_running; then
    redis-cli -h 127.0.0.1 -p "$REDIS_PORT" save >/dev/null 2>&1 || true
    if [ -s "$REDIS_DATA/dump.rdb" ]; then
      cp "$REDIS_DATA/dump.rdb" "$stage/redis-dump.rdb" 2>/dev/null || true
    fi
  fi

  # Small manifest to rebuild the same Termux/Android base.
  {
    date -Is
    uname -a
    echo; echo "## pkg list-installed"
    pkg list-installed 2>/dev/null || true
    echo; echo "## proot-distro"
    proot-distro list 2>/dev/null || true
    echo; echo "## android"
    getprop ro.product.model 2>/dev/null || true
    getprop ro.build.version.release 2>/dev/null || true
  } > "$stage/system-info.txt" 2>/dev/null || true

  for app in $(list_apps); do
    cp "$APPS_DIR/$app/meta.env" "$stage/$app.meta.env" 2>/dev/null || true
    [ "$(get_meta "$app" TYPE)" = "static" ] && continue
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
  local d
  for d in "$ETC_DIR" "$PANEL_DIR" "$VPS_HOME/bin" "$VPS_HOME/docs" \
           "$HOME/.termux" "$HOME/.ssh" "$HOME/.cloudflared"; do
    [ -d "$d" ] && alvos+=("$d")
  done
  local extra
  for extra in $BACKUP_EXTRA_PATHS; do
    [ -e "$extra" ] && alvos+=("$extra")
  done
  for app in $(list_apps); do
    [ "$(get_meta "$app" TYPE)" = "static" ] && continue
    local rootfs; rootfs=$(rootfs_of "$app")
    [ -d "$rootfs/srv" ] && alvos+=("$rootfs/srv")
    [ -d "$rootfs/etc/supervisor" ] && alvos+=("$rootfs/etc/supervisor")
    [ -d "$rootfs/etc/vps" ] && alvos+=("$rootfs/etc/vps")
  done

  # Android denies xattr on /data (user.serial): restic warns and exits with
  # code 3 even after saving the snapshot. So 0 and 3 are success.
  local rc=0
  restic backup --tag vps-fold6 --host fold6 \
    --exclude node_modules --exclude .venv --exclude .git --exclude '*.log' \
    "${alvos[@]}" >> "$LOG_DIR/backup.log" 2>&1 || rc=$?
  # 0 = ok; 3 = saved, but something could not be read (warning). Others = real failure.
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
    printf '%s restic backup exited with %s\n' "$(date '+%Y-%m-%d %H:%M')" "$rc" >> "$LOG_DIR/backup.log"
    return 1
  fi

  # forget is cheap; prune (which rewrites packs) costs ~1 min. Runs on
  # Sundays, when the cost does not bother.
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

backup_run() {
  if restic_ok; then
    if backup_restic; then
      echo "$(date +%Y-%m-%d)" > "$BACKUP_MARK"
      return 0
    fi
    printf '%s restic FAILED, falling back to .tgz\n' "$(date '+%Y-%m-%d %H:%M')" >> "$LOG_DIR/backup.log"
  fi
  backup_tgz
}

backup_tgz() {
  local stamp dir app pg size
  stamp=$(date +%Y%m%d-%H%M%S)
  dir="$BACKUP_DIR/$stamp"
  mkdir -p "$dir" || return 1

  # configuration and edge (without the binaries, which are large and downloadable)
  cp "$ETC_DIR/global.env" "$dir/global.env" 2>/dev/null || true
  cp "$EDGE_DIR/Caddyfile" "$dir/Caddyfile" 2>/dev/null || true
  cp "$EDGE_DIR/cloudflared.yml" "$dir/cloudflared.yml" 2>/dev/null || true
  cp "$EDGE_DIR/tunnel-id" "$dir/tunnel-id" 2>/dev/null || true

  # credentials: without them restore does not reconnect tunnel, tailnet or SSH
  tar -czf "$dir/secrets.tgz" -C "$HOME" \
    .cloudflared/cert.pem \
    .ts/tailscaled.state \
    .ssh/id_ed25519 .ssh/id_ed25519.pub .ssh/authorized_keys \
    vps/edge/credentials.json 2>/dev/null || true
  chmod 600 "$dir/secrets.tgz" 2>/dev/null || true

  # Full Postgres cluster (roles, grants, every database) and Redis RDB.
  if pg_running && command -v pg_dumpall >/dev/null 2>&1; then
    pg_dumpall -h 127.0.0.1 -p "$PG_PORT" -U postgres 2>/dev/null \
      | gzip > "$dir/postgres-all.sql.gz" || rm -f "$dir/postgres-all.sql.gz"
  fi
  if redis_running; then
    redis-cli -h 127.0.0.1 -p "$REDIS_PORT" save >/dev/null 2>&1 || true
    [ -s "$REDIS_DATA/dump.rdb" ] && cp "$REDIS_DATA/dump.rdb" "$dir/redis-dump.rdb" 2>/dev/null || true
  fi

  # Local configuration and panel/TUI assets that live outside the apps.
  tar -czf "$dir/etc.tgz" -C "$VPS_HOME" etc 2>/dev/null || true
  tar -czf "$dir/panel.tgz" -C "$VPS_HOME" panel 2>/dev/null || true
  tar -czf "$dir/bin.tgz" -C "$VPS_HOME" bin 2>/dev/null || true
  tar -czf "$dir/docs.tgz" -C "$VPS_HOME" docs 2>/dev/null || true
  tar -czf "$dir/termux.tgz" -C "$HOME" .termux .ssh .cloudflared 2>/dev/null || true
  [ -n "$BACKUP_EXTRA_PATHS" ] && \
    tar -czf "$dir/extra.tgz" -P $BACKUP_EXTRA_PATHS 2>/dev/null || true

  {
    date -Is
    uname -a
    echo; echo "## pkg list-installed"
    pkg list-installed 2>/dev/null || true
    echo; echo "## proot-distro"
    proot-distro list 2>/dev/null || true
    echo; echo "## android"
    getprop ro.product.model 2>/dev/null || true
    getprop ro.build.version.release 2>/dev/null || true
  } > "$dir/system-info.txt" 2>/dev/null || true

  for app in $(list_apps); do
    cp "$APPS_DIR/$app/meta.env" "$dir/$app.meta.env" 2>/dev/null || true
    tar -czf "$dir/$app-apps.tgz" -C "$APPS_DIR/$app" . 2>/dev/null || true

    [ "$(get_meta "$app" TYPE)" = "static" ] && continue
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

  # everything in one file: easier to copy and upload
  tar -czf "$BACKUP_DIR/$stamp.tgz" -C "$BACKUP_DIR" "$stamp" 2>/dev/null && rm -rf "$dir"

  size=$(du -sh "$BACKUP_DIR/$stamp.tgz" 2>/dev/null | cut -f1)
  echo "$(date +%Y-%m-%d)" > "$BACKUP_MARK"
  date +%s > "$BACKUP_OK_LOCAL"
  printf '%s backup %s (%s)\n' "$(date '+%Y-%m-%d %H:%M')" "$stamp.tgz" "${size:-?}" >> "$LOG_DIR/backup.log"

  backup_upload "$stamp.tgz"
  backup_cleanup
}

backup_upload() {
  local arq=$1
  [ -n "${RCLONE_REMOTE:-}" ] || return 0
  command -v rclone >/dev/null 2>&1 || {
    printf '%s rclone missing: local backup only\n' "$(date '+%Y-%m-%d %H:%M')" >> "$LOG_DIR/backup.log"
    return 0
  }
  if rclone copy "$BACKUP_DIR/$arq" "$RCLONE_REMOTE" --no-traverse >> "$LOG_DIR/backup.log" 2>&1; then
    date +%s > "$BACKUP_OK_REMOTE"
    printf '%s uploaded to %s\n' "$(date '+%Y-%m-%d %H:%M')" "$RCLONE_REMOTE" >> "$LOG_DIR/backup.log"
  else
    date +%s > "$BACKUP_FAILURE"
    printf '%s FAILED to upload to %s\n' "$(date '+%Y-%m-%d %H:%M')" "$RCLONE_REMOTE" >> "$LOG_DIR/backup.log"
  fi
}

backup_cleanup() {
  local days="${BACKUP_DAYS:-14}"
  # In restic mode, the repository must NEVER be touched by age-based
  # retention: restic already prunes by policy (forget --prune). An age-based
  # delete here would destroy the repository.
  if restic_ok; then
    find "$BACKUP_DIR" -maxdepth 1 -name '*.tgz' -mtime "+$days" -delete 2>/dev/null || true
    return 0
  fi
  # local: deletes .tgz older than N days
  find "$BACKUP_DIR" -maxdepth 1 -name '*.tgz' -mtime "+$days" -delete 2>/dev/null || true
  # old-format folders (YYYYMMDD-HHMMSS), never a restic repository
  find "$BACKUP_DIR" -maxdepth 1 -type d -mtime "+$days" -name '[0-9]*-[0-9]*' \
    -exec rm -rf {} + 2>/dev/null || true
  # remote: same window
  if [ -n "${RCLONE_REMOTE:-}" ] && command -v rclone >/dev/null 2>&1; then
    rclone delete "$RCLONE_REMOTE" --min-age "${days}d" >> "$LOG_DIR/backup.log" 2>&1 || true
  fi
}

# Hours since the file epoch stamp. Fails if it does not exist.
backup_age_hours() {
  local f=$1 ts
  [ -s "$f" ] || return 1
  ts=$(cat "$f" 2>/dev/null) || return 1
  case "$ts" in *[!0-9]*) return 1 ;; esac
  echo $(( ( $(date +%s) - ts ) / 3600 ))
}

backup_status() {
  local last; last=$(backup_last_day)
  printf '%-14s %s\n' "last" "${last:-never}"
  printf '%-14s %s\n' "scheduled" "daily at ${BACKUP_HOUR}h (by the watchdog)"
  if restic_ok; then
    restic_env
    local n; n=$(restic snapshots --json 2>/dev/null | grep -o '"short_id"' | wc -l | tr -d ' ')
    printf '%-14s %s\n' "mode" "restic (deduplicated, incremental)"
    printf '%-14s %s\n' "repository" "$RESTIC_REPOSITORY"
    printf '%-14s %s\n' "snapshots" "${n:-?}"
    printf '%-14s %s\n' "retention" "${RESTIC_KEEP_DAILY} daily · ${RESTIC_KEEP_WEEKLY} weekly · ${RESTIC_KEEP_MONTHLY} monthly"
  else
    printf '%-14s %s\n' "mode" "tgz (full daily)"
    printf '%-14s %s\n' "retention" "${BACKUP_DAYS} days"
  fi
  if restic_ok; then
    :
  else
    printf '%-14s %s\n' "destination" "${RCLONE_REMOTE:-local only ($BACKUP_DIR)}"
  fi
  printf '%-14s %s\n' "size" "$(du -sh "$BACKUP_DIR" 2>/dev/null | cut -f1 || echo -)"
  local h
  local label="local ok"
  restic_ok && label="last snap"
  if h=$(backup_age_hours "$BACKUP_OK_LOCAL"); then
    printf '%-14s %s\n' "$label" "${h}h ago"
  else
    printf '%-14s %s\n' "$label" "never"
  fi
  if [ -n "${RCLONE_REMOTE:-}" ] && ! restic_ok; then
    if h=$(backup_age_hours "$BACKUP_OK_REMOTE"); then
      printf '%-14s %s\n' "drive ok" "${h}h ago"
    else
      printf '%-14s %s\n' "drive ok" "never"
    fi
    if h=$(backup_age_hours "$BACKUP_FAILURE"); then
      # failure only matters if it is more recent than the last success
      local ok_h; ok_h=$(backup_age_hours "$BACKUP_OK_REMOTE" || echo 999999)
      [ "$h" -lt "${ok_h:-999999}" ] && printf '%-14s %s\n' "last failure" "${h}h ago (see logs/backup.log)"
    fi
  fi
}


# ------------------------------------------------------- backup recovery
# The restic repository password only exists on the device. If it dies, the
# snapshots on Drive become unreadable. This routine publishes a recovery copy
# in a directory separate from the repository.
#
# Explicit trade-off: with the password next to the backup, anyone who gains
# access to Drive can read everything. It protects against Google, against a
# single leaked file and against a stolen device — not against a compromised
# Drive account. That is why the recovery directory is separate and can be
# moved to another provider later.
backup_recovery_publish() {
  local dest="${BACKUP_RECOVERY_REMOTE:-}" password
  [ -s "$RESTIC_PASS" ] || { warn "repository password does not exist (run: vpsctl backup init)"; return 1; }
  password=$(cat "$RESTIC_PASS")

  echo "${C_BLD}REPOSITORY PASSWORD (also store it in your password manager):${C_RESET}"
  echo
  echo "    $password"
  echo

  if [ -z "$dest" ]; then
    note "BACKUP_RECOVERY_REMOTE not configured — only printed the password."
    note "to publish: echo 'BACKUP_RECOVERY_REMOTE=gdrive:backups/fold6-recuperacao' >> $ETC_DIR/global.env"
    return 0
  fi
  command -v rclone >/dev/null 2>&1 || { warn "rclone not installed"; return 1; }

  local tmp; tmp=$(mktemp -d)
  printf '%s\n' "$password" > "$tmp/restic.pass"
  cat > "$tmp/RESTORE.txt" <<EOF
FOLD BACKUP RECOVERY
====================

This directory contains the restic repository password for the phone backups.

REPOSITORY: ${RESTIC_REPOSITORY}
PASSWORD:   see restic.pass (next to this file)

RESTORE (on any computer with restic and rclone):

  # 1. configure rclone with the SAME Google account
  rclone config

  # 2. point to the repository and provide the password
  export RESTIC_REPOSITORY="${RESTIC_REPOSITORY}"
  export RESTIC_PASSWORD_FILE=./restic.pass

  # 3. see what exists
  restic snapshots

  # 4. restore everything to a folder
  restic restore latest --target ./restored

  # 5. project database (the dump is inside the snapshot)
  restic dump latest "/data/data/com.termux/files/home/vps/state/backup-stage/myapp.sql.gz" | gunzip | psql ...

 Note: paths inside the snapshot are from the phone
 (/data/data/com.termux/files/home/...). Use --target and browse.

Published at: $(date '+%Y-%m-%d %H:%M')
EOF
  if rclone copy "$tmp" "$dest" --no-traverse >/dev/null 2>&1; then
    ok "recovery copy published at $dest"
    printf '%s recovery published at %s\n' "$(date '+%Y-%m-%d %H:%M')" "$dest" >> "$LOG_DIR/backup.log"
  else
    warn "failed to publish the recovery copy at $dest"
    rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
}
