# For agents: operational contract

This file is for anyone who **automates** the Fold — including another AI
agent. It doesn't repeat the README: it sets the rules that, if violated, break
the server in ways that are hard to diagnose.

## Invariants (do not negotiate)

1. **Everything starts through the Termux app, never via `adb shell run-as`.**
   Processes started by adb stay in the SELinux domain `runas_app`; there,
   Postgres's `initdb` **hangs forever** at `selecting default max_connections`
   (0% CPU, no error, no timeout). To bring everything up:
   ```bash
   bash ~/vps/bin/vps-boot.sh        # from inside Termux
   ```
   Check where you are: `cat /proc/self/attr/current`
   (`untrusted_app_27` = good · `runas_app` = initdb will hang).

2. **Never overwrite the entire `app.env` in a deploy.** The owner's
   configuration (keys, limits) lives in `/srv/secrets.env` (chmod 600) and is
   loaded by `start.sh`. A deploy that rewrites `app.env` wipes the AI key — it
   has already happened. Write only what you manage, or create the file only if
   it doesn't exist.

3. **Databases are native (Termux), not inside the container.** In proot,
   `initdb` aborts with `data directory has wrong ownership` (proot emulates
   root, the process runs as postgres). One database and one user per project.

4. **There is no writable `/tmp`.** The Postgres socket and temporary files go
   to `$PREFIX/tmp`. Scripts must use `mktemp`, never `/tmp/x`.

5. **`app.env` is read with `source`.** A value with spaces requires quotes:
   `START_CMD="python3 /srv/app/app.py"`. Without quotes, bash sets
   `START_CMD=python3` and **executes** the `.py` (`Permission denied`,
   supervisor in a loop with exit 127/2).

6. **`cloudflared` always through the wrapper** (`cf` / `cf_bg` in `vps-lib.sh`):
   `proot -b $PREFIX/etc/resolv.conf:/etc/resolv.conf`, `SSL_CERT_FILE`, and
   `env -u TUNNEL_NAME -u TUNNEL_TOKEN`. Without that: DNS doesn't resolve,
   unknown certificate, or it tries a named tunnel (`Error locating origin cert`).

7. **Do not run two `cloudflared` instances.** The config deliberately doesn't
   declare `metrics:` because an old live instance makes the new one die with
   `bind: address already in use` and the site goes **530**.

8. **`vpsctl destroy` deletes the database and files.** Never in production
   without the owner's explicit order.

## Recipes

### Bring up a new service (with a database)

```bash
vpsctl new <name> --type node|python [--no-db] [--no-redis] [--repo URL]
vpsctl env <name>        # adjust START_CMD/BUILD_CMD
vpsctl deploy <name>
vpsctl doctor            # must end with "all good"
```

### Publish with your own domain (Cloudflare Tunnel, local mode)

```bash
vpsctl edge setup --local      # browser login; creates the named tunnel
vpsctl expose <name> <sub>.<domain>     # creates CNAME + reloads Caddy
```

Prerequisites already done on the Fold: `TUNNEL_NAME` in `~/vps/etc/global.env`
and `~/vps/edge/credentials.json`.

### Publish without a domain (Tailscale Funnel)

```bash
vpsctl edge tailscale          # prints the login link, if needed
vpsctl public <name> [/route]  # https://<host>.ts.net/<route>
vpsctl private <name>
```

Funnel **strips the prefix** before forwarding (`/route/x` arrives as `/x`).
That's why each route points directly to the project's port — routing by path
in Caddy would not work. `--type static` projects get their own Caddy with
`try_files`, on a port of their own, precisely for that reason.

### Temporary publish (no account)

```bash
vpsctl quick <name>     # *.trycloudflare.com URL
vpsctl quick off
```

Random URL, changes on every restart. Good for webhooks/demos, not for a fixed
address.

### Backup

Runs by itself every day (`BACKUP_HOUR`, default 3h) via the watchdog; don't
install cron for that. To check or force it:

```bash
vpsctl backup status
vpsctl backup
```

If you touch important data, run `vpsctl backup` **before** and check with
`vpsctl backup status` (mode, repository, snapshot count) — an empty backup
passes silently.

A snapshot already contains: the full Postgres cluster (`postgres-all.sql.gz`,
including roles and every database), each project's `/srv` (code, `app.env`,
`secrets.env`), each container's `/etc/supervisor` and `/etc/vps`, the edge
configuration and credentials, `~/vps/etc`, `~/vps/bin`, `~/vps/panel`,
`~/vps/docs`, `~/.termux`, `~/.ssh`, `~/.cloudflared`, the Redis RDB and a
`system-info.txt`. If a project keeps data **outside** those paths, add it to
`BACKUP_EXTRA_PATHS` in `~/vps/etc/global.env` (space-separated absolute paths)
and run a backup to confirm it appears in `restic ls latest`.

