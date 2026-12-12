#!/bin/bash
# ============================================================================
# provision-project.sh — roda DENTRO do container do projeto, como root
# Chamado por: vpsctl new
#
# Instala: supervisor, runtime (node|python), Postgres e/ou Redis opcionais.
# Não instala systemd, Docker ou qualquer coisa que exija kernel real.
# ============================================================================
set -euo pipefail

TIPO="node"; PG=""; REDIS=""; NOME="app"

while [ $# -gt 0 ]; do
  case "$1" in
    --tipo)  TIPO="$2";  shift 2 ;;
    --pg)    PG="$2";    shift 2 ;;
    --redis) REDIS="$2"; shift 2 ;;
    --nome)  NOME="$2";  shift 2 ;;
    *) shift ;;
  esac
done

export DEBIAN_FRONTEND=noninteractive
export UV_INSTALL_DIR=/usr/local/bin

# Impede que postinst de pacotes tente subir serviços via systemd (não existe).
mkdir -p /usr/sbin
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod +x /usr/sbin/policy-rc.d

echo "› apt update"
apt-get update -qq

echo "› pacotes base"
apt-get install -y -qq --no-install-recommends \
  supervisor ca-certificates curl git unzip xz-utils procps nano less \
  tzdata locales iproute2 net-tools

# locale + fuso
sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen 2>/dev/null || true
locale-gen >/dev/null 2>&1 || true
echo 'LANG=en_US.UTF-8' > /etc/default/locale
ln -sf "/usr/share/zoneinfo/${TZ_APP:-America/Sao_Paulo}" /etc/localtime 2>/dev/null || true

mkdir -p /srv/app /srv/data /srv/logs /etc/vps /etc/supervisor/conf.d

# ---------------------------------------------------------------- runtime
case "$TIPO" in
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
    [ -x /usr/local/bin/uv ] || echo "! uv não instalou — o app pode usar python3 direto"
    ;;
  static)
    echo "› modo estático: nenhum runtime instalado"
    ;;
esac

# ---------------------------------------------------------------- bancos
# Postgres e Redis NÃO rodam aqui dentro. Dentro do proot o initdb aborta com
# "data directory has wrong ownership": o proot emula root (uid 0) e o initdb
# roda como postgres (uid 101), então nunca batem. Eles rodam nativos no
# Termux, compartilhados, com um banco/usuário por projeto — o endereço chega
# pronto em /etc/vps/banco.env (escrito pelo vpsctl).
echo "› bancos: nativos no Termux (DATABASE_URL/REDIS_URL em /etc/vps/banco.env)"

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

cat > /etc/vps/provisionado <<EOF
NOME=$NOME
TIPO=$TIPO
PG=$PG
REDIS=$REDIS
DATA=$(date -Iseconds)
EOF

echo "✔ provisionamento de $NOME concluído"
