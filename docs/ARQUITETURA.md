# Arquitetura

Documento de decisões. Explica *por que* o kit é assim — útil quando algo quebrar e quando você quiser portar tudo para outro hardware.

## 1. Por que Termux + proot, e não uma distro nativa

O aparelho está na One UI 8.5: bootloader bloqueado, sem OEM Unlocking, anti-rollback ativo. Não há como gravar kernel/recovery próprios. Um port de Linux para o Snapdragon 8 Gen 3 também não existe (faltam drivers de display, PMIC, modem, GPU).

Então o Linux roda **em espaço de usuário sobre o Android**: `proot` intercepta syscalls via `ptrace` e remapeia o sistema de arquivos. Não é emulação — é o mesmo CPU, com custo de intercepção.

**Consequências que definem o projeto:**

| Consequência | Efeito no desenho |
|---|---|
| Sem CAP_SYS_ADMIN | nada de mount, iptables, tun, dockerd |
| Sem namespaces/cgroups | um container por app é a única forma de isolar |
| Sem systemd como PID 1 | Supervisor dentro do container + watchdog no Termux |
| **Rede compartilhada com o Android** | portas são **globais**: o alocador de portas é central |
| Sem portas < 1024 | entrada única em `:8080`, proxy na frente |
| ptrace por syscall | I/O de muitos arquivos fica 1,5–3× mais lento (build), servir não |
| Sem swap | memória é o recurso escasso; 1 worker por app |

## 2. Um container por projeto

O `proot-distro` 5.x (o que o Termux instala hoje) deixou de ser um instalador
de "distros" e virou um **cliente OCI**: `proot-distro install debian:12` baixa
a imagem do Docker Hub, aplica as camadas e monta um rootfs local. Isso é usado
de duas formas:

```bash
# 1. imagem de distro + provisionamento (o kit instala runtime, banco...)
proot-distro install debian:12 --name vps-sma

# 2. imagem de aplicação pronta, executada como o autor fez
proot-distro install n8nio/n8n:latest --name vps-n8n
proot-distro run vps-n8n
```

Layout (por container):

```
$PREFIX/var/lib/proot-distro/containers/<nome>/
├── rootfs/          o sistema de arquivos do projeto
└── manifest.json     imagem de origem (permite 'reset' para o estado inicial)
```

Consequências práticas:

- **Isolamento real de libs e versões** — um app em Python 3.12, outro em Node 22, sem conflito
- **Backup atômico** — o projeto *é* uma pasta de container
- **Recriar do zero** — `proot-distro reset vps-<nome>` volta à imagem original
- **Imagem Docker pronta** — não precisa de `udocker` nem de daemon; o entrypoint da imagem roda direto
- **Custo** — ~600 MB–1 GB de disco por container Debian com runtime; ~40 MB de RAM de overhead por app vivo

O que ainda **não** roda: `docker compose`, múltiplos containers por imagem,
`systemd`, e qualquer coisa que dependa de cgroups/namespaces reais.

Se um dia você quiser densidade em vez de isolamento, o caminho é um único
container com N usuários: menos overhead, menos isolamento. O kit assume a
escolha por isolamento.

### Bancos: nativos, não dentro do container

Descoberto rodando de verdade: `initdb` **falha dentro do proot** com

```
FATAL: data directory "/var/lib/postgresql/15/main" has wrong ownership
```

A causa é estrutural, não é bug de configuração: o proot emula root (uid 0) para
os arquivos, enquanto o `initdb` roda como `postgres` (uid 101). As duas visões
de dono nunca batem, e o Postgres aborta por segurança.

Por isso **Postgres e Redis rodam nativos no Termux**, fora do container:

| | Antes (no container) | Agora (nativo) |
|---|---|---|
| `initdb` | falha no fake-root | funciona |
| RAM por app | +~80 MB (1 postgres por app) | 1 postgres total |
| Isolamento | processo separado | **banco + usuário + senha por projeto** |
| Backup | `pg_dump` dentro do proot | `pg_dump` direto no Termux |
| Versão | uma por container | uma só (a do Termux) |

