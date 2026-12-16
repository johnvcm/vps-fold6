#!/usr/bin/env bash
# Supervisor runs this file. Loads the configuration and secrets.
set -euo pipefail
cd /srv/app
set -a
[ -f /srv/app.env ] && . /srv/app.env
[ -f /srv/secrets.env ] && . /srv/secrets.env
[ -f /etc/vps/db.env ] && . /etc/vps/db.env
[ -f /etc/vps/banco.env ] && . /etc/vps/banco.env
set +a
exec bash -lc "${START_CMD:-sleep infinity}"
