# Changelog

Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) ·
semantic versioning. Each tag `vX.Y.Z` corresponds to a state that ran on
the phone.

## [Unreleased]

### Fixed

- **Scheduled daily backup actually runs:** `vps-runner.sh` called the
  pre-translation names `backup_devido`, `BACKUP_MARCA` and `backup_rodar`,
  which no longer exist after the English refactor. The watchdog therefore
  never triggered the scheduled backup (only manual `vpsctl backup` worked).
  It now calls `backup_due`, writes `BACKUP_MARK` and runs `backup_run`.

### Security

- **Keep the local panel off public domains:** `/__vps/panel*`,
  `/__vps/tela*` and `/__vps/stats.json` now return 404 when the request `Host`
  is a configured public app domain (or `PANEL_DOMAIN`). Cloudflare Tunnel
  connects from `127.0.0.1`, so the `remote_ip` guard alone let public requests
  reach the unauthenticated panel files; localhost/tailnet access is unchanged.
- **Static apps listen on loopback only:** the per-project Caddy generated for
  `--type static` now binds `127.0.0.1:<port>` instead of `:<port>`; Tailscale
  Funnel still reaches it locally, but the port is no longer exposed on LAN.

### Added

- **`vpsctl panel tui`** (`bin/vps-panel-tui.py`): terminal dashboard fed by
  the panel collector's `stats.json`, with narrow/wide layouts and a `--once`
  mode for SSH. Running it inside Termux keeps the app focused on the
  `top-app` cpuset (all 8 cores).
- **`vpsctl panel overlay [status|install|start|stop]`** and
  `android/panel-overlay/`: a minimal WebView APK that draws the web dashboard
  in a non-focusable, keep-screen-on `TYPE_APPLICATION_OVERLAY` window, with a
  foreground notification and a **Stop panel** action. Termux stays focused
  underneath.

## [1.10.0] — 2026-12-16

### Changed

- **Full English translation of the code** (comments, identifiers, log/CLI
  messages, JSON keys and dashboard DOM/CSS/JS), with the canonical English CLI
  names and flags:
  - `vpsctl new --type/--image/--port/--no-db/--no-redis`,
  - `vpsctl public`, `private`, `quick`,
  - `vpsctl panel [open|stop|status|publish <domain> [--new-code] [--code CODE]|off|access]`,
  - `vpsctl backup [now|status|drive|recovery|init]`.
  - `bin/vps-tela.py`/`.html` renamed to `bin/vps-panel.py`/`.html` (the old
    script name remains as a compatibility wrapper); `vps-tela.*` state/log
    files became `panel.*`, `/__vps/panel/` is the canonical page path (legacy
    `/__vps/tela/` still served), `panel.code` replaces `tela.code`, and the
    dashboard JSON keys are English (`clock`, `system`, `battery`, `cpu.cores`,
    `memory`, `storage`, `temperatures`, `services`, `processes`, `backup`).
  - On-disk metadata is English (`meta.env`: `NAME`, `TYPE`, `CREATED`, `IMAGE`); `/etc/vps/db.env` replaces `banco.env` (legacy symlink kept);
    backup artifacts use `secrets/`, `secrets.tgz` and `RESTORE.txt`;
    `global.env` uses `BACKUP_HOUR`, `BACKUP_DAYS`, `PANEL_DOMAIN`, `PANEL_PORT`.

### Added

- **Backward compatibility (backfill) so the Portuguese CLI and older installs
  keep working**:
  - Portuguese commands and flags still accepted: `publico`, `privado`,
    `rapido`, `tela` (`tela abrir|parar|publicar|acesso`), `backup agora|ver|senha`,
    `--tipo`, `--imagem`, `--porta`, `--sem-db`, `--sem-redis`,
    `--novo-codigo`, `--codigo`, `--nao-abrir`.
  - `get_meta` falls back to old Portuguese keys/values (`NOME`, `TIPO=imagem`,
    `CRIADO`, `IMAGEM`); `load_global` still reads old config names.
  - `migrate_legacy_layout()` (run by `vpsctl doctor`, `init`, boot and panel
    start, idempotent) rewrites `meta.env`/`global.env` keys, moves the panel
    directory/code/log and backup state files (`tela.*`→`panel.*`,
    `backup.ultimo`→`backup.last`, `backup.ok.remoto`→`backup.ok.remote`),
    and converts in-container `banco.env` to `db.env` with a compat symlink.
  - README section "Backward compatibility (Portuguese CLI and legacy layout)".

## [1.9.3] — 2026-12-16

### Changed