O compromisso é explícito: você ganha funcionamento e densidade, perde a
possibilidade de rodar versões diferentes de Postgres por projeto. Para um VPS
pessoal, é a troca certa. Quem precisar de outra versão pode subir um container
`postgres:16` como *imagem* (modo `--imagem`) numa porta própria.

O isolamento que importa continua: cada projeto tem `DATABASE_URL` com usuário e
senha próprios, e Redis com índice próprio — um app não lê o banco do outro sem
a credencial.

### O domínio SELinux importa (e quase ninguém sabe)

Descoberto na prática, no aparelho: **de onde o processo nasce decide se o
Postgres funciona**. Processos iniciados por `adb shell run-as com.termux` rodam
no domínio `runas_app`; os iniciados pelo app Termux rodam em `untrusted_app_27`.

No domínio `runas_app`, o `initdb` **trava para sempre** em
`selecting default max_connections`: o `postgres --check` fica bloqueado em
`read()` e o `initdb` espera um filho que nunca acorda (0% de CPU, sem erro, sem
timeout). Redis e Caddy não se importam — só o Postgres precisa de shared
memory/semáforos o bastante para travar.

Consequência prática, e está no `vps-boot.sh`: **o VPS tem que ser iniciado pelo
app**, nunca por adb ou por script injetado. Para conferir onde você está:

```bash
cat /proc/self/attr/current      # u:r:untrusted_app_27:...  = bom
                                 # u:r:runas_app:...         = initdb vai travar
```

O boot automático (`~/.termux/boot/90-vps.sh`) já roda no domínio certo, porque
quem o executa é o próprio Termux:Boot.

Dois detalhes de Android que custaram tempo e agora estão no código:

- **Não existe `/tmp` gravável.** O socket do Postgres vai para `$PREFIX/tmp`,
  senão ele morre com `could not create lock file "/tmp/.s.PGSQL.5432.lock"`.
- **App em estado `stopped` não recebe broadcast**, nem `BOOT_COMPLETED`. Um
  Termux:Boot recém-instalado fica assim até ser aberto uma vez
  (`dumpsys package com.termux.boot | grep stopped` mostra a verdade).

### Onde ficam os segredos

Um deploy troca código; não pode trocar configuração. Por isso a separação:

| arquivo | dono | muda quando |
|---|---|---|
| `~/vps/etc/global.env` | você | muda a configuração do VPS (portas, túnel) |
| `/srv/app.env` (container) | você | muda PORT, DIST_DIR, START_CMD |
| `/srv/secrets.env` (container) | você | muda chave/senha; **nunca** sobrescrito por deploy |

O `start.sh` carrega os três nesta ordem. Deploy automatizado pode reescrever o
primeiro bloco do `app.env`, mas **nunca** o `secrets.env` — foi assim que uma
chave de IA sumiu num deploy e o serviço começou a responder 503 sem explicação.

### Por que túnel, e não port forwarding

Depende de uma coisa só: **o seu link tem IPv4 público de verdade?**

```bash
upnpc -l | grep ExternalIPAddress
# 100.64.x – 100.127.x  → CGNAT: port forwarding é impossível
# 200.x / 177.x / ...   → IP público: port forwarding funciona
```

No CGNAT existe um NAT **da operadora** entre você e a internet: a ONT recebe um
endereço privado (`100.64.0.0/10`) e o IP que os sites veem é compartilhado por
vários clientes. Abrir porta no roteador não adianta, porque não existe porta
para abrir do lado de fora. Não é limitação do Android.

Saídas, em ordem de esforço:

| opção | funciona atrás de CGNAT? | observação |
|---|---|---|
| Cloudflare Tunnel / Tailscale Funnel | sim | terminam o TLS fora; nada a abrir |
| IPv6 direto (AAAA) | sim | mas os endereços de celular/wifi rotacionam (privacidade) e o firewall da ONT bloqueia entrada por padrão |
| IPv4 público da operadora | resolve | costuma ser grátis ou barato; é "só" pedir no suporte |
| comprar ONT própria | **não resolve** | o CGNAT é do lado da operadora, não do equipamento |

