#!/usr/bin/env python3
"""Data collector for the local VPS dashboard (vpsctl tela).

Writes ~/vps/tela/stats.json every 2 s with what can be read on Android
without root: battery (termux-battery-status), temperatures (thermal zones),
cluster frequencies, CPU usage (top), memory (/proc/meminfo), disk
(statvfs), processes (ps), kit services (pidfiles + port) and backup.

The HTML dashboard (vps-tela.html) reads this JSON through Caddy at /__vps/stats.json.
Nothing here leaves to the internet: /__vps/* routes only exist on the local :8080.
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
TELA_DIR = VPS_HOME / "tela"
STATE_DIR = VPS_HOME / "state"
APPS_DIR = VPS_HOME / "apps"
INTERVALO = 2.0
# Public status server: the tunnel maps the status hostname straight to this
# loopback port; it only starts when ~/vps/etc/tela.code exists.
TELA_PORT = int(os.environ.get("TELA_PORT") or 8081)
CODE_FILE = VPS_HOME / "etc" / "tela.code"
AUTH_LOG = VPS_HOME / "logs" / "tela-auth.log"
COOKIE_NAME = "fold_dashboard"
COOKIE_MAX_AGE = 180 * 24 * 3600
MAX_FAILURES = 8
FAILURE_WINDOW = 600.0

DIAS = [
    "Monday",
    "Tuesday",
    "Wednesday",
    "Thursday",
    "Friday",
    "Saturday",
    "Sunday",
]

# Thermal zones we care about (the others belong to cameras/modems).
ZONAS = {
    "cpu-0-0-0": "CPU",
    "gpuss-0": "GPU",
    "ddr": "Memory",
    "battery": "Battery",
}


def ler_texto(caminho: Path) -> str:
    try:
        return caminho.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return ""


def ler_env(caminho: Path) -> dict[str, str]:
    """Read a KEY=VALUE file (global.env, meta.env) without executing anything."""
    dados: dict[str, str] = {}
    for linha in ler_texto(caminho).splitlines():
        linha = linha.strip()
        if not linha or linha.startswith("#") or "=" not in linha:
            continue
        chave, valor = linha.split("=", 1)
        dados[chave.strip()] = valor.strip().strip('"').strip("'")
    return dados


def rodar(*cmd: str, timeout: float = 2.5) -> str:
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


def pid_vivo(pid: int | None) -> bool:
    if not pid or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def ler_pid(caminho: Path) -> int | None:
    try:
        return int(ler_texto(caminho).strip())
    except ValueError:
        return None


def porta_ms(porta: int | None) -> float | None:
    """Connect to 127.0.0.1:port and return latency in ms (None = no response)."""
    if not porta:
        return None
    inicio = time.perf_counter()
    try:
        with socket.create_connection(("127.0.0.1", porta), timeout=0.35):
            return round((time.perf_counter() - inicio) * 1000, 1)
    except OSError:
        return None


# ---------------------------------------------------------------- sources

_ultima_bateria: dict | None = None
_bateria_em = 0.0


def bateria() -> dict | None:
    global _ultima_bateria, _bateria_em
    agora = time.monotonic()
    if _ultima_bateria is None or agora - _bateria_em > 4.0:
        saida = rodar("termux-battery-status", timeout=1.5)
        if saida.strip():
            try:
                _ultima_bateria = json.loads(saida)
                _bateria_em = agora
            except json.JSONDecodeError:
                pass
    if not _ultima_bateria:
        return None
    b = _ultima_bateria
    status = str(b.get("status") or "").upper()
    plug = str(b.get("plugged") or "").upper()
    status_texto = {
        "CHARGING": "Charging",
        "DISCHARGING": "On battery",
        "FULL": "Charged",
        "NOT_CHARGING": "Paused",
        "UNKNOWN": "—",
    }.get(status, status.title() or "—")
    plug_texto = {
        "PLUGGED_AC": "wall",
        "PLUGGED_USB": "USB",
        "PLUGGED_WIRELESS": "wireless",
        "UNPLUGGED": "unplugged",
    }.get(plug, plug.lower() or "")
    return {
        "percentual": b.get("percentage"),
        "status": status,
        "statusTexto": status_texto,
        "plugged": plug,
        "pluggedTexto": plug_texto,
        "carregando": plug != "UNPLUGGED",
        "temperatura": b.get("temperature"),
        "voltagem": round(b["voltage"] / 1000, 2) if isinstance(b.get("voltage"), (int, float)) else None,
        "correnteMa": round(b["current"] / 1000) if isinstance(b.get("current"), (int, float)) else None,
        "saude": b.get("health"),
    }


def temperaturas() -> list[dict]:
    base = Path("/sys/class/thermal")
    saida: list[dict] = []
    vistos: set[str] = set()
    for zona in sorted(base.glob("thermal_zone*")):
        tipo = ler_texto(zona / "type").strip()
        if tipo not in ZONAS or tipo in vistos:
            continue
        bruto = ler_texto(zona / "temp").strip()
        if not bruto:
            continue
        try:
            celsius = round(int(bruto) / 1000.0, 1)
        except ValueError:
            continue
        if -20 < celsius < 120:
            vistos.add(tipo)
            saida.append({"nome": ZONAS[tipo], "celsius": celsius})
    ordem = {"CPU": 0, "GPU": 1, "Memory": 2, "Battery": 3}
    saida.sort(key=lambda z: ordem.get(z["nome"], 9))
    return saida


_idle_anterior: dict[int, int] | None = None
_mono_anterior = 0.0
_uso_cache: list[dict] = []
_uso_cache_em = 0.0


def _idle_us(cpu: int) -> int | None:
    """Accumulated idle time of the core (sum of cpuidle states, in microseconds).
    /proc/stat is blocked on Android, but each core's cpuidle is readable."""
    base = Path(f"/sys/devices/system/cpu/cpu{cpu}/cpuidle")
    try:
        estados = [p for p in base.iterdir() if p.name.startswith("state")]
    except OSError:
        return None
    if not estados:
        return None
    total = 0
    for estado in estados:
        try:
            total += int((estado / "time").read_text().strip())
        except (OSError, ValueError):
            pass
    return total


