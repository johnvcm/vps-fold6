#!/usr/bin/env python3
"""Data collector for the local VPS dashboard (vpsctl panel).

Writes ~/vps/panel/stats.json every 2 s with what can be read on Android
without root: battery (termux-battery-status), temperatures (thermal zones),
cluster frequencies, CPU usage (top), memory (/proc/meminfo), disk
(statvfs), processes (ps), kit services (pidfiles + port) and backup.

The HTML dashboard (vps-panel.html) reads this JSON through Caddy at
/__vps/stats.json. The page is served at /__vps/panel/ (legacy alias
/__vps/tela/). Nothing here leaves to the internet: /__vps/* routes only exist
on the local :8080.
"""
from __future__ import annotations

import hashlib
import hmac
import html
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

VPS_HOME = Path(os.environ.get("VPS_HOME") or (Path.home() / "vps")).resolve()
PANEL_DIR = VPS_HOME / "panel"
STATE_DIR = VPS_HOME / "state"
APPS_DIR = VPS_HOME / "apps"
INTERVAL = 2.0
# Public status server: the tunnel maps the status hostname straight to this
# loopback port; it only starts when ~/vps/etc/panel.code (or legacy
# tela.code) exists.
PANEL_PORT = int(os.environ.get("PANEL_PORT") or os.environ.get("TELA_PORT") or 8081)
CODE_FILE = VPS_HOME / "etc" / "panel.code"
LEGACY_CODE_FILE = VPS_HOME / "etc" / "tela.code"
AUTH_LOG = VPS_HOME / "logs" / "panel-auth.log"
LEGACY_AUTH_LOG = VPS_HOME / "logs" / "tela-auth.log"
COOKIE_NAME = "fold_dashboard"
COOKIE_MAX_AGE = 180 * 24 * 3600
MAX_FAILURES = 8
FAILURE_WINDOW = 600.0

WEEKDAYS = [
    "Monday",
    "Tuesday",
    "Wednesday",
    "Thursday",
    "Friday",
    "Saturday",
    "Sunday",
]

# Thermal zones we care about (the others belong to cameras/modems).
ZONES = {
    "cpu-0-0-0": "CPU",
    "gpuss-0": "GPU",
    "ddr": "Memory",
    "battery": "Battery",
}


def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return ""


def read_env(path: Path) -> dict[str, str]:
    """Read a KEY=VALUE file (global.env, meta.env) without executing anything."""
    data: dict[str, str] = {}
    for line in read_text(path).splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        data[key.strip()] = value.strip().strip('"').strip("'")
    return data


def run(*cmd: str, timeout: float = 2.5) -> str:
    try:
        res = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return res.stdout or ""
    except (OSError, subprocess.SubprocessError):
        return ""


def pid_alive(pid: int | None) -> bool:
    if not pid or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def read_pid(path: Path) -> int | None:
    try:
        return int(read_text(path).strip())
    except ValueError:
        return None


def port_ms(port: int | None) -> float | None:
    """Connect to 127.0.0.1:port and return latency in ms (None = no response)."""
    if not port:
        return None
    start = time.perf_counter()
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.35):
            return round((time.perf_counter() - start) * 1000, 1)
    except OSError:
        return None


# ---------------------------------------------------------------- sources

_last_battery: dict | None = None
_battery_at = 0.0


def battery() -> dict | None:
    global _last_battery, _battery_at
    now = time.monotonic()
    if _last_battery is None or now - _battery_at > 4.0:
        output = run("termux-battery-status", timeout=1.5)
        if output.strip():
            try:
                _last_battery = json.loads(output)
                _battery_at = now
            except json.JSONDecodeError:
                pass
    if not _last_battery:
        return None
    b = _last_battery
    status = str(b.get("status") or "").upper()
    plug = str(b.get("plugged") or "").upper()
    status_text = {
        "CHARGING": "Charging",
        "DISCHARGING": "On battery",
        "FULL": "Charged",
        "NOT_CHARGING": "Paused",
        "UNKNOWN": "—",
    }.get(status, status.title() or "—")
    plug_text = {
        "PLUGGED_AC": "wall",
        "PLUGGED_USB": "USB",
        "PLUGGED_WIRELESS": "wireless",
        "UNPLUGGED": "unplugged",
    }.get(plug, plug.lower() or "")
    return {
        "percent": b.get("percentage"),
        "status": status,
        "statusText": status_text,
        "plugged": plug,
        "pluggedText": plug_text,
        "charging": plug != "UNPLUGGED",
        "temperature": b.get("temperature"),
        "voltage": round(b["voltage"] / 1000, 2) if isinstance(b.get("voltage"), (int, float)) else None,
        "currentMa": round(b["current"] / 1000) if isinstance(b.get("current"), (int, float)) else None,
        "health": b.get("health"),
    }


