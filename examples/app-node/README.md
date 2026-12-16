# Example: API + SPA on a single port

Minimal skeleton (no dependencies) of the pattern that works well behind a tunnel:
one Node process serves the frontend build and the API on the **same origin**.

## Bring it up on the Fold

```bash
vpsctl new myapp --tipo node
```

Then copy these files into the container:

```bash
# from your Mac, to the phone
scp -P 8022 server.js package.json start.sh \
  u0_aXXX@<phone>:/data/data/com.termux/files/home/staging/

# on the phone, into the container
RF=$PREFIX/var/lib/proot-distro/containers/vps-myapp/rootfs
cp ~/staging/server.js ~/staging/package.json "$RF/srv/app/"
cp ~/staging/start.sh "$RF/srv/app/" && chmod +x "$RF/srv/app/start.sh"
```

`/srv/app.env` (`vpsctl new` already creates it; adjust `START_CMD`):

```
PORT="9001"
DIST_DIR="/srv/www"
START_CMD="node /srv/app/server.js"
```

Frontend build (done on the Mac, not on the phone):

```bash
pnpm build                     # generates dist/
rsync -av dist/ u0_aXXX@<phone>:~/staging/dist/
# on the phone: cp -R ~/staging/dist/. "$RF/srv/www/"
```

Publish and verify:

```bash
vpsctl restart myapp
vpsctl expose myapp app.example.com
curl -s https://app.example.com/api/health    # {"ok":true}
```

## What to change

- `server.js`: look for `YOUR API HERE`. The project database already arrives
  ready at `/etc/vps/banco.env` (`DATABASE_URL`), loaded by `start.sh`.
- `start.sh`: leave it as is — it's the file that makes the secrets reach the
  process.
- Secrets never in `app.env`: use `/srv/secrets.env` (see `docs/AGENTES.md`).