def _freq_mhz(cpu: int) -> int | None:
    bruto = ler_texto(Path(f"/sys/devices/system/cpu/cpu{cpu}/cpufreq/scaling_cur_freq")).strip()
    if bruto.isdigit():
        return round(int(bruto) / 1000)
    return None


def _cpus() -> list[int]:
    base = Path("/sys/devices/system/cpu")
    cpus: list[int] = []
    for p in base.glob("cpu[0-9]*"):
        sufixo = re.sub(r"\D", "", p.name)
        if sufixo.isdigit():
            cpus.append(int(sufixo))
    return sorted(set(cpus))


def nucleos() -> list[dict]:
    """Usage (%) and frequency (MHz) of each core, calculated from the cpuidle delta
    since the previous sample. The first read does a short 0.25 s sample."""
    global _idle_anterior, _mono_anterior, _uso_cache, _uso_cache_em

    agora = time.monotonic()
    if _idle_anterior is None:
        _idle_anterior = {c: (_idle_us(c) or 0) for c in _cpus()}
        _mono_anterior = time.monotonic()
        time.sleep(0.25)
        agora = time.monotonic()
    # update the calculation every ~1 s (the loop is 2 s); between reads, return the cache
    if _uso_cache and agora - _uso_cache_em < 0.9:
        return [dict(n, mhz=_freq_mhz(n["cpu"])) for n in _uso_cache]

    dt_us = max(1.0, (agora - _mono_anterior) * 1_000_000)
    atuais = _idle_anterior
    saida: list[dict] = []
    for cpu in _cpus():
        idle = _idle_us(cpu)
        if idle is None:
            saida.append({"cpu": cpu, "uso": None, "mhz": _freq_mhz(cpu)})
            continue
        antes = atuais.get(cpu)
        prev = _idle_anterior.get(cpu)
        uso: float | None = None
        if prev is not None:
            delta = idle - prev
            uso = round(max(0.0, min(100.0, (1 - delta / dt_us) * 100)), 1)
        atuais[cpu] = idle
        saida.append({"cpu": cpu, "uso": uso, "mhz": _freq_mhz(cpu)})
    _idle_anterior = atuais
    _mono_anterior = agora
    _uso_cache = [{"cpu": n["cpu"], "uso": n["uso"]} for n in saida]
    _uso_cache_em = agora
    return saida


def uso_cpu(nucleos_lista: list[dict]) -> float | None:
    usos = [n["uso"] for n in nucleos_lista if isinstance(n.get("uso"), (int, float))]
    if not usos:
        return None
    return round(sum(usos) / len(usos), 1)


def memoria() -> dict:
    valores: dict[str, int] = {}
    for linha in ler_texto(Path("/proc/meminfo")).splitlines():
        partes = linha.split(":")
        if len(partes) == 2 and partes[1].strip().endswith("kB"):
            try:
                valores[partes[0]] = int(partes[1].strip().split()[0])
            except ValueError:
                pass
    total = valores.get("MemTotal", 0)
    disponivel = valores.get("MemAvailable", valores.get("MemFree", 0))
    usado = max(0, total - disponivel)
    return {
        "totalMb": round(total / 1024),
        "usadoMb": round(usado / 1024),
        "disponivelMb": round(disponivel / 1024),
        "percentual": round(usado / total * 100, 1) if total else 0,
    }


def armazenamento() -> dict:
    try:
        st = os.statvfs(VPS_HOME)
    except OSError:
        return {"totalGb": 0, "usadoGb": 0, "livreGb": 0, "percentual": 0}
    total = st.f_blocks * st.f_frsize
    livre = st.f_bavail * st.f_frsize
    usado = max(0, total - livre)
    gb = 1024**3
    return {
        "totalGb": round(total / gb),
        "usadoGb": round(usado / gb, 1),
        "livreGb": round(livre / gb),
        "percentual": round(usado / total * 100, 1) if total else 0,
    }


