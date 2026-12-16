# Architecture

Decision document. Explains *why* the kit is the way it is — useful when
something breaks and when you want to port everything to other hardware.

## 1. Why Termux + proot, and not a native distro

The device runs One UI 8.5: locked bootloader, no OEM Unlocking, active
anti-rollback. There is no way to flash a custom kernel/recovery. A Linux port
for the Snapdragon 8 Gen 3 doesn't exist either (missing display, PMIC, modem,
and GPU drivers).

So Linux runs **in user space on top of Android**: `proot` intercepts syscalls
via `ptrace` and remaps the filesystem. It is not emulation — it's the same CPU,
with interception overhead.

**Consequences that define the project:**

| Consequence | Effect on the design |
|---|---|
| No CAP_SYS_ADMIN | no mount, iptables, tun, dockerd |
| No namespaces/cgroups | one container per app is the only way to isolate |
| No systemd as PID 1 | Supervisor inside the container + watchdog in Termux |
| **Network shared with Android** | ports are **global**: the port allocator is centralized |
| No ports < 1024 | single entry on `:8080`, proxy in front |
| ptrace per syscall | I/O on many files is 1.5–3× slower (builds), serving isn't |
| No swap | memory is the scarce resource; 1 worker per app |

## 2. One container per project

`proot-distro` 5.x (what Termux installs today) stopped being an installer of
"distros" and became an **OCI client**: `proot-distro install debian:12`
downloads the image from Docker Hub, applies the layers, and mounts a local
rootfs. It is used in two ways:

```bash
# 1. distro image + provisioning (the kit installs runtime, database...)
proot-distro install debian:12 --name vps-myapp

# 2. ready-made application image, run as the author intended
proot-distro install n8nio/n8n:latest --name vps-n8n
proot-distro run vps-n8n
```

Layout (per container):

```
$PREFIX/var/lib/proot-distro/containers/<name>/
├── rootfs/          the project's filesystem
└── manifest.json    source image (allows 'reset' to the initial state)
```

Practical consequences:

- **Real isolation of libs and versions** — one app on Python 3.12, another on
  Node 22, no conflict
- **Atomic backup** — the project *is* a container folder
- **Recreate from scratch** — `proot-distro reset vps-<name>` returns to the
  original image
- **Ready-made Docker image** — no `udocker` or daemon needed; the image's
  entrypoint runs directly
- **Cost** — ~600 MB–1 GB of disk per Debian container with runtime; ~40 MB of
  RAM overhead per live app

What still **does not** run: `docker compose`, multiple containers per image,
`systemd`, and anything that depends on real cgroups/namespaces.

If someday you want density instead of isolation, the path is a single
container with N users: less overhead, less isolation. The kit assumes the
choice for isolation.

### Databases: native, not inside the container

Discovered by running it for real: `initdb` **fails inside proot** with

```
FATAL: data directory "/var/lib/postgresql/15/main" has wrong ownership
```

The cause is structural, not a configuration bug: proot emulates root (uid 0)
for files, while `initdb` runs as `postgres` (uid 101). The two ownership views
never match, and Postgres aborts for safety.

That's why **Postgres and Redis run natively in Termux**, outside the container:

