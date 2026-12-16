#!/usr/bin/env python3
"""Terminal dashboard (TUI) for the local VPS, fed by the panel collector.

Reads the same ~/vps/panel/stats.json that the web dashboard
(vps-panel.html) uses and draws the Fold Dashboard straight in the Termux
terminal. Because Termux is the focused app, Android keeps the whole UID in
the top-app cpuset (all 8 cores) while this is on screen.

Keys: q / Ctrl+C quit, r force refresh. Uses only the standard library.
"""
from __future__ import annotations

import argparse
import json
import os
import select
import shutil
import signal
import sys
import termios
import time
import tty
from datetime import datetime, timedelta, timezone
from pathlib import Path

VPS_HOME = Path(os.environ.get("VPS_HOME") or (Path.home() / "vps")).resolve()
DEFAULT_STATS = VPS_HOME / "panel" / "stats.json"
BRASILIA = timezone(timedelta(hours=-3))

# Palette shared with the web dashboard.
TEXT = "#f5efea"
DIM = "#9a909c"
FAINT = "#625969"
LINE = "#1d1920"
AMBER = "#ffb454"
MINT = "#63d9a8"
ROSE = "#ff6f8f"
LILAC = "#b28cff"
SKY = "#74bcff"

PROGRESS = "█"
TRACK = "░"

ESC = "\x1b["
RESET = ESC + "0m"


# ----------------------------------------------------------------- styling
def rgb(hex_color: str) -> str:
    h = hex_color.lstrip("#")
    return f"{int(h[0:2], 16)};{int(h[2:4], 16)};{int(h[4:6], 16)}"


def styled(text: str, color: str | None, bold: bool = False) -> str:
    if not text:
        return ""
    codes = []
    if bold:
        codes.append("1")
    if color:
        codes.append("38;2;" + rgb(color))
    if not codes:
        return text
    return ESC + ";".join(codes) + "m" + text + RESET


# A part is (text, color, bold). All characters we draw are single width.
Part = tuple[str, "str | None", bool]


def parts_width(parts: list[Part]) -> int:
    return sum(len(t) for t, _, _ in parts)


def clip(parts: list[Part], width: int) -> tuple[list[Part], int]:
    out: list[Part] = []
    used = 0
    for text, color, bold in parts:
        if used >= width:
            break
        take = text[: width - used]
        if take:
            out.append((take, color, bold))
            used += len(take)
    return out, used


def pad(parts: list[Part], width: int) -> list[Part]:
    clipped, used = clip(parts, width)
    if used < width:
        clipped.append((" " * (width - used), None, False))
    return clipped


def left_right(left: list[Part], right: list[Part], width: int, gap: int = 1) -> list[Part]:
    rw = min(parts_width(right), width)
    right, _ = clip(right, rw)
    lw = max(0, width - rw - gap)
    out = pad(clip(left, lw)[0], lw)
    out.append((" " * gap, None, False))
    out += right
    return pad(out, width)


def divider(width: int, color: str = LINE) -> list[Part]:
    return [("─" * width, color, False)]


def bar_parts(value: float | None, width: int, color: str) -> list[Part]:
    if value is None:
        return [(TRACK * width, FAINT, False)]
    v = max(0.0, min(100.0, float(value)))
    filled = int(round(v * width / 100.0))
    if v > 0 and filled == 0:
        filled = 1
    return [(PROGRESS * filled, color, False), (TRACK * (width - filled), "#16131a", False)]


# ----------------------------------------------------------------- formatting
def num(value, digits: int = 0) -> str:
    if value is None or isinstance(value, bool):
        return "—"
    try:
        return f"{float(value):,.{digits}f}"
    except (TypeError, ValueError):
        return "—"


def usage_color(value) -> str:
    if value is None:
        return MINT
    return ROSE if value >= 85 else AMBER if value >= 60 else MINT


def temp_color(value) -> str | None:
    if value is None:
        return None
    return ROSE if value >= 60 else AMBER if value >= 50 else None