def sistema() -> dict:
    texto = rodar("uptime", timeout=1.0)
    uptime = ""
    m = re.search(r"up\s+(?:(\d+)\s+days?,\s*)?(?:(\d+):(\d+)|(\d+)\s+min)", texto)
    if m:
        dias = int(m.group(1) or 0)
        if m.group(2) is not None:
            horas, minutos = int(m.group(2)), int(m.group(3))
        else:
            horas, minutos = 0, int(m.group(4) or 0)
        partes = []
        if dias:
            partes.append(f"{dias} d")
        partes.append(f"{horas} h" if dias else f"{horas}h{minutos:02d}")
        uptime = " ".join(partes)
    loads: list[float] = []
    ml = re.search(r"load average[s]?:\s*([\d.]+),?\s*([\d.]+),?\s*([\d.]+)", texto)
    if ml:
        loads = [float(ml.group(i)) for i in (1, 2, 3)]
    nucleos = 0
    for linha in ler_texto(Path("/proc/cpuinfo")).splitlines():
        if linha.startswith("processor"):
            nucleos += 1
    return {"uptime": uptime, "load": loads, "nucleos": nucleos}


def processos(limite: int = 5) -> list[dict]:
    saida = rodar("ps", "-A", "-o", "pid,pcpu,rss,comm", timeout=1.5)
    itens: list[dict] = []
    ignorar = {"ps", "top", "sh", "bash", "sleep", "sort", "head", "cat", "grep", "python3", "vps-tela.py"}
    for linha in saida.splitlines()[1:]:
        partes = linha.split(None, 3)
        if len(partes) < 4:
            continue
        pid_txt, cpu_txt, rss_txt, comm = partes
        nome = os.path.basename(comm.strip())
        if nome in ignorar or not pid_txt.isdigit():
            continue
        # com.termux* are services of the Android app itself, not the server.
        if nome.startswith("com."):
            continue
        try:
            itens.append(
                {
                    "pid": int(pid_txt),
                    "nome": nome,
                    "cpu": float(cpu_txt),
                    "memMb": round(int(rss_txt) / 1024, 1),
                }
            )
        except ValueError:
            continue
    # Group processes with the same name (e.g. several "node") summing memory.
    agrupado: dict[str, dict] = {}
    for item in itens:
        atual = agrupado.get(item["nome"])
        if atual:
            atual["memMb"] = round(atual["memMb"] + item["memMb"], 1)
            atual["cpu"] = round(atual["cpu"] + item["cpu"], 1)
        else:
            agrupado[item["nome"]] = dict(item)
    lista = sorted(agrupado.values(), key=lambda x: x["memMb"], reverse=True)
    return lista[:limite]


# ------------------------------------------------------------------ usage per project
# The dashboard shows projects based on usage:
#  - requests: Caddy access log (JSON format), counted by Host;
#  - CPU and memory: sum of the processes in the container's proot tree;
#  - latency/state: GET /api/health of the project (fallback: TCP connect to the port).
LOG_ACESSO = VPS_HOME / "logs" / "caddy-access.log"
_log_offset = 0
_log_pedidos: dict[str, list[float]] = {}
_log_erros: dict[str, list[float]] = {}


def _ler_novos_pedidos() -> None:
    """Read only what was appended to the Caddy log since the last read."""
    global _log_offset
    try:
        tamanho = LOG_ACESSO.stat().st_size
    except OSError:
        return
    if tamanho < _log_offset:
        _log_offset = 0  # log rotated: start over
    if tamanho <= _log_offset:
        return
    try:
        with LOG_ACESSO.open("rb") as arquivo:
            arquivo.seek(_log_offset)
            bloco = arquivo.read(min(tamanho - _log_offset, 4 * 1024 * 1024))
    except OSError:
        return
    corte = bloco.rfind(b"\n")
    if corte < 0:
        return
    completo = bloco[: corte + 1]
    _log_offset += len(completo)
    agora = time.time()
    for linha in completo.splitlines():
        texto = linha.decode("utf-8", errors="ignore").strip()
        if not texto.startswith("{"):
            continue  # old lines in console format (before switching to json)
        try:
            item = json.loads(texto)
        except json.JSONDecodeError:
            continue
        if not str(item.get("logger", "")).endswith("http.log.access"):
            continue
        pedido = item.get("request") or {}
        host = str(pedido.get("host") or "").split(":")[0].lower()
        if not host:
            continue
        ts = item.get("ts")
        quando = float(ts) if isinstance(ts, (int, float)) else agora
        _log_pedidos.setdefault(host, []).append(quando)
        try:
            if int(item.get("status") or 0) >= 500:
                _log_erros.setdefault(host, []).append(quando)
        except (TypeError, ValueError):
            pass
    limite = agora - 120
    for host, lista in list(_log_pedidos.items()):
        if not lista or lista[-1] < limite:
            _log_pedidos.pop(host, None)
        elif lista[0] < limite:
            _log_pedidos[host] = [t for t in lista if t >= limite]
    for host, lista in list(_log_erros.items()):
        filtrada = [t for t in lista if t >= limite]
        if filtrada:
            _log_erros[host] = filtrada
        else:
            _log_erros.pop(host, None)


