# Real examples

Ready-made recipes. Each assumes the kit is installed and `vpsctl doctor` is green.

---

## 1. SMA-LAI (Python + FastAPI + SSE)

The most complete case: a Python process that loads a 17 MB CSV and builds an in-memory BM25 index (~1.5–2.5 GB RSS), with streaming responses.

```bash
vpsctl new sma --tipo python --repo https://github.com/you/sma-project.git
```

Adjustments in `vpsctl env sma`:

```bash
PORT=9001
BUILD_CMD=uv sync --extra api
START_CMD=uv run uvicorn sma_lai.api:app --host 127.0.0.1 --port $PORT --proxy-headers --timeout-keep-alive 75
ANTHROPIC_API_KEY=sk-ant-...
SMA_BASE=/srv/data/pedidos_ies_anonimizados.csv.xz
```

Put the dataset (not versioned in git) in place and deploy:

```bash
vpsctl cp sma ~/storage/downloads/pedidos_ies_anonimizados.csv.xz /srv/data/
vpsctl deploy sma
vpsctl logs sma -f
```

> `vpsctl cp` uses `proot-distro copy`: copies from Termux into the container.
> If you ran `termux-setup-storage`, `/sdcard` also shows up inside the container
> (proot-distro mounts that path) — but copying with `vpsctl cp` is more predictable.

Frontend: if the API already serves the static build, nothing else is needed. If you prefer to separate them:

```bash
vpsctl new sma-site --tipo static
# copy web/dist to ~/vps/apps/sma-site/site/
vpsctl expose sma-site sma.example.com
```

Specific cautions:

- **High RSS** — don't use `--workers 2`; the index is duplicated per worker.
- **SSE behind Cloudflare** — send `: ping\n\n` every 10 s in the stream, otherwise the tunnel cuts it at 100 s.
- **Cold start** — the index is built when the process boots (30–60 s). Since the app stays resident, this happens once. If you want zero wait after a restart, serialize the index with `joblib.dump` and load it at startup.

---

## 2. Node API + Postgres

```bash
vpsctl new api --tipo node --repo https://github.com/you/api.git
```

`vpsctl env api`:

```bash
PORT=9002
BUILD_CMD=pnpm install --frozen-lockfile && pnpm build
START_CMD=node dist/index.js
DATABASE_URL=postgresql://api:PASSWORD@127.0.0.1:5432/apidb
SESSION_SECRET=change-me
```

`DATABASE_URL` already exists in `/etc/vps/banco.env` with the right port — `start.sh` loads that file automatically, so you usually don't need to declare it.

Migrations on deploy:

```bash
vpsctl ssh api
# inside the container, once:
cd /srv/app && pnpm prisma migrate deploy
# or create /srv/migrate.sh and run it manually after each deploy
```

Health check and restart:

```bash
vpsctl restart api
vpsctl logs api -f
```

---

## 2b. App with API + SPA on the same origin (the most common pattern)

When the project has a frontend (React/Vite) **and** an API, the simplest approach is **a single process** serving both on the same port. Benefits: no CORS, session cookie works in the browser and the WebView, a single domain.

```bash
vpsctl new myapp --tipo node
```

Structure inside the container:

```
/srv/www/            frontend build (dist)
/srv/app/index.js    server: /api/* + static files with SPA fallback
/srv/app.env         PORT, DIST_DIR, START_CMD
/srv/secrets.env     keys (never in app.env)
```

The server needs to do three things:

1. **`/api/*`** → your API;
2. **existing file** → serve with the right MIME type;
3. **any other route** → return `index.html` (otherwise F5 on an internal route
   gives 404).

Minimal skeleton (Node, no framework):

```js
const server = createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  if (url.pathname.startsWith("/api/")) { /* ... */ return; }
  const file = await serveStatic(url.pathname);   // tries the file
  if (file) return file;
  return serveIndex();                            // SPA fallback
});
server.listen(Number(process.env.PORT), "127.0.0.1");
```

Details that have broken things in practice:

- **Listen on `127.0.0.1`**, not `0.0.0.0`: Caddy/tunnel does the exposing.
- **Explicit MIME** for `.js`, `.css`, `.svg`, `.woff2` — without it the browser
  refuses the module and the page goes blank.
- **Realtime**: SSE (`text/event-stream`) is simpler than WebSocket behind a
  tunnel; send a `: ping` every 25 s so Cloudflare doesn't cut it at ~100 s.
  An SSE response needs `Cache-Control: no-cache, no-transform` and
  `X-Accel-Buffering: no`; an error after 200 becomes an `error` event (see
  `docs/LICOES.md` §1.1 and §6.6).
- **SPA cache**: `index.html`, `sw.js`/`registerSW.js`/`workbox-*`, and the
  manifest **must never** be cached (`no-store`); only hashed `/assets/*` are
  `immutable`. Without that, the deploy doesn't reach the user (see `docs/LICOES.md` §3).
