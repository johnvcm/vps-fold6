#!/usr/bin/env python3
"""Coletor do painel local do VPS (vpsctl tela).

Escreve ~/vps/tela/stats.json a cada 2 s com o que dá para ler no Android
sem root: bateria (termux-battery-status), temperaturas (thermal zones),
frequências dos clusters, uso de CPU (top), memória (/proc/meminfo), disco
(statvfs), processos (ps), serviços do kit (pidfiles + porta) e backup.

O painel HTML (vps-tela.html) lê esse JSON pelo Caddy em /__vps/stats.json.
Nada daqui sai para a internet: as rotas /__vps/* só existem no :8080 local.
"""
from __future__ import annotations

import json
import os
import re
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path

VPS_HOME = Path(os.environ.get("VPS_HOME") or (Path.home() / "vps")).resolve()
TELA_DIR = VPS_HOME / "tela"
STATE_DIR = VPS_HOME / "state"
APPS_DIR = VPS_HOME / "apps"
INTERVALO = 2.0

DIAS = [
    "segunda-feira",
    "terça-feira",
    "quarta-feira",
    "quinta-feira",
    "sexta-feira",
    "sábado",
    "domingo",
]

# Zonas térmicas que interessam (as outras são de câmera/modems).
ZONAS = {
    "cpu-0-0-0": "CPU",
    "gpuss-0": "GPU",
    "ddr": "Memória",
    "battery": "Bateria",
}


def ler_texto(caminho: Path) -> str:
    try:
        return caminho.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return ""


def ler_env(caminho: Path) -> dict[str, str]:
    """Lê um arquivo KEY=VALUE (global.env, meta.env) sem executar nada."""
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
    """Conecta em 127.0.0.1:porta e devolve a latência em ms (None = não responde)."""
    if not porta:
        return None
    inicio = time.perf_counter()
    try:
        with socket.create_connection(("127.0.0.1", porta), timeout=0.35):
            return round((time.perf_counter() - inicio) * 1000, 1)
    except OSError:
        return None