_ticks_hz = os.sysconf("SC_CLK_TCK") if hasattr(os, "sysconf") else 100
_cpu_anterior: dict[str, tuple[int, float]] = {}


def _tabela_ps() -> tuple[dict[int, dict], dict[int, list[int]]]:
    saida = rodar("ps", "-A", "-o", "pid,ppid,rss,args", timeout=1.5)
    procs: dict[int, dict] = {}
    for linha in saida.splitlines()[1:]:
        partes = linha.strip().split(None, 3)
        if len(partes) < 4:
            continue
        pid_txt, ppid_txt, rss_txt, args = partes
        if not (pid_txt.isdigit() and ppid_txt.isdigit() and rss_txt.isdigit()):
            continue
        procs[int(pid_txt)] = {"ppid": int(ppid_txt), "rss_kb": int(rss_txt), "args": args}
    filhos: dict[int, list[int]] = {}
    for pid, p in procs.items():
        filhos.setdefault(p["ppid"], []).append(pid)
    return procs, filhos


def _descendentes(raiz: int, filhos: dict[int, list[int]]) -> list[int]:
    pilha = [raiz]
    vistos: list[int] = []
    while pilha:
        p = pilha.pop()
        vistos.append(p)
        pilha.extend(filhos.get(p, []))
    return vistos


def _cpu_ticks(pid: int) -> int | None:
    try:
        texto = Path(f"/proc/{pid}/stat").read_text()
        pos = texto.rfind(")")
        if pos < 0:
            return None
        campos = texto[pos + 2 :].split()
        return int(campos[11]) + int(campos[12])
    except (OSError, ValueError, IndexError):
        return None


def _uso_projetos(apps: list[dict[str, str]]) -> dict[str, dict]:
    """Instant CPU (%), memory (MB) and process count for each container."""
    procs, filhos = _tabela_ps()
    agora = time.monotonic()
    resultado: dict[str, dict] = {}
    for app in apps:
        nome = app["nome"]
        alias = app.get("alias") or f"vps-{nome}"
        if app.get("tipo") == "static":
            resultado[nome] = {"cpu": 0.0, "memMb": 0.0, "processos": 0}
            continue
        raizes = [
            pid
            for pid, p in procs.items()
            if "proot" in p["args"] and f"containers/{alias}/" in p["args"]
        ]
        if not raizes:
            _cpu_anterior.pop(nome, None)
            resultado[nome] = {"cpu": 0.0, "memMb": 0.0, "processos": 0}
            continue
        pids: set[int] = set()
        for raiz in raizes:
            pids.update(_descendentes(raiz, filhos))
        mem_mb = round(sum(procs[p]["rss_kb"] for p in pids if p in procs) / 1024, 1)
        ticks = sum((_cpu_ticks(p) or 0) for p in pids)
        cpu = 0.0
        anterior = _cpu_anterior.get(nome)
        if anterior is not None:
            dt = agora - anterior[1]
            if dt > 0.1:
                cpu = round(max(0.0, (ticks - anterior[0]) / _ticks_hz / dt * 100), 1)
        _cpu_anterior[nome] = (ticks, agora)
        resultado[nome] = {"cpu": cpu, "memMb": mem_mb, "processos": len(pids)}
    return resultado


def health_ms(porta: int | None) -> float | None:
    """Latency of GET /api/health (project contract); if absent, TCP on the port."""
    if not porta:
        return None
    inicio = time.perf_counter()
    try:
        pedido = urllib.request.Request(f"http://127.0.0.1:{porta}/api/health", method="GET")
        with urllib.request.urlopen(pedido, timeout=0.5) as resp:
            if resp.status == 200:
                return round((time.perf_counter() - inicio) * 1000, 1)
    except Exception:  # noqa: BLE001 — project without /api/health or down
        pass
    return porta_ms(porta)


def _janela(host: str, agora: float, segundos: int) -> dict:
    dominio = host.lower()
    limite = agora - segundos
    pedidos = [t for t in _log_pedidos.get(dominio, []) if t >= limite]
    erros = [t for t in _log_erros.get(dominio, []) if t >= limite]
    todos = _log_pedidos.get(dominio, [])
    return {
        "requisicoes1min": len(pedidos),
        "erros1min": len(erros),
        "ultimaRequisicao": int(max(todos)) if todos else None,
    }