- **Session**: `httpOnly` cookie + `SameSite=Lax`. In the Android app (WebView)
  the cookie persists between openings.
- **Deploy**: `rsync` the `dist/` and the server bundle; restart with
  `vpsctl restart`. Don't rewrite `app.env` (see `docs/AGENTES.md`).

Publish:

```bash
vpsctl expose myapp app.example.com
curl -s https://app.example.com/api/health
```

---

## 3. Static site (no container, no process)

```bash
vpsctl new site --tipo static
rsync -av --delete ./dist/ u0_aXXX@100.x.y.z:~/vps/apps/site/site/
vpsctl expose site site.example.com
```

Zero RAM, zero process. Caddy serves straight from the folder, with `try_files` for the SPA.

Automated build (if you have Node in Termux):

```bash
# in ~/vps/apps/site/app.env
BUILD_CMD=pnpm install && pnpm build && rm -rf site && cp -r dist site
```

Then `vpsctl deploy site`.

---

## 4. Ready-made Docker image (n8n, Gitea, MinIO, Uptime Kuma...)

No `udocker` or daemon needed: `proot-distro` 5 installs the image straight from the registry and the kit runs the **image's own entrypoint**.

```bash
vpsctl new n8n --imagem n8nio/n8n:latest --porta 5678
```

`--porta` is the port the **image** listens on (default is 80). `vpsctl` computes the corresponding port on the host (80 → 2080, 443 → 2443) and points Caddy at it.

Configuration in `~/vps/apps/n8n/app.env`:

```bash
IMAGE_PORT=5678
IMAGE_ARGS=
IMAGE_ENV="N8N_HOST=n8n.example.com N8N_PORT=5678 N8N_PROTOCOL=https"
IMAGE_BINDS="$HOME/vps/apps/n8n/data:/home/node/.n8n"
```

```bash
vpsctl restart n8n
vpsctl logs n8n -f
vpsctl expose n8n n8n.example.com
```

More examples:

```bash
vpsctl new gitea  --imagem gitea/gitea:latest          --porta 3000
vpsctl new minio  --imagem minio/minio:latest          --porta 9000
vpsctl new uptime --imagem louislam/uptime-kuma:1      --porta 3001
vpsctl new pg     --imagem postgres:16                 --porta 5432
vpsctl new redis  --imagem redis:7-alpine              --porta 6379
```

Cautions:

- **Persistence** — without `IMAGE_BINDS`, data lives inside the container and
  disappears on `destroy`. Point a volume at the image's data folder;
  `vpsctl backup` archives `~/vps/apps/<name>/` (including those volumes).
- **Ports** — each image can only use the port it actually exposes; `--porta`
  must match the app's `EXPOSE`/config.
- **No `compose`** — one image = one process. Databases and cache don't need to
  be in the image: **Postgres and Redis already run natively in Termux**, with
  one database/user per project (`--tipo python` without `--sem-db`).

---

## 5. Bot / worker without an HTTP port

```bash
vpsctl new bot --tipo python --sem-db --sem-redis
```

```bash
START_CMD=uv run python -m bot.main
```

Supervisor restarts it on its own. No port, no domain, no Caddy — just the process.

---

## 6. Headless Chromium (Playwright)

Debian 12 installs native ARM64 `chromium` — but **don't** use Playwright's download:

```bash
vpsctl ssh scraper
apt-get update && apt-get install -y chromium fonts-liberation
# in /srv/app.env
PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH=/usr/bin/chromium-browser
```

In code: `chromium.launch({ executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH, args: ['--no-sandbox','--disable-dev-shm-usage','--disable-gpu'] })`.

`--no-sandbox` is mandatory (no user namespace) and `--disable-dev-shm-usage` avoids crashes from a small `/dev/shm`.

---

## Checklist for any new project

1. The app listens on `127.0.0.1:$PORT` (never on `0.0.0.0` without need).
2. All configuration comes from `app.env` — nothing hard-coded.
3. `START_CMD` does not daemonize (`&`), `nohup`, or `systemctl`: Supervisor is already the supervisor.
4. Logs go to stdout/stderr (Supervisor captures them in `/srv/logs/`).
5. One worker/single process — RAM is the scarce resource.
6. Long streams have a heartbeat.
7. `GET /api/health` answers 200 fast, without auth: that's what the OLED dashboard uses
   for status and latency (`vpsctl tela`).
8. Published with `vpsctl expose` (`DOMAIN` in `meta.env`): that's what makes the
   project's requests count on the dashboard, by `Host` in Caddy's log.
9. Runs inside the container, without daemonizing: that's how CPU and memory are counted
   for the project on the dashboard (proot tree `ALIAS=vps-<name>`).