def temperatures() -> list[dict]:
    base = Path("/sys/class/thermal")
    output: list[dict] = []
    seen: set[str] = set()
    for zone in sorted(base.glob("thermal_zone*")):
        zone_type = read_text(zone / "type").strip()
        if zone_type not in ZONES or zone_type in seen:
            continue
        raw = read_text(zone / "temp").strip()
        if not raw:
            continue
        try:
            celsius = round(int(raw) / 1000.0, 1)
        except ValueError:
            continue
        if -20 < celsius < 120:
            seen.add(zone_type)
            output.append({"name": ZONES[zone_type], "celsius": celsius})
    order = {"CPU": 0, "GPU": 1, "Memory": 2, "Battery": 3}
    output.sort(key=lambda z: order.get(z["name"], 9))
    return output


_prev_idle: dict[int, int] | None = None
_prev_mono = 0.0
_usage_cache: list[dict] = []
_usage_cache_at = 0.0


def _idle_us(cpu: int) -> int | None:
    """Accumulated idle time of the core (sum of cpuidle states, in microseconds).
    /proc/stat is blocked on Android, but each core's cpuidle is readable."""
    base = Path(f"/sys/devices/system/cpu/cpu{cpu}/cpuidle")
    try:
        states = [p for p in base.iterdir() if p.name.startswith("state")]
    except OSError:
        return None
    if not states:
        return None
    total = 0
    for state in states:
        try:
            total += int((state / "time").read_text().strip())
        except (OSError, ValueError):
            pass
    return total


def _freq_mhz(cpu: int) -> int | None:
    raw = read_text(Path(f"/sys/devices/system/cpu/cpu{cpu}/cpufreq/scaling_cur_freq")).strip()
    if raw.isdigit():
        return round(int(raw) / 1000)
    return None


def _cpus() -> list[int]:
    base = Path("/sys/devices/system/cpu")
    cpus: list[int] = []
    for p in base.glob("cpu[0-9]*"):
        suffix = re.sub(r"\D", "", p.name)
        if suffix.isdigit():
            cpus.append(int(suffix))
    return sorted(set(cpus))


def cpu_cores() -> list[dict]:
    """Usage (%) and frequency (MHz) of each core, calculated from the cpuidle delta
    since the previous sample. The first read does a short 0.25 s sample."""
    global _prev_idle, _prev_mono, _usage_cache, _usage_cache_at

    now = time.monotonic()
    if _prev_idle is None:
        _prev_idle = {c: (_idle_us(c) or 0) for c in _cpus()}
        _prev_mono = time.monotonic()
        time.sleep(0.25)
        now = time.monotonic()
    # update the calculation every ~1 s (the loop is 2 s); between reads, return the cache
    if _usage_cache and now - _usage_cache_at < 0.9:
        return [dict(n, mhz=_freq_mhz(n["cpu"])) for n in _usage_cache]

    dt_us = max(1.0, (now - _prev_mono) * 1_000_000)
    current = _prev_idle
    output: list[dict] = []
    for cpu in _cpus():
        idle = _idle_us(cpu)
        if idle is None:
            output.append({"cpu": cpu, "usage": None, "mhz": _freq_mhz(cpu)})
            continue
        previous = current.get(cpu)
        prev = _prev_idle.get(cpu)
        usage: float | None = None
        if prev is not None:
            delta = idle - prev
            usage = round(max(0.0, min(100.0, (1 - delta / dt_us) * 100)), 1)
        current[cpu] = idle
        output.append({"cpu": cpu, "usage": usage, "mhz": _freq_mhz(cpu)})
    _prev_idle = current
    _prev_mono = now
    _usage_cache = [{"cpu": n["cpu"], "usage": n["usage"]} for n in output]
    _usage_cache_at = now
    return output


def cpu_usage(core_list: list[dict]) -> float | None:
    usages = [n["usage"] for n in core_list if isinstance(n.get("usage"), (int, float))]
    if not usages:
        return None
    return round(sum(usages) / len(usages), 1)


def memory() -> dict:
    values: dict[str, int] = {}
    for line in read_text(Path("/proc/meminfo")).splitlines():
        parts = line.split(":")
        if len(parts) == 2 and parts[1].strip().endswith("kB"):
            try:
                values[parts[0]] = int(parts[1].strip().split()[0])
            except ValueError:
                pass
    total = values.get("MemTotal", 0)
    available = values.get("MemAvailable", values.get("MemFree", 0))
    used = max(0, total - available)
    return {
        "totalMb": round(total / 1024),
        "usedMb": round(used / 1024),
        "availableMb": round(available / 1024),
        "percent": round(used / total * 100, 1) if total else 0,
    }


def storage() -> dict:
    try:
        st = os.statvfs(VPS_HOME)
    except OSError:
        return {"totalGb": 0, "usedGb": 0, "freeGb": 0, "percent": 0}
    total = st.f_blocks * st.f_frsize
    free = st.f_bavail * st.f_frsize
    used = max(0, total - free)
    gb = 1024**3
    return {
        "totalGb": round(total / gb),
        "usedGb": round(used / gb, 1),
        "freeGb": round(free / gb),
        "percent": round(used / total * 100, 1) if total else 0,
    }


