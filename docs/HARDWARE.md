# Hardware, power, and alternative backends

This document exists for one question only: **is it worth replacing
`proot-distro` with something else?** The short answer is *not for production*,
and here is why — with the projects' own numbers, not forum promises.

## 1. Running 24/7 without bloating the battery

The real risk of using a phone as a server isn't CPU: it's **power and heat**.
A battery at 100% and 40 °C, sitting idle for months, degrades fast (and can
swell).

Order of effectiveness, from simplest to most complete:

| Level | What to do | Risk |
|---|---|---|
| 1. Basic | Settings → Battery → **Battery protection → Maximum** (locks at 80%) | zero |
| 2. Thermal | rest the device on a passive aluminum heatsink / ventilated stand; keep it out of the sun | zero |
| 3. Bypass | **`pass_through`**: the board is powered by the charger and the battery **stops charging** (~40–50%) | low, requires Shizuku |

### Real bypass (`pass_through`)

It's the old "Pause USB Power Delivery" from Game Booster, but outside games:

```bash
settings put system pass_through 1     # on (battery idle, board powered)
settings get system pass_through       # 1 = on
```

Requires **Shizuku** (no root) and a **USB-C PD with PPS** charger — the original
Samsung 25 W/45 W charger works; cheap hubs usually don't pass PPS through and
the bypass doesn't activate. The community app that automates this with
hysteresis, Shizuku self-recovery, and autostart is
[`ONDER1E/usbpdbs`](https://github.com/ONDER1E/usbpdbs) (the `tbp`, in shell, is
its predecessor).

> It is **not** mandatory. Level 1 + level 2 already solve 90% of the problem;
> the bypass is for anyone leaving the device plugged in for months.

### What the kit already does

- `vps-runner.sh` calls `termux-wake-lock` (without it Android suspends the CPU).
- `vpsctl doctor` shows battery, temperature (if `termux-api` is installed), and
  warns above 42 °C.
- The README lists the "phantom process killer" and Termux's "Unrestricted" —
  without those, Android kills child processes within hours.

## 2. Possible backends (and the verdict)

| Backend | Root? | Docker? | Cores | Syscall overhead | Status |
|---|---|---|---|---|---|
| **proot-distro 5** (kit default) | no | OCI images ✅ / daemon ❌ | all (8) | ~2× on file I/O | stable, in Termux |
| Native Termux (no proot) | no | no | all | 1× | stable, but no isolation |
| **UML ARM64** (`linux-um-arm64`) | no | `dockerd` + overlay2 | **1 (uniprocessor)** | ~12× (worse than proot) | experimental |
| Root via exploit + chroot | yes, per boot | partial | all | 1× | fragile/risky |

### UML ARM64 — what's true and what isn't

The [`zalexdev/linux-um-arm64`](https://github.com/zalexdev/linux-um-arm64) project
is real and technically serious: it runs a real Linux kernel as a user process,
with `dockerd`/overlay2, `passt`, and modules. But its own README numbers show
the trade-off:

| µs/op (median, Poco F3) | native | proot | UML |
|---|---|---|---|
| `syscall` (getppid) | 0.079 | 0.166 | **2.0** |
| `openat` | 2.5 | 28.0 | **4.5** |
| `fork+exec` | 3196 | **516** | 1187 |

In other words: UML wins on file I/O (~6× better than proot), but **loses on pure
syscalls (~12× worse) and on fork/exec**. For serving HTTP (lots of short
syscalls), that's not an advantage.

And there are three limitations that settle it against:

1. **It's uniprocessor.** The README says explicitly that UML is UP and there is
   no `cpuset` controller. You lose 7 of the Snapdragon 8 Gen 3's 8 cores.
2. **It's not upstream and not maintained**: "I am not maintaining this and I am
   not planning to shepherd it through review".
3. **Out-of-tree kernel** running 24/7 = a bug surface nobody will fix. The
   README itself lists three serious bugs found only by running on a phone
   (PAC on `fork`, FP/SIMD state on signal, `PTRS_PER_PTE`).

**Verdict:** great lab, terrible foundation for an everyday VPS. And the original
reason for wanting UML — Docker — **no longer exists**: `proot-distro` 5 installs
OCI images directly (`vpsctl new <name> --imagem <ref>`).

### Root (GhostLock / CVE-2026-43499)

The repositories exist (`wxxsfxyzm/GhostLock-Galaxy`,
`BuSung-dev/Root-My-Galaxy-Payloads`) and the CVE is real (rtmutex/futex in the
kernel). But, contrary to what circulates:

- The `GhostLock-Galaxy` profile table lists **SM-F9560** (Chinese variant). Yours
  is **SM-F956B**; the exploit matches the exact `uname -r` and **rejects
  unlisted kernels**. The README itself says the Snapdragon target "must be
  validated separately".
- It's root **per boot**: reboot and you're back to stock. For a server that must
  come back on its own after an update/crash, that's a regression.
- It requires a security patch older than October 2026.

**Verdict:** only makes sense if you accept manual re-rooting on every reboot and
have a kernel profile for your firmware. For 24/7, no.

## 3. If you want to switch backends later

The kit was designed so the application layer doesn't know where it runs. Only
three points are Android-specific:

1. `proot-distro login/run` → would become `systemd-run`, `docker run`, or `chroot`
2. `vps-runner.sh` → would become systemd or Docker restart policy
3. `termux-wake-lock` / Termux:Boot → disappear

`app.env`, `srv/app/start.sh`, the `Caddyfile`, and the `vpsctl` commands are
pure Linux. Migrating to an N100 is swapping those three pieces — not rewriting
the apps.
