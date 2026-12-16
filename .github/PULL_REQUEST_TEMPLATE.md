## What changed

<!-- Short summary of the problem and the solution. -->

## Why

<!-- The motivation: bug, limitation, real usage that asked for this. -->

## How I tested

- [ ] `bash -n` on the scripts and `python3 -m py_compile bin/vps-panel.py bin/vps-tela.py`
- [ ] Tested on a real Termux (when touching `vpsctl`/runner/Caddy/dashboard)
- [ ] `vpsctl doctor` ended with "all good" (when applicable)
- [ ] OLED dashboard with no clipping/scrolling in the 4 layouts (when applicable)

## Checklist

- [ ] No secrets, tokens, real IPs, or personal data in the diff
- [ ] Examples using `example.com`
- [ ] `README.md` / `docs` updated if the behavior changed
- [ ] `CHANGELOG.md` updated
