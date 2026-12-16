# Security

The kit runs on your own device, with access to your network and your data.
We take reports seriously.

## How to report

- **Do not open a public issue** for vulnerabilities.
- Use GitHub's *Report a vulnerability* under **Security → Advisories** for this
  repository (recommended; it stays private between you and the maintainer). If
  you can't, open a minimal issue asking for private contact, with no details.
- Include: kit version (tag), Android/Termux version, step by step, impact,
  and what you already tried. **Remove tokens, keys, real IPs, and screenshots of
  `secrets.env`/`global.env`** before sending.

## Scope

Vulnerabilities in this repository's scripts: improper port exposure, bypassing
Caddy's guard, writes outside the intended place in `vpsctl`/`install.sh`, secret
exposure in logs/backups/generated files, authentication or permission failures
in what the kit configures.

Out of scope: vulnerabilities in Termux, Android, proot-distro, Caddy,
cloudflared, Tailscale, restic, rclone, or the apps you install — report them
to the owning projects. Your own device configuration (weak password, unlocked
device, compromised Google account) isn't the kit's either.

## Threat model (summary)

Read [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) §5 and
[`docs/LESSONS.md`](docs/LESSONS.md) §7. Points that matter:

- **Exposure**: caddy/cloudflared expose only what you publish with
  `vpsctl expose`/`publico`; databases stay on `127.0.0.1` and access is via SSH
  on the tailnet. Caddy's guard allows only localhost and `100.64.0.0/10`.
- **Secrets**: go in `/srv/secrets.env` (chmod 600) and `~/vps/etc/global.env`
  (600); a deploy must never rewrite `secrets.env`. Backups include those
  files — treat the remote destination as sensitive.
- **Backup**: restic encrypts on the client; the password stays in `restic.pass`
  and the recovery copy in `BACKUP_RECOVERY_REMOTE`. Anyone with the Drive *and*
  the password can read the backup.
- **No root**: the kit doesn't ask for root or unlock the bootloader; it also
  doesn't isolate networks between projects (the network is shared with Android).