def servicos(glob: dict[str, str]) -> list[dict]:
    edge_porta = int(glob.get("EDGE_HTTP_PORT") or 8080)
    pg_porta = int(glob.get("PG_PORT") or 5432)
    redis_porta = int(glob.get("REDIS_PORT") or 6379)

    lista: list[dict] = []
    _ler_novos_pedidos()
    agora_epoch = time.time()

    # project metadata first, to compute usage (processes + log) in bulk
    metas_apps: list[dict[str, str]] = []
    if APPS_DIR.is_dir():
        for pasta in sorted(APPS_DIR.iterdir()):
            if not pasta.is_dir():
                continue
            meta = ler_env(pasta / "meta.env")
            if not meta:
                continue
            metas_apps.append(
                {
                    "dir": pasta.name,
                    "nome": meta.get("NOME") or pasta.name,
                    "tipo": meta.get("TIPO") or "?",
                    "porta": meta.get("PORT") or "",
                    "dominio": meta.get("DOMAIN") or "",
                    "alias": meta.get("ALIAS") or "",
                    "habilitado": meta.get("ENABLED", "1"),
                }
            )
    uso_apps = _uso_projetos(metas_apps)

    def pid_estado(arquivo: Path) -> tuple[int | None, bool]:
        pid = ler_pid(STATE_DIR / arquivo)
        return pid, pid_vivo(pid)

    # Edge and shared databases
    _, caddy_vivo = pid_estado(Path("caddy.pid"))
    lista.append(
        {
            "nome": "Caddy",
            "grupo": "base",
            "porta": edge_porta,
            "estado": "up" if caddy_vivo else "down",
            "respostaMs": porta_ms(edge_porta) if caddy_vivo else None,
        }
    )
    _, tunel_vivo = pid_estado(Path("cloudflared.pid"))
    lista.append(
        {
            "nome": "Cloudflare Tunnel",
            "grupo": "base",
            "estado": "up" if tunel_vivo else "down",
            "respostaMs": None,
        }
    )
    _, ts_vivo = pid_estado(Path("tailscaled.pid"))
    lista.append(
        {
            "nome": "Tailscale",
            "grupo": "base",
            "estado": "up" if ts_vivo else "down",
            "respostaMs": None,
        }
    )
    pg_ms = porta_ms(pg_porta)
    lista.append(
        {
            "nome": "Postgres",
            "grupo": "base",
            "porta": pg_porta,
            "estado": "up" if pg_ms is not None else "down",
            "respostaMs": pg_ms,
        }
    )
    redis_ms = porta_ms(redis_porta)
    lista.append(
        {
            "nome": "Redis",
            "grupo": "base",
            "porta": redis_porta,
            "estado": "up" if redis_ms is not None else "down",
            "respostaMs": redis_ms,
        }
    )

    # Kit projects (reads only safe meta.env fields — never passwords).
    for meta in metas_apps:
        nome = meta["nome"]
        tipo = meta["tipo"]
        porta = int(meta["porta"]) if meta["porta"].isdigit() else None
        dominio = meta["dominio"]
        if tipo == "static":
            estado, ms = "static", None
        else:
            _, vivo = pid_estado(Path(f"{meta['dir']}.pid"))
            ms = health_ms(porta) if vivo else None
            if vivo and ms is not None:
                estado = "up"
            elif vivo:
                estado = "no-response"
            else:
                estado = "down"
        uso = uso_apps.get(nome, {"cpu": 0.0, "memMb": 0.0, "processos": 0})
        req = _janela(dominio, agora_epoch, 60) if dominio else {
            "requisicoes1min": 0,
            "erros1min": 0,
            "ultimaRequisicao": None,
        }
        lista.append(
            {
                "nome": nome,
                "grupo": "app",
                "tipo": tipo,
                "porta": porta,
                "dominio": dominio,
                "estado": estado,
                "respostaMs": ms,
                "habilitado": meta["habilitado"] == "1",
                "cpu": uso["cpu"],
                "memMb": uso["memMb"],
                "processos": uso["processos"],
                **req,
            }
        )
    return lista


def backup() -> dict:
    ultimo = ler_texto(STATE_DIR / "backup.ultimo").strip()

    def ts(arquivo: str) -> int:
        try:
            return int(ler_texto(STATE_DIR / arquivo).strip())
        except ValueError:
            return 0

    local_ts = ts("backup.ok.local")
    remoto_ts = ts("backup.ok.remoto")
    agora = int(time.time())
    recente = max(local_ts, remoto_ts)
    horas = round((agora - recente) / 3600) if recente else None
    return {
        "ultimoDia": ultimo or None,
        "localEm": local_ts or None,
        "remotoEm": remoto_ts or None,
        "idadeHoras": horas,
        "ok": horas is not None and horas <= 48,
    }


def versao_pagina() -> str:
    """Identity of the installed page (mtime + size): changes on every HTML deploy.
    The open dashboard compares it with the one it loaded and reloads itself when it differs."""
    try:
        st = (TELA_DIR / "index.html").stat()
        return f"{st.st_mtime_ns}-{st.st_size}"
    except OSError:
        return ""


