#!/usr/bin/env bash
# O Supervisor executa este arquivo. Carrega a configuração e os segredos.
set -euo pipefail
cd /srv/app
set -a
[ -f /srv/app.env ] && . /srv/app.env
[ -f /srv/secrets.env ] && . /srv/secrets.env
[ -f /etc/vps/banco.env ] && . /etc/vps/banco.env
set +a
exec bash -lc "${START_CMD:-sleep infinity}"