- Genericized every example that used a real personal project name, dataset,
  package or endpoint (`SMA-LAI`/`sma`, `pedidos_ies_anonimizados`, `eden`,
  Portuguese internal tool names) across README, `docs/EXAMPLES.md`,
  `docs/ARCHITECTURE.md`, `docs/LESSONS.md`, `bin/vpsctl` help and `install.sh`
  messages; they now use neutral names (`myapp`, `search`, `corpus.csv`).
- README public dashboard examples now use `example.com` instead of a
  Portuguese placeholder domain.

## [1.9.2] — 2026-12-16

### Changed

- Public dashboard login form now supports password-manager autofill/save
  (`autocomplete="current-password"` plus a hidden `fold` username) so the
  code is one tap away in browsers that clear cookies.
- Auth events (`login_page`, `login_ok`, `login_fail`, `dashboard_ok`,
  `dashboard_unauth`, `login_blocked`) are logged with IP and user agent, never
  the code, in `~/vps/logs/tela-auth.log` (auto-rotates at 500 KB).

## [1.9.1] — 2026-12-16

### Changed

- Public status dashboard session cookie is now **sliding**: every load of
  `/__vps/tela/` renews the HttpOnly cookie (`Set-Cookie` with the same HMAC,
  Max-Age 180 days), so the access code only needs to be typed on a new
  browser/device, after clearing cookies or after rotating the code.

## [1.9.0] — 2026-12-16

### Added

- **Public status dashboard with code login** (`vpsctl tela publicar <domain>`):
  exposes the OLED dashboard on a tunnel hostname (e.g.
  `vps-fold.example.com`) for checking the server from outside home.
  - Single access code (24 chars, generated on the phone, stored in
    `~/vps/etc/tela.code` 0600; `vpsctl tela acesso` shows URL + code;
    `--novo-codigo` rotates it; `publicar off` disables the hostname).
  - Login page + cookie auth in `bin/vps-tela.py`: constant-time code check,
    HttpOnly/SameSite=Lax/Secure cookie (180 days) whose value is an HMAC of
    the code (rotating the code invalidates sessions), 8 wrong attempts per
    10 minutes per IP, security headers, 401 for `/__vps/stats.json` without
    the cookie.
  - Server listens only on `127.0.0.1:${TELA_PORT:-8081}`; the Cloudflare
    Tunnel maps `TELA_DOMAIN` to it (`gen_tunnel_config`), and `publicar`
    creates the DNS CNAME (`cf tunnel route dns`) and restarts the tunnel.
    Caddy's `remote_ip` guard and LAN blocking are unchanged.
  - `TELA_DOMAIN` / `TELA_PORT` in `etc/global.env.example`; README section
    "Public status page (outside home)".

### Fixed

- **Orphaned `cloudflared` processes on tunnel restart**: the state pid was the
  proot wrapper, so killing it left the real cloudflared alive with the old
  config; every restart leaked another connector (18 were running). New
  `stop_tunnel` kills the wrapper and every cloudflared using the kit config,
  and `start_tunnel` cleans leftovers before starting a single connector.
  `vpsctl tela publicar` also warns when the domain is outside the tunnel's
  Cloudflare zone instead of silently creating `<domain>.<zone>`.

## [1.8.0] — 2026-12-16

### Changed

- **Repository translated to English**: README, docs (architecture, agent
  contract, examples, hardware, lessons learned), AGENTS, CONTRIBUTING,
  SECURITY, CODE_OF_CONDUCT, CHANGELOG, issue/PR templates, code comments,
  CLI help/messages and the OLED dashboard are now in English. Command names
  and flags (`vpsctl new`, `--tipo`, `publico`, `tela`, `backup senha`,
  `segredos/`, `COMO-RESTAURAR.txt` etc.) are unchanged so existing installs
  and scripts keep working. `vpsctl doctor` now ends with "all good".
  Placeholders in examples use `example.com` and `myapp`.

## [1.7.1] — 2026-12-16

### Fixed

- **Security — `remote_ip` guard in Caddy**: `gen_caddyfile` did not generate the
  guard promised by the documentation. Any device on the same Wi-Fi could reach
  `:8080` (path routes, domain Hosts and the `/__vps/tela/` dashboard).
  Now each site (`:8080` and `:8443`) runs inside a `route` with the guard
  first (`127.0.0.1`, `::1`, `100.64.0.0/10` and the Tailscale ULA); everything else
  gets **403**. Validated on the phone: LAN 403, tailnet and public domain 200.
- `install.sh` applies `chmod 600` to `~/vps/etc/global.env` (new or existing).
- `vpsctl edge setup --local` applies `chmod 600` to `credentials.json` and the
  Tailscale state (`$HOME/.ts`) is `700`.

### Changed

- `checagens` workflow pins `actions/checkout` by SHA (v4.2.2) and gained
  `.github/dependabot.yml` (weekly GitHub Actions updates).
