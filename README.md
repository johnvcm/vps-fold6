# VPS on a Galaxy Z Fold 6

[![License: MIT](https://img.shields.io/badge/license-MIT-2ea44f.svg)](LICENSE)
[![Contributions welcome](https://img.shields.io/badge/contributions-welcome-4a2f63.svg)](CONTRIBUTING.md)
![Termux + Android](https://img.shields.io/badge/Termux-Android-ffb454.svg)

Personal Linux server running 24/7 on an Android phone **without root**, with per-project isolation (one container per app), public HTTPS and SSH from anywhere. Runs both **your code** and **ready-made Docker images** (n8n, Gitea, MinIO, Uptime Kuma...).

```
Internet
 ├─ Tailscale (VPN)          → SSH, databases, internal dashboards
 └─ Cloudflare Tunnel        → public sites and APIs with HTTPS
        │
   [ Termux · Android 16 ]   wake-lock · sshd :8022 · watchdog
        │
        ├─ Caddy :8080       routes by Host, serves /__vps/health
        ├─ cloudflared       outbound tunnel (no port opened on the router)
        │
        ├─ postgres :5432 + redis :6379   native in Termux (1 database per project)
        │
        ├─ vps-myapp/    Debian 12 + Python 3.12 + Supervisor
        ├─ vps-api/      Debian 12 + Node 22 + Supervisor
        ├─ vps-n8n/      Docker image n8nio/n8n (the image's own entrypoint)
        └─ vps-site/     static, served by Caddy
```

> **Open source project (MIT).** Issues and PRs are welcome — see
> [`CONTRIBUTING.md`](CONTRIBUTING.md). The kit changes your phone's boot and
> SSH: read the documentation first and use it at your own risk (no warranty).

---

> **Automating with an AI agent?** Read `docs/AGENTS.md` first. It pins down
> the rules that silently break the server (starting through the app, secrets,
> quotes in `app.env`, tunnel) and provides diagnostics by symptom.

## What it is and what it isn't

| Works well | Doesn't work |
|---|---|
| Node, Python, Go, Rust, PHP, Java (ARM64) | Docker Engine daemon / `docker compose` |
| **Docker/OCI images** (1 service per image) | multi-container stacks (compose) |
| Postgres, Redis (native), MySQL, SQLite, MinIO | systemd, `systemctl` |
| APIs, sites, bots, webhooks, crons, jobs | `iptables`, WireGuard/OpenVPN server, `ping` |
| Playwright/Chromium, ffmpeg, ImageMagick | Kubernetes, Elasticsearch, Kafka |
| 3–5 complete projects in parallel | ports < 1024 (the proxy handles it) |

**Rule of thumb:** anything that is `code + database` runs — and so does any **single-service Docker image**. What depends on *container orchestration* or *kernel features* doesn't run.

---

## Before you start: prepare Android (5 min)

Without this, Android kills the server within a few hours. Do it in order.

| Where | What to do |
|---|---|
| Settings → About phone → Software information | tap **7×** on "Build number" |
| Settings → Developer options | enable **"Disable child process restrictions"** |
| Settings → Battery → Battery protection | select **Maximum** (caps at 80%) |
| Settings → Battery → Background usage limits | **disable** "Put unused apps to sleep" |
| Settings → Apps → Termux → Battery | check **Unrestricted** |
| Settings → Display | turn off Always On Display |
| **Termux:Boot** app | **open once** (without this Android doesn't send the boot broadcast) |

After installing Termux, open it and run:

```bash
termux-wake-lock        # prevents the CPU from sleeping
```

> If the phone has a PIN, after each reboot Android requires an unlock before releasing storage. The cover screen handles that in 2 seconds.

---

## Part 1 — Termux (5 min)

Download **from the official GitHub**, never from the Play Store (the store version is abandoned):

1. https://github.com/termux/termux-app/releases → `termux-app_v0.118.x+github-debug_arm64-v8a.apk`
2. https://github.com/termux/termux-boot/releases → `termux-boot-app_v0.8.x.apk`

Install both and **open Termux:Boot once** (it only registers boot permission when opened).

Optional, for private access from anywhere:

3. **Tailscale** from the Play Store → sign in to your account → enable the VPN → in Android settings, enable **Always-on VPN**.

---

## Part 2 — install the kit (5–10 min)

Get the `vps-fold6/` folder onto the phone. Three ways:

```bash
# A) Google Drive (easiest)
#    upload the folder, install Drive on the phone, download to Downloads
termux-setup-storage
cp -r ~/storage/downloads/vps-fold6 ~/

# B) via git (if the kit is in a repository)
pkg install -y git && git clone https://github.com/youruser/vps-fold6.git ~/vps-fold6

# C) via adb, from the computer (with USB debugging enabled)
adb push vps-fold6 /sdcard/Download/
```

Install:

```bash
cd ~/vps-fold6
bash install.sh
```

The installer is **idempotent** (you can run it again without breaking anything). It:

- installs `proot-distro`, `openssh`, `curl`, `git`
- copies everything to `~/vps`
- downloads `caddy` and `cloudflared` (static ARM64 binaries)
- sets up SSH on port **8022** and asks for your public key
- registers automatic boot in `~/.termux/boot/90-vps.sh`
- starts the watchdog

At the end it prints the local IP and the machine's public key.

---

## Part 3 — validate

```bash
vpsctl doctor
```

All green = ready. Every ✖ comes with a suggested fix right below.

```bash
vpsctl ls          # no projects yet
vpsctl edge        # caddy up, tunnel "not configured" (normal)
```

---

## Part 4 — first project

### Python

```bash
vpsctl new myapp --type python --repo https://github.com/youruser/myapp.git
```

This downloads the `debian:12` image and creates an isolated container named `vps-myapp`
(in `$PREFIX/var/lib/proot-distro/containers/vps-myapp/`), with:

- Python 3.12 + `uv`
- Postgres and Redis **native in Termux** (shared), with a database and user
  exclusive to the project: `DATABASE_URL` and `REDIS_URL` arrive ready in
  `/etc/vps/db.env`. They stay outside the container because inside proot
  `initdb` aborts (`data directory has wrong ownership`) — and that way each app
  costs ~80 MB less RAM.
- Supervisor managing the app (the databases run natively in Termux)

**How long it takes:** the first time takes **20–40 min** — almost all of it is `apt` inside
proot, which is slow on a phone. Run it with the screen on and the charger connected. From the
second time on (cached image) it takes ~20 s.

Without `--repo`, the project is born **already responding**: a minimal `app.py` (or `index.js`),
stdlib only, returns `{"ok": true}` on the project port. `vpsctl
doctor` shows `✔ <name>: port 9001 listening` and you have something up before writing the
first line. Then just replace the file and run `vpsctl deploy`.

Adjust what the app needs:

```bash
vpsctl env myapp    # edits /srv/app.env: BUILD_CMD, START_CMD, variables
vpsctl deploy myapp # runs build and restarts
vpsctl logs myapp -f
```

### Node

```bash
vpsctl new api --type node --repo https://github.com/youruser/api.git
vpsctl env api       # confirm START_CMD (default: node dist/index.js)
vpsctl deploy api
```

> **Careful when editing `/srv/app.env`:** values with spaces **need quotes** —
> `START_CMD="python3 /srv/app/app.py"`. Without quotes, bash reading the
> file understands `START_CMD=python3` and tries to *run* `/srv/app/app.py`
> (`Permission denied` error and Supervisor restarting in a loop). `vpsctl new`
> already writes them quoted; only mind this if editing by hand.

### Ready-made Docker image (no code adaptations)

Any **single-service** image runs straight from Docker Hub / GHCR:

```bash
vpsctl new n8n  --image n8nio/n8n:latest --port 5678
vpsctl new gitea --image gitea/gitea:latest --port 3000
vpsctl new minio --image minio/minio:latest  --port 9000
```

Here the container runs the **image's own entrypoint**; you don't install
anything inside it. Configuration lives in `~/vps/apps/<name>/app.env`:

```bash
vpsctl env n8n
#   IMAGE_PORT=5678
#   IMAGE_ARGS=
#   IMAGE_ENV="N8N_HOST=n8n.example.com N8N_PORT=5678"
#   IMAGE_BINDS="$HOME/vps/apps/n8n/data:/home/node/.n8n"
vpsctl restart n8n
```

> Images that listen on privileged ports are redirected by proot
> (`80 → 2080`, `443 → 2443`, `22 → 2022`). `vpsctl` computes the host
> port by itself — `expose` points to it.

### Static (no container, no process)

```bash
vpsctl new site --type static
rsync -av ./dist/ u0_aXXX@IP:~/vps/apps/site/site/
```

### No database

```bash
vpsctl new bot --type python --no-db --no-redis
```

---

## Part 5 — publish

### Private access (Tailscale) — always works

The same Tailscale that publishes the projects also gives you private access to the machine:

```bash
ssh -p 8022 u0_aXXX@100.x.y.z        # Tailscale IP in the dashboard (or fold6.<tailnet>.ts.net)
```

Databases and internal ports don't listen outside `127.0.0.1` — access them through an SSH tunnel:

```bash
ssh -p 8022 -L 5433:127.0.0.1:5432 u0_aXXX@100.x.y.z
# now localhost:5433 on your laptop is the phone's Postgres
```

### Public **with no account at all** (Cloudflare quick tunnel)

```bash
vpsctl quick myapp      # opens a tunnel and prints the URL
vpsctl quick            # shows the current URL
vpsctl quick off        # shuts it down
```

Zero account, zero domain, valid HTTPS. **The URL is random and changes on every
restart** of the tunnel — good for webhooks, a demo for someone to see right now, integration
testing. Not suitable as a fixed address: a webhook registered with a third party
breaks when the URL changes.

> Hidden gotcha: `cloudflared` reads the `TUNNEL_NAME` environment variable
> (which the kit uses for the named tunnel) and, if it is defined, tries to create a
> *named* tunnel and fails with `Error locating origin cert`. The kit already isolates this
> with `env -u TUNNEL_NAME -u TUNNEL_TOKEN`.

### Public **without a domain** (Tailscale Funnel) — recommended if you don't have a domain

Needs a free Tailscale account, nothing more.

```bash
vpsctl edge tailscale          # starts tailscaled and prints the login link
# open the link in a browser and sign in (creates the account on the spot, no card)

vpsctl public myapp /myapp    # publishes https://<host>.ts.net/myapp
vpsctl public api /api
vpsctl public                 # lists the URLs
vpsctl private myapp           # takes it offline
```

The first time, Tailscale asks to **enable Funnel on the tailnet** — the command
itself prints the link (`login.tailscale.com/f/funnel?node=...`). One click.

What you gain: a **fixed** URL (`https://fold6.your-id.ts.net/myapp`), valid HTTPS,
accessible from anywhere. What you **don't** gain: a subdomain per project —
so each app lives under a path.

**The prefix is stripped.** `https://host/myapp/anything` reaches the app as
`/anything`. That's Funnel behavior and it's what you want (the framework
still thinks it's at the root). The consequence is that each project needs
its own port — which is already true for `--type node|python|--image`, and for
`--type static` the kit starts a dedicated Caddy with `try_files` (SPA fallback) bound to
`127.0.0.1` on its own port.

Under the hood, what the kit solved to make this work on Android (and which nobody
documents):

| Problem | Solution |
|---|---|
| no `/dev/net/tun` without root | `tailscaled --tun=userspace-networking` |
| Go binary can't find `/etc/resolv.conf` (it doesn't exist) | `proot -b $PREFIX/etc/resolv.conf:/etc/resolv.conf` |
| Let's Encrypt cert failed (`x509: unknown authority`) | `SSL_CERT_FILE=$PREFIX/etc/tls/cert.pem` |
| TLS broken with `no TailscaleVarRoot` | `--statedir=$HOME/.ts` (that's where ACME stores the cert) |
| Funnel CLI hangs if Funnel isn't enabled | `timeout` + enable link in the message |

### Public with your own domain (Cloudflare Tunnel) — 2 modes

If one day you want `myapp.example.com` (a subdomain per app, no Funnel bandwidth
limit), the kit is ready — all you need is a domain on Cloudflare.

> Validated on the phone: local mode (`vpsctl edge setup --local`) works end
> to end — login, `tunnel create`, `route dns` and the tunnel running 24/7.
> Two gotchas that cost time: every `cloudflared` must go through the
> `cf` wrapper (resolv.conf via `proot -b`, `SSL_CERT_FILE`, `env -u TUNNEL_NAME`)
> and the config **must not** declare `metrics:` — if an old instance is still
> alive, the new one dies with `bind: address already in use` and the site stays on 530.

**Token mode (recommended, simpler)**

1. `dash.cloudflare.com` → Zero Trust → Networks → Tunnels → **Create a tunnel** → Cloudflared
2. Copy the token from the displayed command
3. Paste into `~/vps/etc/global.env`: `TUNNEL_TOKEN=...`
4. `vpsctl edge setup`
5. In the tunnel dashboard, add a **Public hostname**: `app.example.com` → `http://127.0.0.1:8080`

**Local mode (automates DNS)**

```bash
vpsctl edge setup --local      # opens Cloudflare login
vpsctl expose myapp myapp.example.com
vpsctl expose api api.example.com
```

`expose` creates the CNAME and reloads Caddy. One command per domain.

> Caddy answers **403** for any origin other than `localhost` or the tailnet (`100.64.0.0/10`). That is: even on the same Wi-Fi, nobody reaches `:8080` directly — only through the tunnel or Tailscale.

---

## Part 6 — operation

```bash
vpsctl ls                     # projects, ports, domains, status
vpsctl up|down|restart <app>  # start/stop (persists across boot)
vpsctl logs <app> -f
vpsctl ssh <app>              # shell inside the container
vpsctl edge                   # edge status
vpsctl doctor                 # diagnostics
```

### OLED dashboard on the Fold screen

On the (OLED) screen you can leave the Fold showing server status: clock in
**Brasília time**, battery (charge, temperature, plugged in), CPU with usage
and frequency of the **8 cores**, temperatures (CPU/GPU/memory/battery),
memory, storage, **projects sorted by usage** (requests in the last
minute, CPU and memory for each container, `/api/health` latency), base
services, backup and the server processes using the most memory. The layout
fills the whole screen without scrolling, from the cover screen (with a strip
reserved for the camera cutout) to the unfolded Fold (portrait and landscape).

```bash
vpsctl panel            # starts the collector and opens the dashboard in the Fold browser
vpsctl panel status     # is the collector up? URL and time of the last reading
vpsctl panel stop      # turns it off (the runner no longer starts it on its own)
```

- Local address: `http://127.0.0.1:8080/__vps/panel/` (also via the tailnet IP,
  on the same port; LAN is blocked by the `remote_ip` guard). By default it is
  not published to the internet; to check it from outside home, see
  [Public status page](#public-status-page-outside-home) below.
- The page uses pure black (OLED turns pixels off). When you tap **Light up**, it
  enters fullscreen and asks the browser for a *wake lock* so the screen doesn't turn off
  while the dashboard is open. If fullscreen drops (Chrome requires a
  gesture), tap anywhere on the dashboard or the **Fullscreen** button in the
  footer.
- To open it already **with no Chrome bars**, use the Chrome menu →
  *Add to Home screen*: the dashboard has a PWA manifest (`display: fullscreen`)
  and icons generated by the collector in `~/vps/panel/`; the shortcut opens straight into
  fullscreen.
- The collector (`bin/vps-panel.py`) writes `~/vps/panel/stats.json` every 2 s;
  Caddy serves the page and the JSON at `/__vps/panel/` and `/__vps/stats.json`.
  Those paths are blocked (404) on every configured public app domain, since
  the tunnel connects from `127.0.0.1` and the `remote_ip` guard cannot tell it
  apart from a local request; localhost and the tailnet keep access. The public
  status page (`vpsctl panel publish`) has its own authenticated server. The
  layout adapts: 4 columns on the unfolded Fold (portrait or landscape) and 2 columns
  on the cover screen.
- After `vpsctl panel`, the watchdog keeps the collector alive and it comes back along
  with the server after a reboot. To turn it off for good: `vpsctl panel stop`.
- The battery comes from `termux-battery-status` (Termux:API app); without it, the rest
  of the dashboard keeps working.
- **Usage per project:** requests come from the Caddy access log (JSON,
  counted per `Host` in the last minute); CPU and memory come from the processes in
  each container's proot tree; latency comes from `GET /api/health` (falls
  back to TCP if the project doesn't have the route). So publish with
  `vpsctl expose` and expose `/api/health`: the contract for project creators
  is in `docs/AGENTS.md` ("Making the project show up correctly in the OLED dashboard").

#### Keeping the dashboard visible while Termux keeps all 8 cores

Android runs the focused app on the `top-app` cpuset (all 8 cores) and limits
other apps to the `moderate` cpuset (2 cores). Opening the dashboard in the
browser moves focus to the browser, so the server drops to 2 cores while you
look at it. Two local alternatives keep Termux focused:

- **Terminal UI:** `vpsctl panel tui` draws the same dashboard (same
  `stats.json`) inside the Termux terminal, with narrow (cover screen) and
  wide (unfolded) layouts chosen from the terminal size. Keys: `q`/`Ctrl+C`
  quit, `r` refresh. Without a TTY (for example over SSH) it prints a single
  frame; force that with `--once`.
- **Overlay app:** `android/panel-overlay/` is a small WebView APK
  (`net.mntlabs.paneloverlay`) that draws the web dashboard in a non-focusable
  `TYPE_APPLICATION_OVERLAY` window with `FLAG_KEEP_SCREEN_ON`, so touches fall
  through to Termux and it stays the focused app. It dismisses the page's
  tap-to-start intro and fullscreen button and provides a wake-lock shim. A
  foreground notification has a **Stop panel** action. See
  [`android/panel-overlay/README.md`](android/panel-overlay/README.md).

  Build on a computer with the Android SDK and copy the APK to the Fold:

  ```bash
  android/panel-overlay/build.sh
  scp -P 8022 android/panel-overlay/dist/panel-overlay.apk u0@fold:~/vps/panel/panel-overlay.apk
  ```

  Then on the Fold, from Termux:

  ```bash
  vpsctl panel overlay install   # opens the installer
  vpsctl panel overlay start
  vpsctl panel overlay status    # or stop
  ```

  The first install and the **display over other apps** permission need touch
  on the device (or `adb install` + `adb shell appops set ...`).

  The Android status bar is a system window above app overlays, so it remains
  visible over the dashboard. To hide the system bars whenever Termux is the
  focused app (also benefits the TUI), run once over adb:

  ```bash
  adb shell settings put global policy_control immersive.full=com.termux
  # revert: adb shell settings delete global policy_control
  ```

  It persists across reboots and does not affect other focused apps; swiping
  from the screen edge reveals the bars temporarily.

#### Public status page (outside home)

To check the server from anywhere, publish the same dashboard on a tunnel
hostname protected by a single **access code**:

```bash
vpsctl panel publish vps-fold.example.com   # code + DNS CNAME + tunnel route
vpsctl panel access                             # shows the URL and the code again
vpsctl panel publish vps-fold.example.com --new-code   # rotates the code
vpsctl panel publish off                       # disables the public hostname
```

- The public address is `https://<domain>/` and shows a login page that asks
  only for the **access code** (24 characters, generated on the phone and
  saved in `~/vps/etc/panel.code`, chmod 600).
- After the correct code, the browser gets an HttpOnly cookie whose value is
  an HMAC derived from the code — not the code itself — valid for a sliding
  180 days: every time the dashboard opens, the expiry moves 180 days forward,
  so you only type the code again on a new browser/device, after clearing
  cookies, or after rotating the code (or using `--new-code`). Wrong
  attempts are limited to 8 per 10 minutes per IP. Log out at
  `https://<domain>/__vps/logout`. The form uses `autocomplete="current-password"`
  (with a hidden username `fold`), so browser/password-manager autofill saves
  and fills the code if a browser clears cookies. Login attempts and dashboard
  opens are logged (event + IP, never the code) in `~/vps/logs/panel-auth.log`.
- The auth server is part of the collector (`bin/vps-panel.py`) and listens
  only on `127.0.0.1:8081` (`PANEL_PORT`); only the Cloudflare Tunnel exposes it
  (`PANEL_DOMAIN` in `global.env`). LAN devices still get 403.
- The code lives only in `~/vps/etc/panel.code` (0600), never in `global.env`
  or the repository.

#### Backward compatibility (Portuguese CLI and legacy layout)

The kit used to be written in Portuguese; the English names are now canonical,
but the old commands, flags and on-disk names keep working:

- **Commands and flags:** `vpsctl publico`, `privado`, `rapido`, `tela`
  (`tela abrir|parar|publicar|acesso`), `backup agora|ver|senha`, and the flags
  `--tipo`, `--imagem`, `--porta`, `--sem-db`, `--sem-redis`, `--novo-codigo`,
  `--codigo`, `--nao-abrir` are accepted as aliases of the English ones.
- **Old URLs:** `/__vps/tela/` is kept as an alias of `/__vps/panel/` (and the
  permissive `GET /` redirect points to the canonical path), so existing
  home-screen shortcuts and bookmarks keep working.
- **Automatic migration:** `vpsctl doctor` (and the boot/panel startup) migrates
  in place, idempotently: `meta.env` keys (`NOME`→`NAME`, `TIPO`→`TYPE`,
  `CRIADO`→`CREATED`, `IMAGEM`→`IMAGE`, `TIPO=imagem`→`TYPE=image`),
  `global.env` keys (`BACKUP_HORA`→`BACKUP_HOUR`, `BACKUP_DIAS`→`BACKUP_DAYS`,
  `TELA_DOMAIN`→`PANEL_DOMAIN`, `TELA_PORT`→`PANEL_PORT`), state files
  (`tela.pid`→`panel.pid`, `tela.ativo`→`panel.enabled`, `backup.ultimo`→
  `backup.last`, `backup.ok.remoto`→`backup.ok.remote`), the panel directory
  (`~/vps/tela`→`~/vps/panel`), the access code (`tela.code`→`panel.code`) and
  the auth log. The old readers of those keys still work for restored backups.
- **Inside containers:** `/etc/vps/db.env` is canonical; a legacy symlink
  `/etc/vps/banco.env -> db.env` is kept, and new scaffolds source both.
- **Backups:** new backups use `secrets/`, `secrets.tgz` and `RESTORE.txt`;
  older backups produced before the rename still contain `segredos/`,
  `segredos.tgz` and `COMO-RESTAURAR.txt` — restore them manually using the
  same contents.
- `bin/vps-tela.py` remains as a thin wrapper that execs `bin/vps-panel.py`.

### Secrets

API keys and passwords **don't** go in `global.env` or `app.env` (a deploy can
rewrite `app.env`). They live in a file of their own, inside the container:

```bash
# inside the container (vpsctl ssh <app>)
cat > /srv/secrets.env <<'EOF'
ANTHROPIC_API_KEY="..."
SMTP_PASSWORD="..."
EOF
chmod 600 /srv/secrets.env
```

And the project's `start.sh` must load it:

```bash
[ -f /srv/app.env ] && . /srv/app.env
[ -f /srv/secrets.env ] && . /srv/secrets.env
[ -f /etc/vps/db.env ] && . /etc/vps/db.env
```

`vpsctl backup` includes the container's `/srv`, so `secrets.env` goes into the
backup — keep it with the same care as everything else.

### Backup (daily, deduplicated)

The watchdog makes **one snapshot per day** at the configured time, without `cron` (which
dies with the app on Android).

```bash
vpsctl backup init       # once: creates password and repository
vpsctl backup            # snapshot now
vpsctl backup status     # mode, repository, snapshots, retention
vpsctl backup recovery      # shows the password and publishes the recovery copy
vpsctl backup drive      # step-by-step to authorize Google Drive
```

Two modes, chosen by `RESTIC_REPOSITORY` in `~/vps/etc/global.env`:

| mode | how it works | when to use |
|---|---|---|
| **restic** (recommended) | **deduplicated, incremental** snapshots, client-side encrypted, with a retention policy | many projects; want 15 GB to last months |
| `.tgz` | one full file per day | no restic installed; want a simple file to copy |

```bash
# restic
RESTIC_REPOSITORY=rclone:gdrive:backups/fold6
RESTIC_KEEP_DAILY=7
RESTIC_KEEP_WEEKLY=4
RESTIC_KEEP_MONTHLY=6

# .tgz
BACKUP_DAYS=14
RCLONE_REMOTE=gdrive:backups/fold6
```

**Why restic:** the same data block is written once. Measured on the Fold:
two complete snapshots of the same content took **1.75 MiB and 1.81 MiB** —
a 59 KB difference. In `.tgz` mode it would be 1.7 MB per day, forever.

What goes into each snapshot:

| item | what it is |
|---|---|
| `*.sql.gz` | `pg_dump` of each project with Postgres |
| `postgres-all.sql.gz` | full `pg_dumpall`: roles, grants and **every** database |
| `redis-dump.rdb` | Redis RDB saved before the snapshot |
| `/srv` of each container | code, `dist`, `app.env`, `secrets.env` (without `node_modules`/`.venv`/`.git`) |
| `/etc/supervisor` + `/etc/vps` | Supervisor config and the container's `banco.env` |
| `global.env`, `Caddyfile`, `cloudflared.yml`, `tunnel-id` | edge configuration |
| `etc/`, `bin/`, `panel/`, `docs/` | kit config/scripts, panel/TUI assets and docs |
| `.termux/`, `.ssh/`, `.cloudflared/` | boot scripts, SSH keys/config and tunnel credentials |
| `secrets/` | tunnel `cert.pem`, tailscaled state, SSH keys, `credentials.json` |
| `system-info.txt` | Android/Termux versions and installed packages |
| `BACKUP_EXTRA_PATHS` | any extra absolute paths configured in `global.env` |

`BACKUP_EXTRA_PATHS` exists for data that lives outside the kit's default
tree — for example local voice models (`~/voz`) or deploy staging dirs
(`~/deploy-*`). It is space-separated and ignores missing paths:

```bash
BACKUP_EXTRA_PATHS="/data/data/com.termux/files/home/voz /data/data/com.termux/files/home/deploy-duofin"
```

**The repository password** lives in `~/vps/etc/restic.pass`. Without it the snapshots
are **unrecoverable** — and if it only exists on the phone, the phone dying takes
the backup with it. So:

```bash
vpsctl backup recovery
```

It shows the password in the terminal **and publishes a recovery copy** to
`BACKUP_RECOVERY_REMOTE` (default `gdrive:backups/fold6-recovery`), with
`restic.pass` and a `RESTORE.txt`. `backup init` already does this
automatically when the variable is set.

> **What this copy protects against and what it doesn't.** With the password sitting next to the
> data, anyone with access to your Drive account can open the snapshots.
> It still protects against Google, against a single leaked file and
> against the phone being stolen — but **not** against a compromised Drive
> account. The recovery directory is separate precisely so it can be
> moved to another provider later. Also keep the password in your password
> manager: two copies, two independent failures.
>
> The snapshot's `secrets/` contains tunnel, tailnet and SSH credentials:
> keep the destination private.

**Google Drive, once:**

```bash
pkg install rclone
rclone config          # name: gdrive · type: drive · authorize in the browser
rclone lsd gdrive:     # must list your folders
```

To avoid depending on rclone's shared `client_id` (rate-limited starting
Apr/2027), create your own: Google Cloud → project → enable Drive API → OAuth client
type "Desktop" → **Publish app** (without that the token expires in 7 days). It's free.

**Restore:**

```bash
restic snapshots                                  # choose the snapshot
restic restore latest --target /tmp/restore       # everything
restic dump latest '.../myapp.sql.gz' | gunzip | psql -h 127.0.0.1 -U myapp myappdb
```

`vpsctl doctor` flags `✖` if the last snapshot is older than 48 h.

---

## Where it usually breaks

| Symptom | Cause | Fix |
|---|---|---|
| `vpsctl doctor`: watchdog ✖ | Termux slept/was killed | run `bash install.sh`; check "Unrestricted" and the phantom killer |
| App crashes on its own after hours | Android killed child processes | enable "Disable child process restrictions" |
| Everything dies after reboot | Termux:Boot **was never opened** (`stopped=true`) | tap the Termux:Boot icon once; check with `dumpsys package com.termux.boot \| grep stopped` |
| `initdb` hangs on "selecting default max_connections" | process started by `adb shell run-as` stays in `runas_app` | run the VPS from inside the app: `bash ~/vps/bin/vps-boot.sh` |
| `could not create lock file "/tmp/.s.PGSQL.5432.lock"` | Android has no writable `/tmp` | `unix_socket_directories` must be `$PREFIX/tmp` (the kit already does this) |
| `caddy` doesn't execute | corrupted download | run `bash install.sh` again (downloads only what's missing) |
| `curl: cannot locate symbol SSL_set_quic_tls_early_data_enabled` | partial Termux upgrade (new libcurl, old openssl) | `apt update && apt full-upgrade -y` (`install.sh` already tries) |
| `pkg: No mirror or mirror group selected` | missing `chosen_mirrors` symlink | `termux-change-repo` (`install.sh` recreates it on its own) |
| `proot-distro install` fails | network, space or image with a zstd layer | `df -h ~`; try another tag (the parser doesn't read zstd) |
| `proot-distro` lacks `ps`/`copy` | version 4.x (old layout) | `pkg upgrade proot-distro` (the kit requires 5.x) |
| Docker image starts and dies | missing `IMAGE_ENV`/volume | `vpsctl logs <app>`; adjust `vpsctl env <app>` |
| App "up" but 502 on the domain | wrong port in `START_CMD` | `vpsctl env <app>`; the port is `$PORT` |
| Supervisor in a loop, `app.py: Permission denied` | `START_CMD` without quotes in `app.env` | use `START_CMD="python3 /srv/app/app.py"` (quotes!) |
| SSE/webhook cuts off at ~100 s | Cloudflare timeout | send a heartbeat (`: ping` every 10 s) in the stream |
| `pg_dump` fails in backup | project stopped | `vpsctl up <app>` before the backup |
| Everything slow and hot | sustained load | that's phone thermals: spread the load out, or migrate to an N100 |
| Port forwarding doesn't work even with the right rule | carrier **CGNAT** (WAN with IP `100.64–127.x`) | there's nothing to configure: use a tunnel (Tailscale/Cloudflare) or ask the carrier for public IPv4 |

---

## Limits (so you aren't disappointed)

- **Usable RAM:** ~7 GB (Android eats 3–4 of the 12). 4–5 complete projects fit; 8 is the limit before the OOM killer.
- **Disk:** ~450 GB free; each Debian container takes ~600 MB–1 GB; Docker images vary (100 MB–1 GB).
- **Sustained CPU:** 5–8 W; throttling under long loads (compiling, transcoding). Web requests are bursty and don't bother it.
- **Realistic uptime:** 95–99%. Samsung update = reboot + PIN.
- **No swap.** Memory is the scarce resource: prefer 1 worker per app.

**When to migrate:** if you need `docker compose`, `systemd`, or 99.9% uptime. The kit is portable: the same `app.env` files and commands come up on an N100 mini PC by swapping `proot-distro` for `systemd --user` or Docker.

---

## 24/7 power and other backends

A phone as a server dies from **battery/thermals**, not CPU. The minimum:

- **Battery protection → Maximum (80%)** (already listed above) and the device on a
  passive heatsink, away from the sun.
- Optional: **charge bypass** (`settings put system pass_through 1` via
  Shizuku) keeps the battery parked at ~45% and the board powered by the charger
  — requires a **USB-C PD with PPS** charger.
- `vpsctl doctor` shows temperature and warns above 42 °C.

And the backend? The kit's default is `proot-distro` 5 because it uses **all 8 cores**,
runs **Docker images** (via OCI, without a daemon) and is what Termux ships ready.
The alternatives have concrete trade-offs — ARM64 UML runs `dockerd`, but it is
**uniprocessor**, ~12× slower on syscalls and an out-of-tree kernel that isn't
maintained; root via exploit is **per boot** and has no profile for the SM-F956B.
The numbers and sources are in [`docs/HARDWARE.md`](docs/HARDWARE.md).

---

## Structure

```
~/vps/                        (your state: easy to copy/backup)
├── bin/            vpsctl, vps-runner.sh, vps-lib.sh
├── etc/            global.env, provision-project.sh, termux-boot-90-vps.sh
├── edge/           Caddyfile, cloudflared.yml, bin/{caddy,cloudflared}
├── apps/<name>/    meta.env (ports, domain, status) + app.env (static/image)
├── logs/           runner, caddy, cloudflared, <app>
├── state/          pids, attempts
├── backups/
└── docs/

$PREFIX/var/lib/proot-distro/containers/<vps-name>/
├── rootfs/         the project's "disk"
└── manifest.json   source image (allows reset)

~/vps/apps/<name>/site/       static files (served directly by Caddy)
```

Additional documentation: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) · [`docs/EXAMPLES.md`](docs/EXAMPLES.md) · [`docs/LESSONS.md`](docs/LESSONS.md) · [`docs/HARDWARE.md`](docs/HARDWARE.md)

---

## Contributing

Contributions are welcome: documentation fixes, new recipes in
`docs/EXAMPLES.md`, script bug fixes and improvements to the kit or the OLED dashboard.
Read [`CONTRIBUTING.md`](CONTRIBUTING.md) before opening a PR (commit style,
how to test on the phone and what to never commit). By participating, you
agree to the [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).

Found a security issue? Follow [`SECURITY.md`](SECURITY.md) instead of
opening a public issue.

## License

[MIT](LICENSE) © 2026 João Victor Monteiro de Macedo.