In restic mode, **never** apply age-based retention on the destination: restic's
`forget --prune` is what prunes. An `rclone delete --min-age` on the repository
destroys the entire backup.

Three restic details on Android that cost time:

- **Exit code 3 is success.** The system denies `xattr` on `/data`, restic
  warns and exits with 3 even when it saves the snapshot. Treating 3 as failure
  makes the backup run twice.
- **There is no `--no-xattrs`** in the Termux build; the flag breaks the command.
- **The password must exist off the device.** `vpsctl backup recovery` publishes
  the recovery copy; without it, a lost device = an unreadable backup.

`vpsctl doctor` flags `✖` when the local backup or the upload to Drive goes more
than 48 h without success. If you change the routine, keep that check: a backup
that stops silently is the same as not existing.

### Make the project show up correctly on the OLED dashboard (`vpsctl panel`)

The dashboard shows projects **by usage** (most requests in the last minute
first, then CPU and memory) and reads that from three places. For your project
to show up properly:

1. **Create it with `vpsctl new` and publish it with `vpsctl expose <name> <domain>`.**
   The dashboard counts requests by `Host` in Caddy's access log
   (`~/vps/logs/caddy-access.log`, JSON). Without `DOMAIN` in `meta.env` there
   is no counting; direct traffic to `127.0.0.1:<port>` is not counted.
2. **Expose `GET /api/health` → 200**, fast, without authentication or heavy
   queries (a `select 1` at most). The dashboard calls it every 2 s (0.5 s
   timeout) to show status and latency; if the route doesn't exist, it falls
   back to a TCP test on the port (without validating what answered).
3. **Run the app inside the container tree** (`start.sh` → Supervisor → proot;
   `meta.env` already carries `ALIAS=vps-<name>`). CPU, memory, and the project's
   process count are summed by the proot tree of that alias. An app that
   daemonizes with `setsid`/`nohup` outside the container drops out of the count.

You don't need to instrument the app to count requests: Caddy's log already
records every HTTP call. Work outside HTTP (worker, bot) doesn't count toward
requests, but shows up in CPU/memory if it runs in the container.

The collector reads only `NAME`, `TYPE`, `PORT`, `DOMAIN`, `ALIAS`, and
`ENABLED` from `meta.env` (legacy `NOME`/`TIPO` are read as fallback) — never a
password — and changes nothing in the projects.

### Before wrapping up any change

```bash
vpsctl doctor                                   # local
curl -s https://<sub>.<domain>/__vps/health     # edge (from outside the network)
curl -s https://<sub>.<domain>/               # app responding
```

For a new service with a database, also prove the app reads the database
(`vpsctl logs <name>`, a route that does a SELECT) and that the backup runs
(`vpsctl backup`).

## Where everything lives

| path | what it is |
|---|---|
| `~/vps/etc/global.env` | owner configuration (ports, tunnel, limits) |
| `~/vps/edge/` | Caddyfile, `cloudflared.yml`, `credentials.json`, binaries |
| `~/vps/apps/<name>/meta.env` | project state (port, domain, route, database) |
| `~/vps/logs/` | caddy, cloudflared, runner, tailscaled, `<app>.log` |
| `~/vps/state/` | pids, attempt markers |
| `$PREFIX/var/lib/proot-distro/containers/vps-<name>/rootfs` | project filesystem |
| inside the container | `/srv/app` (code), `/srv/app.env`, `/srv/secrets.env`, `/srv/logs` |

## Quick diagnosis by symptom

| symptom | likely cause | where to look |
|---|---|---|
| 502/503 on the domain | app didn't listen or died | `vpsctl logs <app>`, `srv/logs/app.err.log` |
| **530** on the domain | tunnel not connected | `~/vps/logs/cloudflared.log` (metrics/port) |
| 404 on the domain | wrong `DOMAIN`/`CNAME` or Caddy missing the route | `~/vps/edge/Caddyfile`, `vpsctl ls` |
| blank page, asset 200 | wrong build (base path) | `dist/index.html` |
| `initdb` hung | process came from adb (`runas_app`) | `/proc/self/attr/current` |
| `wrong ownership` in initdb | Postgres inside the container | use the native database |
| `could not create lock file "/tmp/..."` | socket in `/tmp` | `unix_socket_directories=$PREFIX/tmp` |
| supervisor looping (exit 127/2) | unquoted `START_CMD` / wrong path | `srv/app.env`, `srv/logs/app.err.log` |
| port forwarding doesn't work | ISP **CGNAT** | `upnpc -l \| grep ExternalIPAddress` (100.64–127.x) |
| phone "vanished" from the network | it slept / switched networks | `vpsctl doctor`, Funnel stays up |

## Limits you can't work around

Without root: no Docker daemon, no `systemd`, no ports < 1024, no
`tun`/`iptables`, no swap, no cgroups. `proot-distro` doesn't nest. One project
= one process.