Isso também explica por que "todo mundo faz port forwarding no VPS": num VPS
você *tem* IP público por definição. Em conexão residencial, hoje, isso é
exceção — e é exatamente por isso que os túneis existem.

## 3. Borda: Caddy + Cloudflare + Tailscale

```
navegador ──TLS──► Cloudflare ──túnel──► cloudflared ──HTTP──► Caddy :8080 ──► app :9001
                                                                    ▲
tailnet ───────────────────────────────────────────────────────────┘
```

**Caddy** é o único listener HTTP. Roteia por `Host`, aplica `encode`, e faz `reverse_proxy` com:

- `flush_interval -1` → SSE e streaming sem buffer (essencial para agentes)
- `read_timeout/write_timeout 20m` → gerações longas não são cortadas
- guarda `not remote_ip 127.0.0.1/32 ::1/128 100.64.0.0/10` → **403** fora de localhost/tailnet

**cloudflared** faz conexão de saída: não abre porta no roteador, funciona atrás de CGNAT, TLS na borda da Cloudflare. Dois modos:

- **token** (dashboard): ingress gerenciado no painel; zero arquivo local
- **local** (`credentials.json`): ingress em `edge/cloudflared.yml`, gerado pelo `vpsctl`; `expose` cria o CNAME sozinho

**Tailscale** é o plano de controle: SSH, bancos, painéis. Ele **não** alcança serviços em `127.0.0.1` — por isso os bancos ficam fechados e o acesso é por `ssh -L`.

### Por que o guard de remote_ip importa

O Caddy escuta em `0.0.0.0:8080` (precisa, para o túnel e o tailnet). Sem o guard, qualquer um na mesma Wi-Fi acessaria seus apps. Com ele, só `localhost` e `100.64/10` passam.

## 4. Cadeia de boot

```
Android boot → Termux:Boot → ~/.termux/boot/90-vps.sh
   ├─ termux-wake-lock
   ├─ sshd :8022
   └─ vps-runner.sh (loop de 20 s)
        ├─ caddy (se EDGE_ENABLED=1)
        ├─ cloudflared (se configurado)
        └─ para cada app ENABLED=1
              ├─ código    → proot-distro login vps-<app> -- supervisord -n
              └─ imagem    → proot-distro run vps-<app>
```

Nos projetos de código, o Supervisor mantém `postgres`, `redis` e `app` (nessa
ordem, por `priority`). Nas imagens prontas, quem manda é o entrypoint da imagem.

O runner só reinicia se o processo morreu há mais de 45 s — evita loop infinito de restart em app quebrado.

## 5. Modelo de segurança

| Camada | Proteção |
|---|---|
| Rede privada | Tailscale (WireGuard), ACL por conta |
| Rede pública | Cloudflare Tunnel, sem porta aberta em casa |
| HTTP | Caddy: 403 fora de localhost/tailnet |
| Bancos | `listen_addresses = 127.0.0.1`, nunca expostos |
| SSH | chave ed25519, senha desativada por padrão |
| Segredos | `global.env` (600) e `/srv/app.env` dentro do container |
| Isolamento | 1 container por app (filesystem), sem isolamento de rede |

**Limites honestos:** não há KMS, auditoria (auditd), nem criptografia gerenciada. Backup contém segredos — trate o destino remoto como sensível (ou use `rclone crypt`).

## 6. Alocador de portas

`9001+` para apps, `+100` para Postgres, `+200` para Redis. As portas são gravadas em `apps/<nome>/meta.env` e nunca reaproveitadas enquanto o app existir. Como a rede é compartilhada, colisão = app não sobe; `vpsctl doctor` detecta.

## 7. Portabilidade

O que é específico do Android está isolado em 3 lugares:

1. `proot-distro login` (viraria `systemd-run`/`docker run`)
2. `vps-runner.sh` (viraria systemd ou restart policy do Docker)
3. `termux-wake-lock` / Termux:Boot (some)

`app.env`, `app/start.sh`, o Caddyfile e os comandos do `vpsctl` são Linux puro —
um container pode até ser exportado com `proot-distro backup` e restaurado noutra máquina. Migrar para um N100 é trocar essas três peças — não reescrever os projetos.