def state_color(state: str | None) -> str:
    if state == "up":
        return MINT
    if state == "no-response":
        return AMBER
    if state == "down":
        return ROSE
    if state == "static":
        return DIM
    return FAINT


def state_text(state: str | None) -> str:
    if state == "up":
        return "up"
    if state == "down":
        return "down"
    if state == "no-response":
        return "no resp"
    if state == "static":
        return "static"
    return "—"


def fmt_clock() -> tuple[str, str, str]:
    now = datetime.now(BRASILIA)
    return now.strftime("%H:%M:%S"), now.strftime("%A"), now.strftime("%d/%m/%Y")


def load_stats(path: Path) -> tuple[dict | None, float | None]:
    try:
        raw = path.read_text()
        mtime = path.stat().st_mtime
        return json.loads(raw), mtime
    except (OSError, ValueError):
        return None, None


# ----------------------------------------------------------------- rendering
class Dashboard:
    def __init__(self, width: int, height: int, stats: dict | None, received_at: float | None):
        self.w = max(24, width)
        self.h = max(10, height)
        self.d = stats or {}
        self.received_at = received_at
        self.wide = self.w >= 64
        self.rows: list[list[Part]] = []

    # ---- shared pieces
    def header(self, width: int) -> list[list[Part]]:
        clock, weekday, date = fmt_clock()
        system = self.d.get("system") or {}
        top = left_right(
            [(" FOLD DASHBOARD", AMBER, True)],
            [(clock, TEXT, True)],
            width,
        )
        left: list[Part] = [(" " + weekday + " " + date, FAINT, False)]
        if system.get("uptime"):
            left.append(("  ·  up " + str(system["uptime"]), FAINT, False))
        return [top, pad(left, width)]

    def battery(self, width: int) -> list[list[Part]]:
        b = self.d.get("battery")
        if not b:
            return [pad([("BATTERY", FAINT, True), ("  no reading", DIM, False)], width)]
        pct = b.get("percent")
        plugged = b.get("pluggedText") if b.get("plugged") not in (None, "UNPLUGGED") else None
        status = (b.get("statusText") or "—") + ((" · " + plugged) if plugged else "")
        dot_color = MINT
        if b.get("charging") and b.get("status") != "FULL":
            dot_color = AMBER
        if pct is not None and pct <= 15:
            dot_color = ROSE
        line1 = left_right(
            [("● ", dot_color, False), (num(pct), TEXT, True), ("%", DIM, False)],
            [(status, DIM, False)],
            width,
        )
        sub: list[Part] = []
        if b.get("temperature") is not None:
            sub.append((num(b["temperature"], 1) + " °C", temp_color(b.get("temperature")) or DIM, False))
            sub.append(("  ", None, False))
        if b.get("voltage"):
            sub.append((num(b["voltage"], 2) + " V", DIM, False))
            sub.append(("  ", None, False))
        health = {"GOOD": "good", "OVERHEAT": "overheating", "DEAD": "bad", "OVER_VOLTAGE": "overvoltage",
                  "COLD": "cold", "UNKNOWN_GOOD": "—"}.get(str(b.get("health")), "—")
        sub.append(("health " + health, DIM, False))
        if b.get("currentMa") not in (None, 0):
            sub.append(("  " + num(b["currentMa"]) + " mA", FAINT, False))
        return [line1, pad(sub, width)]

    def cores(self, width: int, columns: int) -> list[list[Part]]:
        cpu = self.d.get("cpu") or {}
        usage = cpu.get("usage")
        head = left_right(
            [("PROCESSOR", FAINT, True)],
            [("total ", FAINT, False), (num(usage, 0) + "%", usage_color(usage), True)],
            width,
        )
        cores = cpu.get("cores") or []
        rows: list[list[Part]] = [head]
        if not cores:
            rows.append(pad([("no reading", FAINT, False)], width))
            return rows
        columns = max(1, min(columns, len(cores)))
        gap = 2
        cell = (width - gap * (columns - 1)) // columns
        # C0 0.67G ███░░ 15%  -> 3 + 1 + 5 + 1 + bar + 1 + 3 digits+%
        bar_w = max(3, cell - 16)
        for i in range(0, len(cores), columns):
            chunk = cores[i:i + columns]
            parts: list[Part] = []
            for j, c in enumerate(chunk):
                mhz = c.get("mhz")
                freq = ("%.2fG" % (mhz / 1000.0)) if mhz and mhz >= 1000 else (f"{int(mhz)}M" if mhz else "—")
                u = c.get("usage")
                col = usage_color(u)
                label = f"C{c.get('cpu', i + j)}"
                cell_parts: list[Part] = [
                    (label, DIM, False),
                    (" " + freq.rjust(4), TEXT, False),
                    (" ", None, False),
                ] + bar_parts(u, bar_w, col) + [
                    (" ", None, False),
                    (num(u, 0).rjust(3) + "%", col, True),
                ]
                parts += pad(cell_parts, cell)
                if j < len(chunk) - 1:
                    parts.append((" " * gap, None, False))
            rows.append(pad(parts, width))
        return rows

    def temperatures(self, width: int, inline: bool) -> list[list[Part]]:
        temps = self.d.get("temperatures") or []
        if not temps:
            return [pad([("TEMPERATURES", FAINT, True), ("  no thermal zones", DIM, False)], width)]
        items: list[list[Part]] = []
        for t in temps:
            c = temp_color(t.get("celsius"))
            items.append([
                (str(t.get("name", "?")) + " ", DIM, False),
                (num(t.get("celsius"), 1) + "°", c, c is not None),
            ])
        sep: list[Part] = [("  ", None, False)]
        joined: list[Part] = []
        for i, item in enumerate(items):
            if i:
                joined += sep
            joined += item
        label: list[Part] = [("TEMPS  ", FAINT, True)]
        if inline and parts_width(joined) + 7 <= width:
            return [pad(label + joined, width)]
        rows: list[list[Part]] = [pad(label, width)]
        # two per line on narrow screens
        per = max(1, width // 18)
        for i in range(0, len(items), per):
            chunk = items[i:i + per]
            row: list[Part] = []
            for j, item in enumerate(chunk):
                if j:
                    row.append(("  ", None, False))
                row += item
            rows.append(pad(row, width))
        return rows

    def projects(self, width: int, limit: int, base_limit: int) -> list[list[Part]]:
        services = self.d.get("services") or []
        apps = [s for s in services if s.get("group") == "app"]
        apps.sort(
            key=lambda s: (
                -(s.get("requests1min") or 0),
                -(s.get("cpu") or 0),
                -(s.get("memMb") or 0),
                str(s.get("name", "")),
            )
        )
        base = [s for s in services if s.get("group") == "base"]
        rows: list[list[Part]] = [pad([("PROJECTS", FAINT, True)], width)]
        if not apps:
            rows.append(pad([("no projects registered", FAINT, False)], width))
        # Fixed layout keeps the numbers aligned across rows.
        name_w = max(8, min(12, width - 24))
        for s in apps[:limit]:
            state = s.get("state")
            req = s.get("requests1min") or 0
            if state == "down":
                primary, pcol = "down", ROSE
            elif state == "no-response":
                primary, pcol = "no resp", AMBER
            elif state == "static":
                primary = f"{req} req/min" if req else "static"
                pcol = TEXT if req else FAINT
            elif req > 0:
                primary, pcol = f"{req} req/min", TEXT
            else:
                primary, pcol = "idle", FAINT
            detail: list[Part] = []
            if state not in ("down", "no-response", "static"):
                lat = s.get("responseMs")
                if lat is not None:
                    detail.append((num(lat, 0) + "ms ", DIM, False))
            if state in ("down", "no-response"):
                if s.get("port"):
                    detail.append((f"port {s['port']} ", FAINT, False))
            elif state != "static":
                detail.append((num(s.get("memMb"), 0) + "M ", DIM, False))
            left: list[Part] = [
                ("● ", state_color(state), False),
                (str(s.get("name", "?"))[:name_w].ljust(name_w), TEXT, False),
                (" ", None, False),
            ] + detail
            rows.append(left_right(left, [(primary, pcol, False)], width))
        hidden = len(apps) - limit
        if hidden > 0:
            names = ", ".join(str(s.get("name")) for s in apps[limit:])
            rows.append(pad([(f"+ {hidden} more: {names}", FAINT, False)], width))
        # base services as compact chips, wrapped across lines
        if base:
            chips: list[list[Part]] = []
            for s in base[:base_limit]:
                name = "Tunnel" if s.get("name") == "Cloudflare Tunnel" else str(s.get("name", "?"))
                chip: list[Part] = [("● ", state_color(s.get("state")), False), (name, DIM, False)]
                if s.get("state") == "up" and s.get("responseMs") is not None:
                    chip.append((" " + num(s["responseMs"], 0) + "ms", FAINT, False))
                chips.append(chip)
            if len(base) > base_limit:
                rest = ", ".join(("Tunnel" if s.get("name") == "Cloudflare Tunnel" else str(s.get("name")))
                                 for s in base[base_limit:])
                chips.append([(rest, FAINT, False)])
            line: list[Part] = []
            for chip in chips:
                sep_w = 2 if line else 0
                if line and parts_width(line) + sep_w + parts_width(chip) > width:
                    rows.append(pad(line, width))
                    line = []
                    sep_w = 0
                if sep_w:
                    line.append(("  ", None, False))
                line += chip
            if line:
                rows.append(pad(line, width))
        return rows

    def system(self, width: int) -> list[list[Part]]:
        m = self.d.get("memory") or {}
        st = self.d.get("storage") or {}
        bk = self.d.get("backup") or {}
        sysinfo = self.d.get("system") or {}
        rows: list[list[Part]] = [pad([("SYSTEM", FAINT, True)], width)]
        bar_w = max(4, min(12, width - 30))
        mem_pct = m.get("percent")
        mem_line: list[Part] = [
            ("Memory  ", DIM, False),
            (f"{num(mem_pct, 0)}%".rjust(4), usage_color(mem_pct), True),
            ("  ", None, False),
        ] + bar_parts(mem_pct, bar_w, SKY) + [
            ("  ", None, False),
            (f"{num((m.get('usedMb') or 0) / 1024, 1)}/{num((m.get('totalMb') or 0) / 1024, 1)}G", FAINT, False),
        ]
        rows.append(pad(mem_line, width))
        disk_pct = st.get("percent")
        disk_line: list[Part] = [
            ("Storage ", DIM, False),
            (f"{num(disk_pct, 0)}%".rjust(4), usage_color(disk_pct), True),
            ("  ", None, False),
        ] + bar_parts(disk_pct, bar_w, LILAC) + [
            ("  ", None, False),
            (f"{num(st.get('freeGb'))}G free", FAINT, False),
        ]
        rows.append(pad(disk_line, width))
        age = bk.get("ageHours")
        ok = bool(bk.get("ok"))
        bcol = MINT if ok else (ROSE if age is not None else ROSE)
        bval = "never" if age is None else ("now" if age < 1 else f"{age} h")
        blast = "no record" if age is None else ("up to date" if ok else "overdue")
        backup_line: list[Part] = [
            ("Backup  ", DIM, False),
            (bval, bcol, True),
            ("  ", None, False),
            (blast, FAINT, False),
        ]
        rows.append(pad(backup_line, width))
        load = sysinfo.get("load") or []
        if load:
            rows.append(pad([
                ("Load    ", DIM, False),
                (" ".join(num(x, 1) for x in load[:3]), FAINT, False),
                ("  cores ", FAINT, False),
                (str(sysinfo.get("cores", "—")), FAINT, False),
            ], width))
        return rows

    def processes(self, width: int, columns: int, limit: int) -> list[list[Part]]:
        procs = self.d.get("processes") or []
        rows: list[list[Part]] = [pad([("PROCESSES · MEMORY", FAINT, True)], width)]
        if not procs:
            rows.append(pad([("—", FAINT, False)], width))
            return rows
        columns = max(1, min(columns, len(procs)))
        gap = 2
        cell = (width - gap * (columns - 1)) // columns
        for i in range(0, min(len(procs), limit), columns):
            chunk = procs[i:i + columns]
            parts: list[Part] = []
            for j, p in enumerate(chunk):
                name = str(p.get("name", "?"))[: max(4, cell - 12)]
                item: list[Part] = [
                    (name.ljust(max(4, cell - 12)), TEXT, False),
                    (num(p.get("memMb"), 0).rjust(4) + "M", DIM, False),
                    (" ", None, False),
                    (num(p.get("cpu"), 1).rjust(4) + "%", FAINT, False),
                ]
                parts += pad(item, cell)
                if j < len(chunk) - 1:
                    parts.append((" " * gap, None, False))
            rows.append(pad(parts, width))
        return rows

    def footer(self, width: int) -> list[Part]:
        if self.received_at is None:
            left = [("no signal", ROSE, True)]
        else:
            age = max(0, int(time.time() - self.received_at))
            if age <= 1:
                left = [("updated just now", FAINT, False)]
            elif age > 15:
                left = [(f"no signal for {age} s", ROSE, True)]
            else:
                left = [(f"updated {age} s ago", FAINT, False)]
        right = [("[q]", DIM, False), (" quit  ", FAINT, False), ("[r]", DIM, False), (" refresh", FAINT, False)]
        return left_right(left, right, width)

    # ---- composition
    def render(self) -> list[str]:
        if self.wide:
            return self.render_wide()
        return self.render_narrow()

    def stack(self, blocks: list[list[list[Part]]], width: int, target_h: int) -> list[list[Part]]:
        """Join blocks with dividers, adding breathing rows when height allows."""
        content = sum(len(b) for b in blocks) + max(0, len(blocks) - 1)
        gaps = max(0, len(blocks) - 1)
        spacing = 0
        if gaps and target_h > content:
            spacing = min(2, (target_h - content) // gaps)
        out: list[list[Part]] = []
        blank = pad([], width)
        for i, block in enumerate(blocks):
            if i:
                if spacing:
                    out.extend([blank] * spacing)
                out.append(divider(width))
            out.extend(block)
        return out

    def render_narrow(self) -> list[str]:
        w = self.w
        core_cols = 2 if w >= 40 else 1
        proc_cols = 2 if w >= 38 else 1
        header = self.header(w)
        battery = self.battery(w)
        cores = self.cores(w, core_cols)
        temps = self.temperatures(w, inline=False)
        system = self.system(w)
        base = self.projects(w, limit=0, base_limit=5)
        fixed = (
            len(header) + len(battery) + len(cores) + len(temps) + len(system) + len(base)
            + 6  # dividers between the seven blocks
            + 1  # processes title
            + 1  # footer
        )
        free = max(1, self.h - fixed)
        proc_rows = 1 if free < 4 else 2 if free < 7 else 3
        proj_limit = max(1, min(6, free - proc_rows))
        if free - proj_limit > proc_rows and proc_rows < 3:
            proc_rows = min(3, free - proj_limit)
        proj_limit = max(1, min(proj_limit, 6))
        blocks: list[list[list[Part]]] = [
            header,
            battery,
            cores,
            temps,
            self.projects(w, limit=proj_limit, base_limit=5),
            system,
            self.processes(w, columns=proc_cols, limit=proc_rows * proc_cols),
        ]
        lines = self.stack(blocks, w, self.h - 1)
        body_h = self.h - 1
        if len(lines) > body_h:
            lines = lines[:body_h]
        elif len(lines) < body_h:
            lines.extend([pad([], w)] * (body_h - len(lines)))
        lines.append(self.footer(w))
        return [emit(row) for row in lines]

    def render_wide(self) -> list[str]:
        w = self.w
        gap = 3
        left_w = (w - gap) // 2
        right_w = w - gap - left_w
        target_h = self.h - 2  # divider + footer
        left_blocks: list[list[list[Part]]] = [
            self.header(left_w),
            self.battery(left_w),
            self.cores(left_w, columns=2),
            self.temperatures(left_w, inline=False),
            self.system(left_w),
        ]
        proc_cols = 2 if right_w >= 44 else 1
        right_blocks: list[list[list[Part]]] = [
            self.projects(right_w, limit=99, base_limit=99),
            self.processes(right_w, columns=proc_cols, limit=99),
        ]
        left = self.stack(left_blocks, left_w, target_h)
        right = self.stack(right_blocks, right_w, target_h)
        body_h = min(max(len(left), len(right)), target_h)
        sep: list[Part] = [(" │ ", LINE, False)]
        rows: list[list[Part]] = []
        for i in range(body_h):
            lrow = left[i] if i < len(left) else []
            rrow = right[i] if i < len(right) else []
            rows.append(pad(lrow, left_w) + sep + pad(rrow, right_w))
        if len(rows) < target_h:
            rows.extend([pad([], w)] * (target_h - len(rows)))
        rows.append(divider(w))
        rows.append(self.footer(w))
        return [emit(row) for row in rows]


def emit(parts: list[Part]) -> str:
    return "".join(styled(t, c, b) for t, c, b in parts)


# ----------------------------------------------------------------- main loop
def main() -> int:
    parser = argparse.ArgumentParser(description="Terminal dashboard for the Fold VPS")
    parser.add_argument("--stats", default=str(DEFAULT_STATS), help="path to stats.json")
    parser.add_argument("--once", action="store_true", help="draw a single frame and exit")
    args = parser.parse_args()
    stats_path = Path(args.stats)

    if args.once or not sys.stdout.isatty():
        stats, received = load_stats(stats_path)
        size = shutil.get_terminal_size((44, 48))
        dash = Dashboard(size.columns, size.lines, stats, received)
        sys.stdout.write("\n".join(dash.render()) + "\n")
        return 0

    fd_in = sys.stdin.fileno()
    old_term = termios.tcgetattr(fd_in)
    stop = {"flag": False, "dirty": True}

    def on_resize(_signum, _frame):
        stop["dirty"] = True

    def on_signal(_signum, _frame):
        stop["flag"] = True

    signal.signal(signal.SIGWINCH, on_resize)
    signal.signal(signal.SIGINT, on_signal)
    signal.signal(signal.SIGTERM, on_signal)

    try:
        tty.setcbreak(fd_in)
        sys.stdout.write(ESC + "?1049h" + ESC + "?25l")
        sys.stdout.flush()
        last_state = None
        last_draw = 0.0
        while not stop["flag"]:
            now = time.time()
            try:
                state = stats_path.stat()
                key = (state.st_mtime_ns, state.st_size)
            except OSError:
                key = None
            if key != last_state or stop["dirty"] or now - last_draw >= 1.0:
                stats, received = load_stats(stats_path)
                size = shutil.get_terminal_size((44, 48))
                dash = Dashboard(size.columns, size.lines, stats, received)
                frame = dash.render()
                # clear each line as it is drawn so leftover text never stays
                out = ESC + "H" + "".join(row + ESC + "K\n" for row in frame[: size.lines])
                out += ESC + "J"
                sys.stdout.write(out)
                sys.stdout.flush()
                last_state = key
                last_draw = now
                stop["dirty"] = False
            ready, _, _ = select.select([sys.stdin], [], [], 0.2)
            if ready:
                try:
                    ch = os.read(fd_in, 1).decode(errors="ignore")
                except OSError:
                    ch = "q"
                if ch in ("q", "Q", "\x03", "\x1b"):
                    break
                if ch in ("r", "R"):
                    stop["dirty"] = True
    finally:
        sys.stdout.write(ESC + "?25h" + ESC + "?1049l")
        sys.stdout.flush()
        termios.tcsetattr(fd_in, termios.TCSADRAIN, old_term)
    return 0


if __name__ == "__main__":
    sys.exit(main())