# Brasília time: the Fold's Android is in GMT (empty TZ in Termux) and
# Brazil has no daylight saving since 2019 — fixed UTC-3 is exact.
FUSO_BR = -3 * 3600


def agora_br() -> time.struct_time:
    return time.gmtime(time.time() + FUSO_BR)


def coletar() -> dict:
    agora = agora_br()
    glob = ler_env(VPS_HOME / "etc" / "global.env")
    lista_nucleos = nucleos()
    return {
        "epoch": int(time.time()),
        "pagina": versao_pagina(),
        "relogio": {
            "hora": time.strftime("%H:%M", agora),
            "data": time.strftime("%d/%m/%Y", agora),
            "diaSemana": DIAS[agora.tm_wday],
            "fuso": "America/Sao_Paulo (UTC-3)",
        },
        "sistema": sistema(),
        "bateria": bateria(),
        "cpu": {"uso": uso_cpu(lista_nucleos), "nucleos": lista_nucleos},
        "memoria": memoria(),
        "armazenamento": armazenamento(),
        "temperaturas": temperaturas(),
        "servicos": servicos(glob),
        "backup": backup(),
        "processos": processos(),
    }


def escrever(dados: dict) -> None:
    TELA_DIR.mkdir(parents=True, exist_ok=True)
    temporario = TELA_DIR / "stats.json.tmp"
    temporario.write_text(json.dumps(dados, ensure_ascii=False), encoding="utf-8")
    os.replace(temporario, TELA_DIR / "stats.json")


# ------------------------------------------------------------------ fullscreen shortcut
# Manifest + icons: "Add to Home screen" in Chrome creates a shortcut that opens
# the dashboard in "fullscreen" display — with no address bar at all.
MANIFEST = {
    "name": "Fold Dashboard",
    "short_name": "Dashboard",
    "description": "Server stats on the Fold",
    "start_url": "/__vps/tela/",
    "scope": "/__vps/tela/",
    "display": "fullscreen",
    "orientation": "portrait",
    "background_color": "#000000",
    "theme_color": "#000000",
    "icons": [
        {"src": "icon-192.png", "sizes": "192x192", "type": "image/png", "purpose": "any maskable"},
        {"src": "icon-512.png", "sizes": "512x512", "type": "image/png", "purpose": "any maskable"},
    ],
}


def _png_icone(tamanho: int) -> bytes:
    """Simple icon (amber clock on black) generated without dependencies."""
    import struct
    import zlib

    meio = (tamanho - 1) / 2.0
    raio = tamanho * 0.33
    larg = max(2.0, tamanho * 0.05)
    linhas = []
    for y in range(tamanho):
        linha = bytearray([0])  # PNG filter 0
        dy = y - meio
        for x in range(tamanho):
            dx = x - meio
            d = (dx * dx + dy * dy) ** 0.5
            amber = abs(d - raio) <= larg * 0.5
            if not amber and abs(dx) <= larg * 0.45 and -raio * 0.62 <= dy <= 0:
                amber = True
            if not amber and 0 <= dx <= raio * 0.45 and abs(dy) <= larg * 0.45:
                amber = True
            linha += b"\xff\xb4\x54\xff" if amber else b"\x00\x00\x00\xff"
        linhas.append(bytes(linha))
    bruto = b"".join(linhas)

    def bloco(tag: bytes, dados: bytes) -> bytes:
        return (
            struct.pack(">I", len(dados))
            + tag
            + dados
            + struct.pack(">I", zlib.crc32(tag + dados) & 0xFFFFFFFF)
        )

    return (
        b"\x89PNG\r\n\x1a\n"
        + bloco(b"IHDR", struct.pack(">IIBBBBB", tamanho, tamanho, 8, 6, 0, 0, 0))
        + bloco(b"IDAT", zlib.compress(bruto, 9))
        + bloco(b"IEND", b"")
    )