def system_info() -> dict:
    text = run("uptime", timeout=1.0)
    uptime = ""
    m = re.search(r"up\s+(?:(\d+)\s+days?,\s*)?(?:(\d+):(\d+)|(\d+)\s+min)", text)
    if m:
        days = int(m.group(1) or 0)
        if m.group(2) is not None:
            hours, minutes = int(m.group(2)), int(m.group(3))
        else:
            hours, minutes = 0, int(m.group(4) or 0)
        parts = []
        if days:
            parts.append(f"{days} d")
        parts.append(f"{hours} h" if days else f"{hours}h{minutes:02d}")
        uptime = " ".join(parts)
    loads: list[float] = []
    ml = re.search(r"load average[s]?:\s*([\d.]+),?\s*([\d.]+),?\s*([\d.]+)", text)
    if ml:
        loads = [float(ml.group(i)) for i in (1, 2, 3)]
    core_count = 0
    for line in read_text(Path("/proc/cpuinfo")).splitlines():
        if line.startswith("processor"):
            core_count += 1
    return {"uptime": uptime, "load": loads, "cores": core_count}


def processes(limit: int = 5) -> list[dict]:
    output = run("ps", "-A", "-o", "pid,pcpu,rss,comm", timeout=1.5)
    items: list[dict] = []
    ignore = {"ps", "top", "sh", "bash", "sleep", "sort", "head", "cat", "grep", "python3", "vps-panel.py", "vps-tela.py"}
    for line in output.splitlines()[1:]:
        parts = line.split(None, 3)
        if len(parts) < 4:
            continue
        pid_txt, cpu_txt, rss_txt, comm = parts
        name = os.path.basename(comm.strip())
        if name in ignore or not pid_txt.isdigit():
            continue
        # com.termux* are services of the Android app itself, not the server.
        if name.startswith("com."):
            continue
        try:
            items.append(
                {
                    "pid": int(pid_txt),
                    "name": name,
                    "cpu": float(cpu_txt),
                    "memMb": round(int(rss_txt) / 1024, 1),
                }
            )
        except ValueError:
            continue
    # Group processes with the same name (e.g. several "node") summing memory.
    grouped: dict[str, dict] = {}
    for item in items:
        current = grouped.get(item["name"])
        if current:
            current["memMb"] = round(current["memMb"] + item["memMb"], 1)
            current["cpu"] = round(current["cpu"] + item["cpu"], 1)
        else:
            grouped[item["name"]] = dict(item)
    result = sorted(grouped.values(), key=lambda x: x["memMb"], reverse=True)
    return result[:limit]


# ------------------------------------------------------------------ usage per project
# The dashboard shows projects based on usage:
#  - requests: Caddy access log (JSON format), counted by Host;
#  - CPU and memory: sum of the processes in the container's proot tree;
#  - latency/state: GET /api/health of the project (fallback: TCP connect to the port).
ACCESS_LOG = VPS_HOME / "logs" / "caddy-access.log"
_log_offset = 0
_log_requests: dict[str, list[float]] = {}
_log_errors: dict[str, list[float]] = {}


def _read_new_requests() -> None:
    """Read only what was appended to the Caddy log since the last read."""
    global _log_offset
    try:
        size = ACCESS_LOG.stat().st_size
    except OSError:
        return
    if size < _log_offset:
        _log_offset = 0  # log rotated: start over
    if size <= _log_offset:
        return
    try:
        with ACCESS_LOG.open("rb") as file_obj:
            file_obj.seek(_log_offset)
            block = file_obj.read(min(size - _log_offset, 4 * 1024 * 1024))
    except OSError:
        return
    cut = block.rfind(b"\n")
    if cut < 0:
        return
    complete = block[: cut + 1]
    _log_offset += len(complete)
    now = time.time()
    for line in complete.splitlines():
        text = line.decode("utf-8", errors="ignore").strip()
        if not text.startswith("{"):
            continue  # old lines in console format (before switching to json)
        try:
            item = json.loads(text)
        except json.JSONDecodeError:
            continue
        if not str(item.get("logger", "")).endswith("http.log.access"):
            continue
        request = item.get("request") or {}
        host = str(request.get("host") or "").split(":")[0].lower()
        if not host:
            continue
        ts = item.get("ts")
        when = float(ts) if isinstance(ts, (int, float)) else now
        _log_requests.setdefault(host, []).append(when)
        try:
            if int(item.get("status") or 0) >= 500:
                _log_errors.setdefault(host, []).append(when)
        except (TypeError, ValueError):
            pass
    limit = now - 120
    for host, result in list(_log_requests.items()):
        if not result or result[-1] < limit:
            _log_requests.pop(host, None)
        elif result[0] < limit:
            _log_requests[host] = [t for t in result if t >= limit]
    for host, result in list(_log_errors.items()):
        filtered = [t for t in result if t >= limit]
        if filtered:
            _log_errors[host] = filtered
        else:
            _log_errors.pop(host, None)


