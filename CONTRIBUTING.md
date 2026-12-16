# Contributing

Thanks for wanting to improve the kit! This document explains how the repository
is organized and what a PR needs to be accepted without back-and-forth.

By participating, you agree to the [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).
Security issues follow [`SECURITY.md`](SECURITY.md), not a public issue.

## What you can contribute

- **Documentation and recipes**: errors, confusing passages, new examples in
  `docs/EXAMPLES.md`, new symptoms in the diagnosis table.
- **Script bugs**: `bin/vpsctl`, `bin/vps-lib.sh`, `bin/vps-runner.sh`,
  `install.sh`, `etc/*`, `examples/*`.
- **Kit improvements**: new commands, support for another app type, more checks
  in `vpsctl doctor`, improvements to the OLED dashboard (`bin/vps-panel.*`).
- **Translations**: the repository is in English; wording fixes are welcome.

## Before opening a PR

1. **Syntax**: run the checks CI runs:
   ```bash
   for f in install.sh bin/vpsctl bin/vps-lib.sh bin/vps-boot.sh \
            bin/vps-runner.sh etc/provision-project.sh \
            etc/termux-boot-90-vps.sh examples/app-node/start.sh; do
     bash -n "$f"
   done
   python3 -m py_compile bin/vps-panel.py bin/vps-tela.py && rm -rf bin/__pycache__
   ```
   (the `.github/workflows/checks.yml` workflow repeats this on every push/PR).
2. **On the device, when possible**: changes to `vpsctl`, runner, or Caddy need
   a real test on Termux — `vpsctl doctor` must end with "all good", the app
   answers 200, and, if you touched the dashboard, the 4 layouts (cover and
   unfolded) show no clipping or scrolling.
3. **No personal data or secrets**: domains in examples use
   `example.com`, real IPs/ids stay out, and never commit
   `global.env`, `app.env`, `secrets.env`, `restic.pass`, tokens, or keys
   (not even in log screenshots!). `.gitignore` already ignores the main ones.
4. **Documentation together**: changed behavior? update `README.md` and
   `CHANGELOG.md` (the `[Unreleased]` block or the next number). A breaking
   change gets highlighted under "Changed".
5. **Commits** in Conventional Commits, in English, imperative mood, with a
   body explaining the *why* (not the *what*). Examples:
   `fix(backup): ...`, `feat(panel): ...`, `docs(agents): ...`.
   Branches `feat/…`, `fix/…`, `docs/…`; merge into `main` with `--no-ff`.
   The history is the project's decision documentation.
6. **Small, focused PR**: one topic per PR. Describe the problem, what
   changed, how you tested it, and what was left out (if anything).

## Code style

- **Shell**: `#!/data/data/com.termux/files/usr/bin/bash` in device scripts (it's
  Termux's bash), `set -euo pipefail`, functions in `vps-lib.sh` reused by
  `vpsctl` and the runner, no new dependency unless necessary. Prefer
  `shellcheck` clean.
- **Python** (dashboard): standard library only; the collector must not die if a
  data source disappears — degrade with `null` and keep going.
- **HTML/CSS** of the dashboard: pure black for OLED, no external dependencies, no
  `fetch` outside the local host. Test at 360×780, 412×968, 673×841, and
  841×673 (see `docs/LESSONS.md` §8 for measuring tips).
- **Docs**: English, direct sentences, `symptom → cause → fix`.
  Keep the "what actually broke" tone instead of theory.

## Repository flow

- `main` is what runs on the device; anything untested on Termux stays on a
  branch until it is.
- Commits on `main` via `--no-ff` merges of topic branches.
- Tags `vX.Y.Z` mark versions that ran on the device; `CHANGELOG.md` records
  each one.
- `docs/AGENTS.md` is a contract for AI agents operating the kit — if you
  change an invariant, change the document too.
