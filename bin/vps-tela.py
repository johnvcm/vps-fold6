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
import urllib.request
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


_idle_anterior: dict[int, int] | None = None
_mono_anterior = 0.0
_uso_cache: list[dict] = []
_uso_cache_em = 0.0


def _idle_us(cpu: int) -> int | None:
    """Tempo ocioso acumulado do núcleo (soma dos estados de cpuidle, em microssegundos).
    O /proc/stat é bloqueado no Android, mas o cpuidle de cada núcleo é legível."""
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
    """Uso (%) e frequência (MHz) de cada núcleo, calculado pela variação do cpuidle
    desde a amostra anterior. A primeira leitura faz uma amostra curta de 0,25 s."""
    global _idle_anterior, _mono_anterior, _uso_cache, _uso_cache_em

    agora = time.monotonic()
    if _idle_anterior is None:
        _idle_anterior = {c: (_idle_us(c) or 0) for c in _cpus()}
        _mono_anterior = time.monotonic()
        time.sleep(0.25)
        agora = time.monotonic()
    # atualiza o cálculo a cada ~1 s (o loop é de 2 s); entre leituras, devolve o cache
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
        # com.termux* são serviços do próprio app Android, não do servidor.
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


# ------------------------------------------------------------------ uso por projeto
# O painel mostra os projetos em função do uso:
#  - requisições: log de acesso do Caddy (formato JSON), contadas por Host;
#  - CPU e memória: soma dos processos da árvore do proot do container;
#  - latência/estado: GET /api/health do projeto (fallback: conexão TCP na porta).
LOG_ACESSO = VPS_HOME / "logs" / "caddy-access.log"
_log_offset = 0
_log_pedidos: dict[str, list[float]] = {}
_log_erros: dict[str, list[float]] = {}


def _ler_novos_pedidos() -> None:
    """Lê só o que foi acrescentado ao log do Caddy desde a última leitura."""
    global _log_offset
    try:
        tamanho = LOG_ACESSO.stat().st_size
    except OSError:
        return
    if tamanho < _log_offset:
        _log_offset = 0  # log rotacionado: recomeça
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
            continue  # linhas antigas em formato console (antes da troca para json)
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
    """CPU (%) instantânea, memória (MB) e nº de processos de cada container."""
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
    """Latência de GET /api/health (contrato dos projetos); se não houver, TCP na porta."""
    if not porta:
        return None
    inicio = time.perf_counter()
    try:
        pedido = urllib.request.Request(f"http://127.0.0.1:{porta}/api/health", method="GET")
        with urllib.request.urlopen(pedido, timeout=0.5) as resp:
            if resp.status == 200:
                return round((time.perf_counter() - inicio) * 1000, 1)
    except Exception:  # noqa: BLE001 — projeto sem /api/health ou fora do ar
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

    # metadados dos projetos primeiro, para calcular uso (processos + log) em bloco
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
    for meta in metas_apps:
        nome = meta["nome"]
        tipo = meta["tipo"]
        porta = int(meta["porta"]) if meta["porta"].isdigit() else None
        dominio = meta["dominio"]
        if tipo == "static":
            estado, ms = "estatico", None
        else:
            _, vivo = pid_estado(Path(f"{meta['dir']}.pid"))
            ms = health_ms(porta) if vivo else None
            if vivo and ms is not None:
                estado = "up"
            elif vivo:
                estado = "sem-resposta"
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
    """Identidade da página instalada (mtime + tamanho): muda a cada deploy do HTML.
    O painel aberto compara com a que carregou e se recarrega sozinho quando difere."""
    try:
        st = (TELA_DIR / "index.html").stat()
        return f"{st.st_mtime_ns}-{st.st_size}"
    except OSError:
        return ""


# Horário de Brasília: o Android do Fold fica em GMT (TZ vazio no Termux) e o
# Brasil não tem mais horário de verão desde 2019 — UTC-3 fixo é exato.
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


# ------------------------------------------------------------------ atalho em tela cheia
# Manifest + ícones: "Adicionar à tela inicial" no Chrome cria um atalho que abre
# o painel em display "fullscreen" — sem barra de endereço nenhuma.
MANIFEST = {
    "name": "Fold · Painel",
    "short_name": "Painel",
    "description": "Stats do VPS no Fold",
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
    """Ícone simples (relógio âmbar sobre preto) gerado sem dependências."""
    import struct
    import zlib

    meio = (tamanho - 1) / 2.0
    raio = tamanho * 0.33
    larg = max(2.0, tamanho * 0.05)
    linhas = []
    for y in range(tamanho):
        linha = bytearray([0])  # filtro PNG 0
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


def principal() -> int:
    uma_vez = "--once" in sys.argv
    parar = False

    def ao_sinal(*_args: object) -> None:
        nonlocal parar
        parar = True

    signal.signal(signal.SIGTERM, ao_sinal)
    signal.signal(signal.SIGINT, ao_sinal)
    garantir_pwa()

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