_ticks_hz = os.sysconf("SC_CLK_TCK") if hasattr(os, "sysconf") else 100
_prev_cpu: dict[str, tuple[int, float]] = {}


def _ps_table() -> tuple[dict[int, dict], dict[int, list[int]]]:
    output = run("ps", "-A", "-o", "pid,ppid,rss,args", timeout=1.5)
    procs: dict[int, dict] = {}
    for line in output.splitlines()[1:]:
        parts = line.strip().split(None, 3)
        if len(parts) < 4:
            continue
        pid_txt, ppid_txt, rss_txt, args = parts
        if not (pid_txt.isdigit() and ppid_txt.isdigit() and rss_txt.isdigit()):
            continue
        procs[int(pid_txt)] = {"ppid": int(ppid_txt), "rss_kb": int(rss_txt), "args": args}
    children: dict[int, list[int]] = {}
    for pid, p in procs.items():
        children.setdefault(p["ppid"], []).append(pid)
    return procs, children


def _descendants(root: int, children: dict[int, list[int]]) -> list[int]:
    stack = [root]
    seen: list[int] = []
    while stack:
        p = stack.pop()
        seen.append(p)
        stack.extend(children.get(p, []))
    return seen


def _cpu_ticks(pid: int) -> int | None:
    try:
        text = Path(f"/proc/{pid}/stat").read_text()
        pos = text.rfind(")")
        if pos < 0:
            return None
        fields = text[pos + 2 :].split()
        return int(fields[11]) + int(fields[12])
    except (OSError, ValueError, IndexError):
        return None


def _project_usage(apps: list[dict[str, str]]) -> dict[str, dict]:
    """Instant CPU (%), memory (MB) and process count for each container."""
    procs, children = _ps_table()
    now = time.monotonic()
    result: dict[str, dict] = {}
    for app in apps:
        name = app["name"]
        alias = app.get("alias") or f"vps-{name}"
        if app.get("type") == "static":
            result[name] = {"cpu": 0.0, "memMb": 0.0, "processes": 0}
            continue
        roots = [
            pid
            for pid, p in procs.items()
            if "proot" in p["args"] and f"containers/{alias}/" in p["args"]
        ]
        if not roots:
            _prev_cpu.pop(name, None)
            result[name] = {"cpu": 0.0, "memMb": 0.0, "processes": 0}
            continue
        pids: set[int] = set()
        for root in roots:
            pids.update(_descendants(root, children))
        mem_mb = round(sum(procs[p]["rss_kb"] for p in pids if p in procs) / 1024, 1)
        ticks = sum((_cpu_ticks(p) or 0) for p in pids)
        cpu = 0.0
        previous = _prev_cpu.get(name)
        if previous is not None:
            dt = now - previous[1]
            if dt > 0.1:
                cpu = round(max(0.0, (ticks - previous[0]) / _ticks_hz / dt * 100), 1)
        _prev_cpu[name] = (ticks, now)
        result[name] = {"cpu": cpu, "memMb": mem_mb, "processes": len(pids)}
    return result


def health_ms(port: int | None) -> float | None:
    """Latency of GET /api/health (project contract); if absent, TCP on the port."""
    if not port:
        return None
    start = time.perf_counter()
    try:
        request = urllib.request.Request(f"http://127.0.0.1:{port}/api/health", method="GET")
        with urllib.request.urlopen(request, timeout=0.5) as resp:
            if resp.status == 200:
                return round((time.perf_counter() - start) * 1000, 1)
    except Exception:  # noqa: BLE001 — project without /api/health or down
        pass
    return port_ms(port)


def _window(host: str, now: float, seconds: int) -> dict:
    domain = host.lower()
    limit = now - seconds
    requests = [t for t in _log_requests.get(domain, []) if t >= limit]
    errors = [t for t in _log_errors.get(domain, []) if t >= limit]
    all_requests = _log_requests.get(domain, [])
    return {
        "requests1min": len(requests),
        "errors1min": len(errors),
        "lastRequest": int(max(all_requests)) if all_requests else None,
    }