| | Before (in the container) | Now (native) |
|---|---|---|
| `initdb` | fails on fake-root | works |
| RAM per app | +~80 MB (1 postgres per app) | 1 postgres total |
| Isolation | separate process | **database + user + password per project** |
| Backup | `pg_dump` inside proot | `pg_dump` directly in Termux |
| Version | one per container | just one (Termux's) |

The trade-off is explicit: you gain functionality and density, you lose the
ability to run different Postgres versions per project. For a personal VPS,
it's the right trade. Anyone who needs another version can spin up a
`postgres:16` container as an *image* (`--imagem` mode) on its own port.

The isolation that matters remains: each project has a `DATABASE_URL` with its
own user and password, and Redis with its own index — one app can't read
another's database without the credential.

### The SELinux domain matters (and almost nobody knows)

Discovered in practice, on the device: **where the process starts from decides
whether Postgres works**. Processes started by `adb shell run-as com.termux`
run in the `runas_app` domain; those started by the Termux app run in
`untrusted_app_27`.

In the `runas_app` domain, `initdb` **hangs forever** at
`selecting default max_connections`: `postgres --check` gets stuck in `read()`
and `initdb` waits on a child that never wakes up (0% CPU, no error, no
timeout). Redis and Caddy don't care — only Postgres needs enough shared
memory/semaphores to hang.

Practical consequence, and it's in `vps-boot.sh`: **the VPS has to be started
by the app**, never by adb or an injected script. To check where you are:

```bash
cat /proc/self/attr/current      # u:r:untrusted_app_27:...  = good
                                 # u:r:runas_app:...         = initdb will hang
```

The automatic boot (`~/.termux/boot/90-vps.sh`) already runs in the right
domain, because Termux:Boot itself executes it.

Two Android details that cost time and are now in the code:

- **There is no writable `/tmp`.** The Postgres socket goes to `$PREFIX/tmp`,
  otherwise it dies with `could not create lock file "/tmp/.s.PGSQL.5432.lock"`.
- **An app in the `stopped` state doesn't receive broadcasts**, not even
  `BOOT_COMPLETED`. A freshly installed Termux:Boot stays like that until it is
  opened once (`dumpsys package com.termux.boot | grep stopped` shows the
  truth).

### Where secrets live

A deploy swaps code; it must not swap configuration. Hence the separation:

| file | owner | changes when |
|---|---|---|
| `~/vps/etc/global.env` | you | you change the VPS configuration (ports, tunnel) |
| `/srv/app.env` (container) | you | you change PORT, DIST_DIR, START_CMD |
| `/srv/secrets.env` (container) | you | you change a key/password; **never** overwritten by deploy |

`start.sh` loads all three in this order. Automated deploy may rewrite the
first block of `app.env`, but **never** `secrets.env` — that's how an AI key
vanished in a deploy and the service started answering 503 with no explanation.

### Why a tunnel, and not port forwarding

It depends on one thing: **does your connection have a real public IPv4?**

```bash
upnpc -l | grep ExternalIPAddress
# 100.64.x – 100.127.x  → CGNAT: port forwarding is impossible
# 200.x / 177.x / ...   → public IP: port forwarding works
```

Behind CGNAT there is an **ISP** NAT between you and the internet: the ONT gets
a private address (`100.64.0.0/10`) and the IP that sites see is shared by
several customers. Opening a port on the router doesn't help, because there is no
port to open on the outside. It's not an Android limitation.

Options, in order of effort:

| option | works behind CGNAT? | note |
|---|---|---|
| Cloudflare Tunnel / Tailscale Funnel | yes | terminate TLS outside; nothing to open |
| direct IPv6 (AAAA) | yes | but mobile/wifi addresses rotate (privacy) and the ONT firewall blocks inbound by default |
| public IPv4 from the ISP | solves it | usually free or cheap; it's "just" asking support |
| buying your own ONT | **doesn't solve it** | CGNAT is on the ISP side, not the equipment |

This also explains why "everyone does port forwarding on a VPS": on a VPS you
*do* have a public IP by definition. On a residential connection today that's
the exception — and that's exactly why tunnels exist.

## 3. Edge: Caddy + Cloudflare + Tailscale

```
browser ──TLS──► Cloudflare ──tunnel──► cloudflared ──HTTP──► Caddy :8080 ──► app :9001
                                                                    ▲
tailnet ────────────────────────────────────────────────────────────┘
```

**Caddy** is the only HTTP listener. It routes by `Host`, applies `encode`, and
does `reverse_proxy` with:

- `flush_interval -1` → SSE and streaming without buffering (essential for agents)
- `read_timeout/write_timeout 20m` → long generations aren't cut off
- `not remote_ip 127.0.0.1/32 ::1/128 100.64.0.0/10` guard → **403** outside localhost/tailnet

**cloudflared** makes an outbound connection: it doesn't open a port on the
router, works behind CGNAT, with TLS at Cloudflare's edge. Two modes:

- **token** (dashboard): ingress managed in the dashboard; zero local files
- **local** (`credentials.json`): ingress in `edge/cloudflared.yml`, generated by
  `vpsctl`; `expose` creates the CNAME on its own

**Tailscale** is the control plane: SSH, databases, dashboards. It does **not**
reach services on `127.0.0.1` — that's why databases stay closed and access is
via `ssh -L`.

### Why the remote_ip guard matters

Caddy listens on `0.0.0.0:8080` (it has to, for the tunnel and the tailnet).
Without the guard, anyone on the same Wi-Fi could access your apps. With it,
only `localhost` and `100.64/10` get through.

## 4. Boot chain

```
Android boot → Termux:Boot → ~/.termux/boot/90-vps.sh
   ├─ termux-wake-lock
   ├─ sshd :8022
   └─ vps-runner.sh (20 s loop)
        ├─ caddy (if EDGE_ENABLED=1)
        ├─ cloudflared (if configured)
        └─ for each app with ENABLED=1
              ├─ code    → proot-distro login vps-<app> -- supervisord -n
              └─ image   → proot-distro run vps-<app>
```

In code projects, Supervisor keeps `postgres`, `redis`, and `app` running (in
that order, by `priority`). In ready-made images, the image's entrypoint is in
charge.

The runner only restarts if the process died more than 45 s ago — it avoids an
infinite restart loop on a broken app.

## 5. Security model

| Layer | Protection |
|---|---|
| Private network | Tailscale (WireGuard), per-account ACL |
| Public network | Cloudflare Tunnel, no open port at home |
| HTTP | Caddy: 403 outside localhost/tailnet |
| Databases | `listen_addresses = 127.0.0.1`, never exposed |
| SSH | ed25519 key, password disabled by default |
| Secrets | `global.env` (600) and `/srv/app.env` inside the container |
| Isolation | 1 container per app (filesystem), no network isolation |

**Honest limits:** there is no KMS, no auditing (auditd), no managed
encryption. Backups contain secrets — treat the remote destination as sensitive
(or use `rclone crypt`).

## 6. Port allocator

`9001+` for apps, `+100` for Postgres, `+200` for Redis. Ports are written to
`apps/<name>/meta.env` and are never reused while the app exists. Since the
network is shared, a collision = the app doesn't start; `vpsctl doctor` detects
it.

## 7. Portability

What is Android-specific is isolated in 3 places:

1. `proot-distro login` (would become `systemd-run`/`docker run`)
2. `vps-runner.sh` (would become systemd or Docker restart policy)
3. `termux-wake-lock` / Termux:Boot (disappear)

`app.env`, `app/start.sh`, the Caddyfile, and the `vpsctl` commands are pure
Linux — a container can even be exported with `proot-distro backup` and restored
on another machine. Migrating to an N100 is swapping those three pieces — not
rewriting the projects.
