#!/bin/bash
# ============================================================================
# provision-project.sh — runs INSIDE the project container, as root
# Called by: vpsctl new
#
# Installs: supervisor, runtime (node|python), optional Postgres and/or Redis.
# Does not install systemd, Docker or anything requiring a real kernel.
# ============================================================================
set -euo pipefail

TYPE="node"; PG=""; REDIS=""; NAME="app"

while [ $# -gt 0 ]; do
  case "$1" in
    --type|--tipo) TYPE="$2";  shift 2 ;;
    --pg)          PG="$2";    shift 2 ;;
    --redis)       REDIS="$2"; shift 2 ;;
    --name|--nome) NAME="$2";  shift 2 ;;
    *) shift ;;
  esac
done
[ "$TYPE" = "imagem" ] && TYPE="image"

export DEBIAN_FRONTEND=noninteractive
export UV_INSTALL_DIR=/usr/local/bin

# Prevents package postinst scripts from trying to start services via systemd (which does not exist).
mkdir -p /usr/sbin
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod +x /usr/sbin/policy-rc.d

echo "› apt update"
apt-get update -qq

echo "› base packages"
apt-get install -y -qq --no-install-recommends \
  supervisor ca-certificates curl git unzip xz-utils procps nano less \
  tzdata locales iproute2 net-tools

# locale + timezone
sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen 2>/dev/null || true
locale-gen >/dev/null 2>&1 || true
echo 'LANG=en_US.UTF-8' > /etc/default/locale
ln -sf "/usr/share/zoneinfo/${TZ_APP:-America/Sao_Paulo}" /etc/localtime 2>/dev/null || true

mkdir -p /srv/app /srv/data /srv/logs /etc/vps /etc/supervisor/conf.d

# ---------------------------------------------------------------- runtime
case "$TYPE" in
  node)
    echo "› Node.js 22 (NodeSource)"
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null
    apt-get install -y -qq nodejs
    npm install -g pnpm@9 >/dev/null 2>&1 || true
    ;;
  python)
    echo "› Python 3 + uv"
    apt-get install -y -qq python3 python3-venv python3-pip
    curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1 || true
    if [ ! -x /usr/local/bin/uv ]; then
      [ -x "$HOME/.local/bin/uv" ] && cp "$HOME/.local/bin/uv" /usr/local/bin/uv
    fi
    [ -x /usr/local/bin/uv ] || echo "! uv did not install — the app can use python3 directly"
    ;;
  static)
    echo "› static mode: no runtime installed"
    ;;
esac

# ---------------------------------------------------------------- databases
# Postgres and Redis do NOT run here. Inside proot initdb aborts with
# "data directory has wrong ownership": proot emulates root (uid 0) and initdb
# runs as postgres (uid 101), so they never match. They run natively in
# Termux, shared, with one database/user per project — the address arrives
# ready in /etc/vps/db.env (written by vpsctl; legacy banco.env is a compat symlink).
echo "› databases: native in Termux (DATABASE_URL/REDIS_URL in /etc/vps/db.env)"

# ---------------------------------------------------------------- supervisord
cat > /etc/supervisor/supervisord.conf <<'EOF'
[unix_http_server]
file=/tmp/supervisor.sock
chmod=0700

[supervisord]
logfile=/srv/logs/supervisord.log
logfile_maxbytes=2MB
logfile_backups=2
pidfile=/tmp/supervisord.pid
nodaemon=true
loglevel=info

[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix:///tmp/supervisor.sock

[include]
files = /etc/supervisor/conf.d/*.conf
EOF

cat > /etc/vps/provisioned <<EOF
NAME=$NAME
TYPE=$TYPE
PG=$PG
REDIS=$REDIS
DATE=$(date -Iseconds)
EOF

echo "✔ provisioning of $NAME complete"