def services(global_env: dict[str, str]) -> list[dict]:
    edge_port = int(global_env.get("EDGE_HTTP_PORT") or 8080)
    pg_port = int(global_env.get("PG_PORT") or 5432)
    redis_port = int(global_env.get("REDIS_PORT") or 6379)

    result: list[dict] = []
    _read_new_requests()
    now_epoch = time.time()

    # project metadata first, to compute usage (processes + log) in bulk
    app_meta: list[dict[str, str]] = []
    if APPS_DIR.is_dir():
        for folder in sorted(APPS_DIR.iterdir()):
            if not folder.is_dir():
                continue
            meta = read_env(folder / "meta.env")
            if not meta:
                continue
            app_meta.append(
                {
                    "dir": folder.name,
                    "name": meta.get("NAME") or meta.get("NOME") or folder.name,
                    "type": meta.get("TYPE") or meta.get("TIPO") or "?",
                    "port": meta.get("PORT") or "",
                    "domain": meta.get("DOMAIN") or "",
                    "alias": meta.get("ALIAS") or "",
                    "enabled": meta.get("ENABLED", "1"),
                }
            )
    app_usage = _project_usage(app_meta)

    def pid_state(file_obj: Path) -> tuple[int | None, bool]:
        pid = read_pid(STATE_DIR / file_obj)
        return pid, pid_alive(pid)

    # Edge and shared databases
    _, caddy_alive = pid_state(Path("caddy.pid"))
    result.append(
        {
            "name": "Caddy",
            "group": "base",
            "port": edge_port,
            "state": "up" if caddy_alive else "down",
            "responseMs": port_ms(edge_port) if caddy_alive else None,
        }
    )
    _, tunnel_alive = pid_state(Path("cloudflared.pid"))
    result.append(
        {
            "name": "Cloudflare Tunnel",
            "group": "base",
            "state": "up" if tunnel_alive else "down",
            "responseMs": None,
        }
    )
    _, tailscale_alive = pid_state(Path("tailscaled.pid"))
    result.append(
        {
            "name": "Tailscale",
            "group": "base",
            "state": "up" if tailscale_alive else "down",
            "responseMs": None,
        }
    )
    pg_ms = port_ms(pg_port)
    result.append(
        {
            "name": "Postgres",
            "group": "base",
            "port": pg_port,
            "state": "up" if pg_ms is not None else "down",
            "responseMs": pg_ms,
        }
    )
    redis_ms = port_ms(redis_port)
    result.append(
        {
            "name": "Redis",
            "group": "base",
            "port": redis_port,
            "state": "up" if redis_ms is not None else "down",
            "responseMs": redis_ms,
        }
    )

    # Kit projects (reads only safe meta.env fields — never passwords).
    for meta in app_meta:
        name = meta["name"]
        app_type = meta["type"]
        if app_type == "imagem":
            app_type = "image"
        port = int(meta["port"]) if meta["port"].isdigit() else None
        domain = meta["domain"]
        if app_type == "static":
            state, ms = "static", None
        else:
            _, alive = pid_state(Path(f"{meta['dir']}.pid"))
            ms = health_ms(port) if alive else None
            if alive and ms is not None:
                state = "up"
            elif alive:
                state = "no-response"
            else:
                state = "down"
        usage = app_usage.get(name, {"cpu": 0.0, "memMb": 0.0, "processes": 0})
        req = _window(domain, now_epoch, 60) if domain else {
            "requests1min": 0,
            "errors1min": 0,
            "lastRequest": None,
        }
        result.append(
            {
                "name": name,
                "group": "app",
                "type": app_type,
                "port": port,
                "domain": domain,
                "state": state,
                "responseMs": ms,
                "enabled": meta["enabled"] == "1",
                "cpu": usage["cpu"],
                "memMb": usage["memMb"],
                "processes": usage["processes"],
                **req,
            }
        )
    return result


def backup_info() -> dict:
    def first_text(*names: str) -> str:
        for name in names:
            value = read_text(STATE_DIR / name).strip()
            if value:
                return value
        return ""

    last = first_text("backup.last", "backup.ultimo")

    def ts(*names: str) -> int:
        text = first_text(*names)
        try:
            return int(text)
        except ValueError:
            return 0

    local_ts = ts("backup.ok.local")
    remote_ts = ts("backup.ok.remote", "backup.ok.remoto")
    now = int(time.time())
    latest = max(local_ts, remote_ts)
    hours = round((now - latest) / 3600) if latest else None
    return {
        "lastDay": last or None,
        "localAt": local_ts or None,
        "remoteAt": remote_ts or None,
        "ageHours": hours,
        "ok": hours is not None and hours <= 48,
    }


def page_version() -> str:
    """Identity of the installed page (mtime + size): changes on every HTML deploy.
    The open dashboard compares it with the one it loaded and reloads itself when it differs."""
    try:
        st = (PANEL_DIR / "index.html").stat()
        return f"{st.st_mtime_ns}-{st.st_size}"
    except OSError:
        return ""


# Brasília time: the Fold's Android is in GMT (empty TZ in Termux) and
# Brazil has no daylight saving since 2019 — fixed UTC-3 is exact.
BR_OFFSET = -3 * 3600


def now_br() -> time.struct_time:
    return time.gmtime(time.time() + BR_OFFSET)


def collect() -> dict:
    now = now_br()
    global_env = read_env(VPS_HOME / "etc" / "global.env")
    core_list = cpu_cores()
    return {
        "epoch": int(time.time()),
        "page": page_version(),
        "clock": {
            "time": time.strftime("%H:%M", now),
            "date": time.strftime("%d/%m/%Y", now),
            "weekday": WEEKDAYS[now.tm_wday],
            "timezone": "America/Sao_Paulo (UTC-3)",
        },
        "system": system_info(),
        "battery": battery(),
        "cpu": {"usage": cpu_usage(core_list), "cores": core_list},
        "memory": memory(),
        "storage": storage(),
        "temperatures": temperatures(),
        "services": services(global_env),
        "backup": backup_info(),
        "processes": processes(),
    }


