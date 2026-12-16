# AGENTS.md

This repository is the **kit that turns a Galaxy Z Fold 6 (Android + Termux)
into a personal server**. If you are an agent automating deploys here, read
`docs/AGENTS.md` before any command: it sets the rules that break the server
silently.

## Golden rules

1. **Start everything through the Termux app, never via `adb shell run-as`.**
   A process born in `runas_app` makes Postgres's `initdb` hang forever.
2. **Never rewrite the entire `app.env` in a deploy.** Keys and passwords go in
   `/srv/secrets.env` (chmod 600); a deploy that swaps `app.env` wipes a secret.
3. **Databases are native in Termux** (one database and one user per project),
   not inside the container.
4. **There is no writable `/tmp`.** Use `mktemp` / `$PREFIX/tmp`.
5. **`app.env` is read with `source`:** a value with spaces requires quotes
   (`START_CMD="python3 /srv/app/app.py"`).
6. **`cloudflared` only through the wrapper** (`cf`/`cf_bg`), and **one tunnel
   only** — two processes give `530`.
7. **`vpsctl destroy` deletes the database and files.** Never without an explicit
   order.
8. **Always listen on `127.0.0.1`.** Caddy/tunnel does the exposing, not the app.

## Publishing a new service

```bash
vpsctl new <name> --type node|python [--repo URL]
vpsctl env <name>                       # START_CMD/BUILD_CMD
vpsctl deploy <name>
vpsctl expose <name> <sub>.<domain>     # Cloudflare Tunnel, valid HTTPS
vpsctl doctor                           # must end with "all good"
```

Without a domain: `vpsctl public <name> /route` (Tailscale Funnel) or
`vpsctl quick <name>` (temporary URL).

Ready-to-copy skeleton: `examples/app-node/` — one process serving `dist/` and
`/api/*` on the same port, no CORS.

## Check the real state before inventing

Don't trust documentation to know what's running — ask the device:

```bash
vpsctl ls          # projects, ports, domains, status, free RAM/disk
vpsctl public     # Funnel URLs
vpsctl doctor      # everything that should be alive
vpsctl backup status
```

Before creating a project, `vpsctl ls` avoids picking a busy port (`new` already
allocates the next free one, but the map helps understand the environment).

## Verify before saying you're done

```bash
vpsctl doctor
curl -s https://<sub>.<domain>/__vps/health      # edge
curl -s https://<sub>.<domain>/                   # app
vpsctl backup status                              # backup routine
```

## Git

- **`main` is what runs on the device.** Don't commit directly to it without need.
- Work on a branch: `feat/…`, `fix/…`, `docs/…`.
- **Conventional Commits**, in English, imperative mood
  (`feat(backup): daily routine…`). The body explains *why*, not *what*.
- Merge with `--no-ff` (the history shows the grouping).
- Tags `vX.Y.Z` mark kit versions that went to the device; see `CHANGELOG.md`.

## Quick map

| path | what it is |
|---|---|
| `install.sh` | installs everything (idempotent) |
| `bin/vpsctl` | CLI: new, deploy, expose, backup, doctor |
| `bin/vps-lib.sh` | state, ports, databases, Caddy, tunnel, backup |
| `bin/vps-runner.sh` | watchdog (services + daily backup) |
| `bin/vps-boot.sh` | startup order after reboot |
| `etc/provision-project.sh` | runs inside the container |
| `docs/AGENTS.md` | **operational contract (read first)** |
| `docs/ARCHITECTURE.md` | why proot, CGNAT, SELinux, tunnel |
| `docs/EXAMPLES.md` | recipes by project type |
| `docs/LESSONS.md` | deployment lessons learned (cache/SW, Google login, SSE, AI agent) |
| `examples/app-node/` | API + SPA skeleton on one port |
| `bin/vps-panel.py` · `bin/vps-panel.html` | local OLED dashboard (`vpsctl panel`): collector + page |