def garantir_pwa() -> None:
    try:
        TELA_DIR.mkdir(parents=True, exist_ok=True)
        (TELA_DIR / "manifest.webmanifest").write_text(
            json.dumps(MANIFEST, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        for tamanho in (192, 512):
            alvo = TELA_DIR / f"icon-{tamanho}.png"
            if not alvo.exists() or alvo.stat().st_size < 100:
                alvo.write_bytes(_png_icone(tamanho))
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

_falhas: dict[str, list[float]] = {}
_falhas_lock = threading.Lock()


def registrar_acesso(evento: str, ip: str = "", detalhe: str = "") -> None:
    """Append-only log (no secrets) to diagnose repeated logins: event, ip, detail."""
    try:
        AUTH_LOG.parent.mkdir(parents=True, exist_ok=True)
        try:
            if AUTH_LOG.stat().st_size > 500_000:
                AUTH_LOG.replace(AUTH_LOG.with_suffix(".log.1"))
        except OSError:
            pass
        linha = f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} {evento} ip={ip or '-'} {detalhe}".rstrip()
        with AUTH_LOG.open("a", encoding="utf-8") as arquivo:
            arquivo.write(linha + "\n")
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


def codigo_normalizado(valor: str) -> str:
    return re.sub(r"[\s-]+", "", valor or "").upper()


def codigo_atual() -> str:
    try:
        return CODE_FILE.read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def token_sessao(codigo: str) -> str:
    chave = codigo_normalizado(codigo).encode("utf-8")
    return hmac.new(chave, b"fold-dashboard-session-v1", hashlib.sha256).hexdigest()


def pagina_login(erro: str = "") -> bytes:
    aviso = f'<p class="erro">{html.escape(erro)}</p>' if erro else ""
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
  .oculto {{ position: absolute; left: -9999px; width: 1px; height: 1px; opacity: 0; }}
  button {{ width: 100%; height: 50px; margin-top: 14px; border: 0; border-radius: 999px; background: #ffb454;
    color: #1a0f02; font: inherit; font-size: 16px; font-weight: 700; cursor: pointer; }}
  button:active {{ opacity: .85; }}
  .erro {{ margin: 14px 0 0; padding: 10px 12px; border-radius: 10px; background: #2a1b21; color: #ff6f8f;
    font-size: 13px; }}
  .dica {{ margin-top: 18px; color: #625969; font-size: 12px; }}
</style>
</head>
<body>
<main>
  <div class="eyebrow">Fold Dashboard</div>
  <h1>Server stats</h1>
  <p>Enter the access code to open the dashboard. This browser stays signed in for 180 days.</p>
  <form method="post" action="/login">
    <input class="oculto" name="username" type="text" value="fold" autocomplete="username" tabindex="-1" aria-hidden="true">
    <label for="code">Access code</label>
    <input id="code" name="code" type="password" autocomplete="current-password" autocapitalize="characters"
           spellcheck="false" autofocus required placeholder="XXXX-XXXX-XXXX-XXXX-XXXX-XXXX">
    <button type="submit">Enter</button>
  </form>
  {aviso}
  <p class="dica">The code is stored on the server in <code>~/vps/etc/tela.code</code>. Run <code>vpsctl tela acesso</code> there to see it again.</p>
</main>
</body>
</html>""".encode("utf-8")


class _Handler(BaseHTTPRequestHandler):
    server_version = "FoldDashboard/1.0"

    def log_message(self, _fmt: str, *_args: object) -> None:
        # Keep the log quiet: only failures matter, and they go to stderr below.
        return

    def _ip(self) -> str:
        bruto = (
            self.headers.get("CF-Connecting-Ip")
            or self.headers.get("X-Forwarded-For")
            or self.client_address[0]
            or ""
        )
        return bruto.split(",")[0].strip()

    def _https(self) -> bool:
        return self.headers.get("X-Forwarded-Proto", "").lower() == "https"

    def _autorizado(self) -> bool:
        codigo = codigo_atual()
        if not codigo:
            return False
        esperado = token_sessao(codigo)
        bruto = self.headers.get("Cookie", "")
        for parte in bruto.split(";"):
            nome, _, valor = parte.strip().partition("=")
            if nome == COOKIE_NAME:
                return hmac.compare_digest(valor.strip(), esperado)
        return False

    def _responder(
        self,
        status: int,
        corpo: bytes,
        tipo: str = "text/html; charset=utf-8",
        extra: dict[str, str] | None = None,
    ) -> None:
        self.send_response(status)
        self.send_header("Content-Type", tipo)
        self.send_header("Content-Length", str(len(corpo)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        for chave, valor in (extra or {}).items():
            self.send_header(chave, valor)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(corpo)

    def _redir(self, destino: str, extra: dict[str, str] | None = None) -> None:
        self.send_response(302)
        self.send_header("Location", destino)
        self.send_header("Cache-Control", "no-store")
        for chave, valor in (extra or {}).items():
            self.send_header(chave, valor)
        self.end_headers()

    def _cookie(self, codigo: str, max_age: int = COOKIE_MAX_AGE) -> str:
        cookie = (
            f"{COOKIE_NAME}={token_sessao(codigo)}; Path=/; HttpOnly; SameSite=Lax; Max-Age={max_age}"
        )
        if self._https():
            cookie += "; Secure"
        return cookie

    def _arquivo(
        self, nome: str, tipo_padrao: str | None = None, renovar_cookie: bool = False
    ) -> None:
        base = TELA_DIR.resolve()
        alvo = (base / nome).resolve()
        if alvo != base and base not in alvo.parents:
            return self._responder(404, b"not found", "text/plain; charset=utf-8")
        try:
            corpo = alvo.read_bytes()
        except OSError:
            return self._responder(404, b"not found", "text/plain; charset=utf-8")
        tipo = tipo_padrao or MIME.get(alvo.suffix, "application/octet-stream")
        extra: dict[str, str] | None = None
        if renovar_cookie:
            # Sliding session: every dashboard load pushes the expiry 180 days forward.
            atual = codigo_atual()
            if atual:
                extra = {"Set-Cookie": self._cookie(atual)}
        return self._responder(200, corpo, tipo, extra)

    def do_GET(self) -> None:  # noqa: N802 — BaseHTTPRequestHandler API
        caminho = urllib.parse.urlsplit(self.path).path
        if caminho == "/":
            if self._autorizado():
                registrar_acesso("root_ok", self._ip())
                return self._redir("/__vps/tela/")
            registrar_acesso("login_page", self._ip(), (self.headers.get("User-Agent") or "")[:90])
            return self._responder(200, pagina_login())
        if caminho == "/__vps/logout":
            cookie = f"{COOKIE_NAME}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0"
            if self._https():
                cookie += "; Secure"
            return self._redir("/", {"Set-Cookie": cookie})
        if caminho in ("/__vps/tela", "/__vps/tela/"):
            if not self._autorizado():
                registrar_acesso("dashboard_unauth", self._ip())
                return self._redir("/")
            registrar_acesso("dashboard_ok", self._ip())
            return self._arquivo("index.html", renovar_cookie=True)
        if caminho.startswith("/__vps/tela/"):
            if not self._autorizado():
                return self._responder(401, b"unauthorized", "text/plain; charset=utf-8")
            nome = caminho[len("/__vps/tela/") :]
            if not nome or "/" in nome or "\\" in nome or nome.startswith("."):
                return self._responder(404, b"not found", "text/plain; charset=utf-8")
            return self._arquivo(nome)
        if caminho == "/__vps/stats.json":
            if not self._autorizado():
                return self._responder(
                    401, b'{"error":"unauthorized"}', "application/json; charset=utf-8"
                )
            return self._arquivo("stats.json", "application/json; charset=utf-8")
        return self._responder(404, b"not found", "text/plain; charset=utf-8")

    def do_POST(self) -> None:  # noqa: N802 — BaseHTTPRequestHandler API
        caminho = urllib.parse.urlsplit(self.path).path
        if caminho != "/login":
            return self._responder(404, b"not found", "text/plain; charset=utf-8")
        try:
            tamanho = min(int(self.headers.get("Content-Length") or 0), 4096)
        except ValueError:
            tamanho = 0
        corpo = self.rfile.read(tamanho).decode("utf-8", errors="ignore")
        digitado = (urllib.parse.parse_qs(corpo).get("code") or [""])[0]
        ip = self._ip()
        agora = time.monotonic()
        with _falhas_lock:
            marcas = [t for t in _falhas.get(ip, []) if agora - t < FAILURE_WINDOW]
            _falhas[ip] = marcas
            if len(marcas) >= MAX_FAILURES:
                registrar_acesso("login_blocked", ip)
                return self._responder(
                    429, pagina_login("Too many attempts. Wait a few minutes and try again.")
                )
        atual = codigo_atual()
        if not atual:
            return self._responder(503, pagina_login("Access code is not configured on the server."))
        if hmac.compare_digest(codigo_normalizado(digitado), codigo_normalizado(atual)):
            with _falhas_lock:
                _falhas.pop(ip, None)
            registrar_acesso("login_ok", ip)
            return self._redir("/__vps/tela/", {"Set-Cookie": self._cookie(atual)})
        with _falhas_lock:
            _falhas.setdefault(ip, []).append(agora)
        registrar_acesso("login_fail", ip)
        return self._responder(401, pagina_login("Wrong code. Check the code and try again."))


def iniciar_servidor_publico() -> None:
    if not codigo_atual():
        return  # not published yet: no public listener
    try:
        servidor = ThreadingHTTPServer(("127.0.0.1", TELA_PORT), _Handler)
    except OSError as erro:
        print(
            f"vps-tela: public port {TELA_PORT} unavailable: {erro}",
            file=sys.stderr,
            flush=True,
        )
        return
    servidor.daemon_threads = True
    fio = threading.Thread(target=servidor.serve_forever, name="tela-public", daemon=True)
    fio.start()
    print(f"vps-tela: public dashboard on 127.0.0.1:{TELA_PORT}", flush=True)


def principal() -> int:
    uma_vez = "--once" in sys.argv
    parar = False

    def ao_sinal(*_args: object) -> None:
        nonlocal parar
        parar = True

    signal.signal(signal.SIGTERM, ao_sinal)
    signal.signal(signal.SIGINT, ao_sinal)
    garantir_pwa()
    if not uma_vez:
        iniciar_servidor_publico()

    while not parar:
        inicio = time.monotonic()
        try:
            escrever(coletar())
        except Exception as erro:  # noqa: BLE001 — the dashboard must never crash because of one source
            print(f"vps-tela: {erro}", file=sys.stderr, flush=True)
        if uma_vez:
            break
        gasto = time.monotonic() - inicio
        time.sleep(max(0.2, INTERVALO - gasto))
    return 0


if __name__ == "__main__":
    raise SystemExit(principal())