def write_stats(data: dict) -> None:
    PANEL_DIR.mkdir(parents=True, exist_ok=True)
    tmp = PANEL_DIR / "stats.json.tmp"
    tmp.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, PANEL_DIR / "stats.json")


# ------------------------------------------------------------------ fullscreen shortcut
# Manifest + icons: "Add to Home screen" in Chrome creates a shortcut that opens
# the dashboard in "fullscreen" display — with no address bar at all.
MANIFEST = {
    "name": "Fold Dashboard",
    "short_name": "Dashboard",
    "description": "Server stats on the Fold",
    "start_url": "/__vps/panel/",
    "scope": "/__vps/panel/",
    "display": "fullscreen",
    "orientation": "portrait",
    "background_color": "#000000",
    "theme_color": "#000000",
    "icons": [
        {"src": "icon-192.png", "sizes": "192x192", "type": "image/png", "purpose": "any maskable"},
        {"src": "icon-512.png", "sizes": "512x512", "type": "image/png", "purpose": "any maskable"},
    ],
}


def _png_icon(size: int) -> bytes:
    """Simple icon (amber clock on black) generated without dependencies."""
    import struct
    import zlib

    mid = (size - 1) / 2.0
    radius = size * 0.33
    width = max(2.0, size * 0.05)
    rows = []
    for y in range(size):
        line = bytearray([0])  # PNG filter 0
        dy = y - mid
        for x in range(size):
            dx = x - mid
            d = (dx * dx + dy * dy) ** 0.5
            amber = abs(d - radius) <= width * 0.5
            if not amber and abs(dx) <= width * 0.45 and -radius * 0.62 <= dy <= 0:
                amber = True
            if not amber and 0 <= dx <= radius * 0.45 and abs(dy) <= width * 0.45:
                amber = True
            line += b"\xff\xb4\x54\xff" if amber else b"\x00\x00\x00\xff"
        rows.append(bytes(line))
    raw = b"".join(rows)

    def block(tag: bytes, data: bytes) -> bytes:
        return (
            struct.pack(">I", len(data))
            + tag
            + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
        )

    return (
        b"\x89PNG\r\n\x1a\n"
        + block(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
        + block(b"IDAT", zlib.compress(raw, 9))
        + block(b"IEND", b"")
    )


def ensure_pwa() -> None:
    try:
        PANEL_DIR.mkdir(parents=True, exist_ok=True)
        (PANEL_DIR / "manifest.webmanifest").write_text(
            json.dumps(MANIFEST, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        for size in (192, 512):
            target = PANEL_DIR / f"icon-{size}.png"
            if not target.exists() or target.stat().st_size < 100:
                target.write_bytes(_png_icon(size))
    except OSError:
        pass



# ---------------------------------------------------------------- public status server
# The OLED dashboard also lives on a public hostname (e.g. status.example.com),
# behind a single generated access code instead of Basic Auth:
#  - GET / shows a login page (code only);
#  - POST /login checks the code (constant-time, 8 tries / 10 min per IP) and
#    sets an HttpOnly cookie whose value is an HMAC derived from the code
#    (changing the code invalidates every session);
#  - authenticated requests get the dashboard files and /__vps/stats.json.
# The server binds 127.0.0.1 only; the Cloudflare Tunnel is what exposes it.

_failures: dict[str, list[float]] = {}
_failures_lock = threading.Lock()


def log_auth_event(event: str, ip: str = "", detail: str = "") -> None:
    """Append-only log (no secrets) to diagnose repeated logins: event, ip, detail."""
    try:
        AUTH_LOG.parent.mkdir(parents=True, exist_ok=True)
        try:
            if AUTH_LOG.stat().st_size > 500_000:
                AUTH_LOG.replace(AUTH_LOG.with_suffix(".log.1"))
        except OSError:
            pass
        line = f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} {event} ip={ip or '-'} {detail}".rstrip()
        with AUTH_LOG.open("a", encoding="utf-8") as file_obj:
            file_obj.write(line + "\n")
    except OSError:
        pass

MIME = {
    ".html": "text/html; charset=utf-8",
    ".json": "application/json; charset=utf-8",
    ".webmanifest": "application/manifest+json; charset=utf-8",
    ".png": "image/png",
    ".svg": "image/svg+xml",
    ".ico": "image/x-icon",
}


def normalize_code(value: str) -> str:
    return re.sub(r"[\s-]+", "", value or "").upper()


def current_code() -> str:
    for path in (CODE_FILE, LEGACY_CODE_FILE):
        try:
            value = path.read_text(encoding="utf-8").strip()
            if value:
                return value
        except OSError:
            pass
    return ""


def session_token(code: str) -> str:
    key = normalize_code(code).encode("utf-8")
    return hmac.new(key, b"fold-dashboard-session-v1", hashlib.sha256).hexdigest()


def login_page(error: str = "") -> bytes:
    notice = f'<p class="error">{html.escape(error)}</p>' if error else ""
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="theme-color" content="#000000">
<meta name="color-scheme" content="dark">
<title>Fold Dashboard · Login</title>
<style>
  * {{ box-sizing: border-box; }}
  body {{ margin: 0; min-height: 100vh; display: grid; place-items: center; background: #000; color: #f5efea;
    font-family: ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; padding: 24px; }}
  main {{ width: 100%; max-width: 360px; }}
  .eyebrow {{ color: #ffb454; font-size: 11px; letter-spacing: .2em; text-transform: uppercase; font-weight: 600; }}
  h1 {{ margin: 10px 0 6px; font-size: 30px; letter-spacing: -0.03em; line-height: 1.1; }}
  p {{ margin: 0 0 22px; color: #9a909c; font-size: 14px; line-height: 1.5; }}
  label {{ display: block; font-size: 11px; letter-spacing: .14em; text-transform: uppercase; color: #625969;
    font-weight: 600; margin-bottom: 8px; }}
  input {{ width: 100%; height: 52px; border-radius: 14px; border: 1px solid #2a232f; background: #0b0a0d;
    color: #f5efea; font: inherit; font-size: 17px; letter-spacing: .06em; padding: 0 14px; outline: none; }}
  input:focus {{ border-color: #ffb454; }}
  .hidden {{ position: absolute; left: -9999px; width: 1px; height: 1px; opacity: 0; }}
  button {{ width: 100%; height: 50px; margin-top: 14px; border: 0; border-radius: 999px; background: #ffb454;
    color: #1a0f02; font: inherit; font-size: 16px; font-weight: 700; cursor: pointer; }}
  button:active {{ opacity: .85; }}
  .error {{ margin: 14px 0 0; padding: 10px 12px; border-radius: 10px; background: #2a1b21; color: #ff6f8f;
    font-size: 13px; }}
  .tip {{ margin-top: 18px; color: #625969; font-size: 12px; }}
</style>
</head>
<body>
<main>
  <div class="eyebrow">Fold Dashboard</div>
  <h1>Server stats</h1>
  <p>Enter the access code to open the dashboard. This browser stays signed in for 180 days.</p>
  <form method="post" action="/login">
    <input class="hidden" name="username" type="text" value="fold" autocomplete="username" tabindex="-1" aria-hidden="true">
    <label for="code">Access code</label>
    <input id="code" name="code" type="password" autocomplete="current-password" autocapitalize="characters"
           spellcheck="false" autofocus required placeholder="XXXX-XXXX-XXXX-XXXX-XXXX-XXXX">
    <button type="submit">Enter</button>
  </form>
  {notice}
  <p class="tip">The code is stored on the server in <code>~/vps/etc/panel.code</code>. Run <code>vpsctl panel access</code> there to see it again.</p>
</main>
</body>
</html>""".encode("utf-8")


class _Handler(BaseHTTPRequestHandler):
    server_version = "FoldDashboard/1.0"

    def log_message(self, _fmt: str, *_args: object) -> None:
        # Keep the log quiet: only failures matter, and they go to stderr below.
        return

    def _ip(self) -> str:
        raw = (
            self.headers.get("CF-Connecting-Ip")
            or self.headers.get("X-Forwarded-For")
            or self.client_address[0]
            or ""
        )
        return raw.split(",")[0].strip()

    def _https(self) -> bool:
        return self.headers.get("X-Forwarded-Proto", "").lower() == "https"

    def _authorized(self) -> bool:
        code = current_code()
        if not code:
            return False
        expected = session_token(code)
        raw = self.headers.get("Cookie", "")
        for part in raw.split(";"):
            name, _, value = part.strip().partition("=")
            if name == COOKIE_NAME:
                return hmac.compare_digest(value.strip(), expected)
        return False

    def _respond(
        self,
        status: int,
        body: bytes,
        content_type: str = "text/html; charset=utf-8",
        extra: dict[str, str] | None = None,
    ) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _redirect(self, location: str, extra: dict[str, str] | None = None) -> None:
        self.send_response(302)
        self.send_header("Location", location)
        self.send_header("Cache-Control", "no-store")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()

    def _cookie(self, code: str, max_age: int = COOKIE_MAX_AGE) -> str:
        cookie = (
            f"{COOKIE_NAME}={session_token(code)}; Path=/; HttpOnly; SameSite=Lax; Max-Age={max_age}"
        )
        if self._https():
            cookie += "; Secure"
        return cookie

    def _file(
        self, name: str, default_type: str | None = None, refresh_cookie: bool = False
    ) -> None:
        base = PANEL_DIR.resolve()
        target = (base / name).resolve()
        if target != base and base not in target.parents:
            return self._respond(404, b"not found", "text/plain; charset=utf-8")
        try:
            body = target.read_bytes()
        except OSError:
            return self._respond(404, b"not found", "text/plain; charset=utf-8")
        content_type = default_type or MIME.get(target.suffix, "application/octet-stream")
        extra: dict[str, str] | None = None
        if refresh_cookie:
            # Sliding session: every dashboard load pushes the expiry 180 days forward.
            current = current_code()
            if current:
                extra = {"Set-Cookie": self._cookie(current)}
        return self._respond(200, body, content_type, extra)

    def do_GET(self) -> None:  # noqa: N802 — BaseHTTPRequestHandler API
        path = urllib.parse.urlsplit(self.path).path
        if path == "/":
            if self._authorized():
                log_auth_event("root_ok", self._ip())
                return self._redirect("/__vps/panel/")
            log_auth_event("login_page", self._ip(), (self.headers.get("User-Agent") or "")[:90])
            return self._respond(200, login_page())
        if path == "/__vps/logout":
            cookie = f"{COOKIE_NAME}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0"
            if self._https():
                cookie += "; Secure"
            return self._redirect("/", {"Set-Cookie": cookie})
        # /__vps/panel/ is canonical; /__vps/tela/ is kept as a legacy alias.
        if path in ("/__vps/panel", "/__vps/panel/", "/__vps/tela", "/__vps/tela/"):
            if not self._authorized():
                log_auth_event("dashboard_unauth", self._ip())
                return self._redirect("/")
            log_auth_event("dashboard_ok", self._ip())
            return self._file("index.html", refresh_cookie=True)
        for prefix in ("/__vps/panel/", "/__vps/tela/"):
            if path.startswith(prefix):
                if not self._authorized():
                    return self._respond(401, b"unauthorized", "text/plain; charset=utf-8")
                name = path[len(prefix) :]
                if not name or "/" in name or "\\" in name or name.startswith("."):
                    return self._respond(404, b"not found", "text/plain; charset=utf-8")
                return self._file(name)
        if path == "/__vps/stats.json":
            if not self._authorized():
                return self._respond(
                    401, b'{"error":"unauthorized"}', "application/json; charset=utf-8"
                )
            return self._file("stats.json", "application/json; charset=utf-8")
        return self._respond(404, b"not found", "text/plain; charset=utf-8")

    def do_POST(self) -> None:  # noqa: N802 — BaseHTTPRequestHandler API
        path = urllib.parse.urlsplit(self.path).path
        if path != "/login":
            return self._respond(404, b"not found", "text/plain; charset=utf-8")
        try:
            size = min(int(self.headers.get("Content-Length") or 0), 4096)
        except ValueError:
            size = 0
        body = self.rfile.read(size).decode("utf-8", errors="ignore")
        submitted = (urllib.parse.parse_qs(body).get("code") or [""])[0]
        ip = self._ip()
        now = time.monotonic()
        with _failures_lock:
            marks = [t for t in _failures.get(ip, []) if now - t < FAILURE_WINDOW]
            _failures[ip] = marks
            if len(marks) >= MAX_FAILURES:
                log_auth_event("login_blocked", ip)
                return self._respond(
                    429, login_page("Too many attempts. Wait a few minutes and try again.")
                )
        current = current_code()
        if not current:
            return self._respond(503, login_page("Access code is not configured on the server."))
        if hmac.compare_digest(normalize_code(submitted), normalize_code(current)):
            with _failures_lock:
                _failures.pop(ip, None)
            log_auth_event("login_ok", ip)
            return self._redirect("/__vps/panel/", {"Set-Cookie": self._cookie(current)})
        with _failures_lock:
            _failures.setdefault(ip, []).append(now)
        log_auth_event("login_fail", ip)
        return self._respond(401, login_page("Wrong code. Check the code and try again."))


def start_public_server() -> None:
    if not current_code():
        return  # not published yet: no public listener
    try:
        server = ThreadingHTTPServer(("127.0.0.1", PANEL_PORT), _Handler)
    except OSError as error:
        print(
            f"vps-panel: public port {PANEL_PORT} unavailable: {error}",
            file=sys.stderr,
            flush=True,
        )
        return
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, name="panel-public", daemon=True)
    thread.start()
    print(f"vps-panel: public dashboard on 127.0.0.1:{PANEL_PORT}", flush=True)


def main() -> int:
    once = "--once" in sys.argv
    stop = False

    def on_signal(*_args: object) -> None:
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)
    ensure_pwa()
    if not once:
        start_public_server()

    while not stop:
        start = time.monotonic()
        try:
            write_stats(collect())
        except Exception as error:  # noqa: BLE001 — the dashboard must never crash because of one source
            print(f"vps-panel: {error}", file=sys.stderr, flush=True)
        if once:
            break
        elapsed = time.monotonic() - start
        time.sleep(max(0.2, INTERVAL - elapsed))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