- Git history rewritten with `git filter-repo` to replace the personal example
  app's name/domain with `MyApp`/`myapp`/`example.com` in all
  old commits — no real secrets in history (scan of tokens, IPs
  and keys before and after); backup in a bundle outside the repository.

## [1.7.0] — 2026-12-16

### Added

- **Open source preparation**: MIT license, `CONTRIBUTING.md`,
  `SECURITY.md` (threat model and how to report), `CODE_OF_CONDUCT.md`,
  issue and pull request templates, `CODEOWNERS`, `.github/workflows/checks.yml`
  (shell script syntax, Python collector compilation and example without a
  personal domain).
- `.gitignore` covers `global.env`, `app.env`, `secrets.env`, `*.pass`, `.env`,
  `__pycache__/` and local artifacts.
- Backup/restore examples with generic names (`myapp`); cases in
  `docs/LESSONS.md` without a domain or personal project name.

## [1.6.0] — 2026-12-15

### Added

- **Fullscreen in the OLED dashboard**: "Fullscreen" button in the footer and tapping
  anywhere on the dashboard enter fullscreen (the right listener is `click`;
  `pointerdown` doesn't count as a gesture for the Fullscreen API in Chrome Android).
- **Fullscreen shortcut (PWA)**: manifest + 192/512 icons generated by the
  collector (`~/vps/tela/`) with `display: fullscreen` — "Add to Home
  screen" in Chrome opens the dashboard without the address bar. Caddy serves
  `/__vps/tela/*` with `application/manifest+json` on the manifest.
- Cover screen layout now uses the side edges (8 px margin instead of 16 px)
  and larger typography (clock, battery, cores, temperatures,
  projects, system and processes), keeping the fit without scrolling or clipping
  from 360×780 to 412×968 and on the unfolded foldable (673×841 and 841×673).

## [1.5.0] — 2026-12-15

### Added

- **OLED dashboard v2 (`vpsctl tela`)**, redesigned to use the whole screen:
  - clock in **Brasília time** (the phone is on GMT — the clock
    used the wrong time);
  - **usage and frequency of the 8 cores** (read from each core's `cpuidle`, since
    Android's `top` doesn't show per-core) and total usage;
  - **projects sorted by usage**: requests in the last minute (Caddy access
    log in JSON, per `Host`), instantaneous CPU and memory per
    container (proot tree), `GET /api/health` latency (TCP fallback);
  - temperature, memory, storage, backup, base services and server
    processes;
  - fixed-height layout (`100dvh`) without scrolling: cover screen 360×780 to
    412×968 (with a safe strip at the top for the camera cutout) and unfolded
    Fold 673×841 / 841×673, with no clipping or overflow;
  - Android processes (`com.termux*`) out of the list.
- Caddy: `log` on routes and `format json` in the access log — needed to
  count requests per project.
- `docs/AGENTS.md`: project usage contract (publish with
  `vpsctl expose`, expose `GET /api/health` → fast 200, run inside the
  container without daemonizing).

## [1.4.1] — 2026-12-15

### Added

- **OLED dashboard fully self-updates**: besides the data (every 2 s),
  the collector now reports in `stats.json` the identity of the installed page
  (`pagina`: mtime + size of `index.html`). The open tab compares with the version
  it loaded and reloads itself when the HTML changes in a new deploy (with
  `Cache-Control: no-store` on the page so the reload brings the new file).
- **Wake lock survives reload**: the "awake" state is kept in
  `localStorage`; on reload, the dashboard doesn't show the intro again and requests
  the *wake lock* directly (if the browser refuses without a tap, it goes back to the intro
  so the screen doesn't turn off silently). The first tap restores fullscreen and, if the
  lock disappears while the tab is visible, it is requested again (when becoming visible
  again and every 20 s).

## [1.4.0] — 2026-12-15

### Added

- **OLED dashboard (`vpsctl tela`)**: leaves the Fold showing the server stats on
  pure black — clock, battery (charge, temperature, plugged in), CPU with frequency
  of the 4 clusters, temperatures (CPU/GPU/memory/battery), memory,
  storage, services with latency, backup and processes by memory.
  - Collector `bin/vps-tela.py` (Python stdlib) writes `~/vps/tela/stats.json`
    every 2 s; page `bin/vps-tela.html` reads via `/__vps/stats.json`.
  - Caddy routes (`/__vps/tela/` and `/__vps/stats.json`) inside local `:8080`
    (local doesn't go out to the internet).
  - Fullscreen + *wake lock* on tapping "Light up" (screen doesn't turn off).
  - Responsive layout: fits exactly on the unfolded Fold (673×841 and 841×673) and becomes 2
    columns on the cover screen.
  - `vpsctl tela [abrir|parar|status]`; the watchdog raises the collector back and it
    returns after reboot when activated once.

## [1.3.0] — 2026-12-14

### Added

- **`EXTRA_HOSTS`**: exposes the same app on a second tunnel hostname, straight to
  the app port (e.g. `EXTRA_HOSTS="auth.example.com=9004"`). Used for
  Google login in the Android app through the system browser. Apply with
  `vpsctl edge restart` (and create the CNAME for the new host).
- **`docs/LESSONS.md`**: deployment lessons learned distilled from a real app —
  SSE streaming behind the tunnel, Google login (GIS in the browser + OAuth through the
  system browser in the app), SPA/service worker cache, AI agent
  (budget, prompt cache, context, parallel, retry), backup and checklist
  for the next project.

## [1.2.0] — 2026-12-14

### Added

- **Backup recovery copy**: `vpsctl backup senha` publishes the repository password
  and a `COMO-RESTAURAR.txt` to `BACKUP_RECOVERY_REMOTE` (outside the
  repository). `backup init` publishes automatically when the variable is
  set. Without this, a lost phone meant unreadable backups.
- Documentation of the security trade-off (protects against Google/isolated file/stolen
  phone; not against a compromised Drive account).

### Fixed

- `--no-xattrs` doesn't exist in Termux's restic 0.20 (it killed the backup).
- Exit with code 3 (xattr denied on Android) is success, not failure.

## [1.1.0] — 2026-12-14

### Added

- **restic mode** in the daily backup: deduplicated and incremental snapshots,
  client-side encrypted, with 7 daily / 4 weekly / 6 monthly retention
  (`RESTIC_REPOSITORY`, `RESTIC_KEEP_*`). `.tgz` remains available as a
  fallback when restic isn't configured.
- `vpsctl backup init` creates the repository password (`~/vps/etc/restic.pass`,
  0600) and the repository.

### Fixed

- `restic backup` exits with code **3** on Android (xattr denied under `/data`) even
  while saving the snapshot; it was treated as a failure and `.tgz` ran over it.
- Age-based retention (`rclone delete --min-age`) never touches the restic
  repository — it would make the whole backup disappear. restic's `prune` prunes.
- `prune` now runs only on Sundays (rewrites packs, ~1 min).

### Measured

Two complete snapshots of the same content on Drive: **1.754 MiB → 1.813 MiB**
(59 KB difference) for 3.47 MiB of data. In `.tgz` mode it would be 1.7 MB per
day, forever.

## [1.0.0] — 2026-12-13

First version considered stable: the kit installed, published with a domain,
migrated a real app from another provider and is running 24/7 on the Fold.

### Added

- **Automatic daily backup** by the watchdog (no `cron`, which dies on Android):
  one `.tgz` per day with databases (`pg_dump`), projects' `/srv`, edge configs
  and `segredos.tgz` (tunnel, tailnet, SSH) for a complete restore.
- **Upload to Google Drive** via `rclone` (`RCLONE_REMOTE`), with
  `BACKUP_DIAS` retention on both sides.
- **Watchdog in `doctor`**: flags `✖` if the local backup or the upload goes over 48 h
  without success.
- `vpsctl backup [agora|status|drive]`.
- **Tailscale Funnel** (`vpsctl publico/privado`) and a temporary **quick tunnel**
  (`vpsctl rapido`), to publish without a domain.
- `docs/AGENTS.md`: operational contract with invariants, recipes and
  diagnostics by symptom.
- Root `AGENTS.md` and `examples/app-node/` (API + SPA on the same port).
- `vps-boot.sh`: boot order (SSH → databases → tunnel → watchdog).

### Fixed (findings from running it for real)

- `initdb` hung on `selecting default max_connections` when the process came
  from `adb` (SELinux domain `runas_app`).
- `unix_socket_directories` in `/tmp` killed Postgres on Android
  (`could not create lock file`).
- Unquoted `START_CMD` made supervisor execute the `.py` (`exit 127/2`).
- `cloudflared` without `proot -b` (resolv.conf) and without `SSL_CERT_FILE` couldn't
  resolve DNS or trust the certificate.
- `metrics:` in the tunnel config caused `bind: address already in use` → site on
  `530`.
- `env -u TUNNEL_NAME` required, otherwise the binary tried a named tunnel
  (`Error locating origin cert`).
- Funnel strips the path prefix: routing by path in Caddy doesn't work;
  each route points to the project port, and static gets its own Caddy.
- `doctor` with `termux-battery-status` hung outside the app (`timeout`).

### Notes

- Direct access via port forwarding requires public IPv4; on CGNAT (WAN in
  `100.64.0.0/10`) only a tunnel works.
- `rclone` warns that the shared `client_id` will be heavily rate-limited starting
  April/2027 — creating your own is recommended before then.