# ---------------------------------------------------------------- fontes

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
        "CHARGING": "Carregando",
        "DISCHARGING": "Na bateria",
        "FULL": "Carregada",
        "NOT_CHARGING": "Pausada",
        "UNKNOWN": "—",
    }.get(status, status.title() or "—")
    plug_texto = {
        "PLUGGED_AC": "tomada",
        "PLUGGED_USB": "USB",
        "PLUGGED_WIRELESS": "sem fio",
        "UNPLUGGED": "sem cabo",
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
    ordem = {"CPU": 0, "GPU": 1, "Memória": 2, "Bateria": 3}
    saida.sort(key=lambda z: ordem.get(z["nome"], 9))
    return saida


def frequencias() -> list[dict]:
    base = Path("/sys/devices/system/cpu/cpufreq")
    saida: list[dict] = []
    for policy in sorted(base.glob("policy*"), key=lambda p: int(re.sub(r"\D", "", p.name) or 0)):
        atual = ler_texto(policy / "scaling_cur_freq").strip()
        maximo = ler_texto(policy / "cpuinfo_max_freq").strip()
        if not atual.isdigit():
            continue
        cpu = re.sub(r"\D", "", policy.name) or "0"
        saida.append(
            {
                "policy": policy.name,
                "cpu": int(cpu),
                "mhz": round(int(atual) / 1000),
                "maxMhz": round(int(maximo) / 1000) if maximo.isdigit() else None,
            }
        )
    return saida


def uso_cpu() -> float | None:
    """Uso percentual (0–100) a partir da segunda amostra do top (a primeira é média desde o boot)."""
    saida = rodar("top", "-b", "-n", "2", "-d", "0.3", timeout=3.0)
    linhas = [l for l in saida.splitlines() if "%cpu" in l and "%idle" in l]
    if not linhas:
        return None
    m_total = re.search(r"(\d+(?:\.\d+)?)%cpu", linhas[-1])
    m_idle = re.search(r"(\d+(?:\.\d+)?)%idle", linhas[-1])
    if not m_total or not m_idle:
        return None
    total = float(m_total.group(1))
    idle = float(m_idle.group(1))
    if total <= 0:
        return None
    return round(max(0.0, min(100.0, (1 - idle / total) * 100)), 1)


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
    ignorar = {"ps", "top", "sh", "bash", "sleep", "sort", "head", "cat", "grep"}
    for linha in saida.splitlines()[1:]:
        partes = linha.split(None, 3)
        if len(partes) < 4:
            continue
        pid_txt, cpu_txt, rss_txt, comm = partes
        nome = os.path.basename(comm.strip())
        if nome in ignorar or not pid_txt.isdigit():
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
    # Agrupa processos com o mesmo nome (ex.: vários "node") somando memória.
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


def servicos(glob: dict[str, str]) -> list[dict]:
    edge_porta = int(glob.get("EDGE_HTTP_PORT") or 8080)
    pg_porta = int(glob.get("PG_PORT") or 5432)
    redis_porta = int(glob.get("REDIS_PORT") or 6379)

    lista: list[dict] = []

    def pid_estado(arquivo: Path) -> tuple[int | None, bool]:
        pid = ler_pid(STATE_DIR / arquivo)
        return pid, pid_vivo(pid)

    # Borda e bases compartilhadas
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
            "nome": "Túnel Cloudflare",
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

    # Projetos do kit (lê só os campos seguros do meta.env — nunca senha).
    if APPS_DIR.is_dir():
        for pasta in sorted(APPS_DIR.iterdir()):
            if not pasta.is_dir():
                continue
            meta = ler_env(pasta / "meta.env")
            if not meta:
                continue
            nome = meta.get("NOME") or pasta.name
            tipo = meta.get("TIPO") or "?"
            porta_txt = meta.get("PORT") or ""
            porta = int(porta_txt) if porta_txt.isdigit() else None
            dominio = meta.get("DOMAIN") or ""
            if tipo == "static":
                estado, ms = "estatico", None
            else:
                pid, vivo = pid_estado(Path(f"{pasta.name}.pid"))
                ms = porta_ms(porta) if vivo else None
                if vivo and ms is not None:
                    estado = "up"
                elif vivo:
                    estado = "sem-resposta"
                else:
                    estado = "down"
            lista.append(
                {
                    "nome": nome,
                    "grupo": "app",
                    "tipo": tipo,
                    "porta": porta,
                    "dominio": dominio,
                    "estado": estado,
                    "respostaMs": ms,
                    "habilitado": meta.get("ENABLED", "1") == "1",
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
    """Identidade da página instalada (mtime + tamanho): muda a cada deploy do HTML.
    O painel aberto compara com a que carregou e se recarrega sozinho quando difere."""
    try:
        st = (TELA_DIR / "index.html").stat()
        return f"{st.st_mtime_ns}-{st.st_size}"
    except OSError:
        return ""


def coletar() -> dict:
    agora = time.localtime()
    glob = ler_env(VPS_HOME / "etc" / "global.env")
    return {
        "epoch": int(time.time()),
        "pagina": versao_pagina(),
        "relogio": {
            "hora": time.strftime("%H:%M", agora),
            "data": time.strftime("%d/%m/%Y", agora),
            "diaSemana": DIAS[agora.tm_wday],
        },
        "sistema": sistema(),
        "bateria": bateria(),
        "cpu": {"uso": uso_cpu(), "frequencias": frequencias()},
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


def principal() -> int:
    uma_vez = "--once" in sys.argv
    parar = False

    def ao_sinal(*_args: object) -> None:
        nonlocal parar
        parar = True

    signal.signal(signal.SIGTERM, ao_sinal)
    signal.signal(signal.SIGINT, ao_sinal)

    while not parar:
        inicio = time.monotonic()
        try:
            escrever(coletar())
        except Exception as erro:  # noqa: BLE001 — o painel nunca deve cair por uma fonte
            print(f"vps-tela: {erro}", file=sys.stderr, flush=True)
        if uma_vez:
            break
        gasto = time.monotonic() - inicio
        time.sleep(max(0.2, INTERVALO - gasto))
    return 0


if __name__ == "__main__":
    raise SystemExit(principal())
