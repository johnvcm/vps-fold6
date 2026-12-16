# VPS no Galaxy Z Fold 6

[![Licença: MIT](https://img.shields.io/badge/licen%C3%A7a-MIT-2ea44f.svg)](LICENSE)
[![Contribuições bem-vindas](https://img.shields.io/badge/contribui%C3%A7%C3%B5es-bem--vindas-4a2f63.svg)](CONTRIBUTING.md)
![Termux + Android](https://img.shields.io/badge/Termux-Android-ffb454.svg)

Servidor Linux pessoal rodando 24/7 num celular Android **sem root**, com isolamento por projeto (um container por app), HTTPS público e SSH de qualquer lugar. Roda tanto **seu código** quanto **imagens Docker prontas** (n8n, Gitea, MinIO, Uptime Kuma...).

```
Internet
 ├─ Tailscale (VPN)          → SSH, bancos, painéis internos
 └─ Cloudflare Tunnel        → sites e APIs públicas com HTTPS
        │
   [ Termux · Android 16 ]   wake-lock · sshd :8022 · watchdog
        │
        ├─ Caddy :8080       roteia por Host, guarda /__vps/health
        ├─ cloudflared       túnel de saída (sem abrir porta no roteador)
        │
        ├─ postgres :5432 + redis :6379   nativos no Termux (1 banco por projeto)
        │
        ├─ vps-sma/      Debian 12 + Python 3.12 + Supervisor
        ├─ vps-api/      Debian 12 + Node 22 + Supervisor
        ├─ vps-n8n/      imagem Docker n8nio/n8n (entrypoint da própria imagem)
        └─ vps-site/     estático servido pelo Caddy
```

> **Projeto de código aberto (MIT).** Issues e PRs são bem-vindos — veja
> [`CONTRIBUTING.md`](CONTRIBUTING.md). O kit mexe no boot e no SSH do seu
> aparelho: leia a documentação antes e use por sua conta e risco (sem garantia).

---

> **Automatizando com agente de IA?** Leia `docs/AGENTES.md` antes. Ele fixa as
> regras que quebram o servidor de forma silenciosa (subir pelo app, segredos,
> aspas no `app.env`, túnel) e traz o diagnóstico por sintoma.

## O que é e o que não é

| Funciona bem | Não funciona |
|---|---|
| Node, Python, Go, Rust, PHP, Java (ARM64) | Docker Engine daemon / `docker compose` |
| **Imagens Docker/OCI** (1 serviço por imagem) | stacks multi-container (compose) |
| Postgres, Redis (nativos), MySQL, SQLite, MinIO | systemd, `systemctl` |
| APIs, sites, bots, webhooks, crons, jobs | `iptables`, WireGuard/OpenVPN server, `ping` |
| Playwright/Chromium, ffmpeg, ImageMagick | Kubernetes, Elasticsearch, Kafka |
| 3–5 projetos completos em paralelo | portas < 1024 (o proxy resolve) |

**Regra prática:** o que é `código + banco de dados` roda — e qualquer **imagem Docker de um único serviço** também. O que depende de *orquestração de containers* ou de *recurso de kernel* não roda.

---

## Antes de começar: preparar o Android (5 min)

Sem isto, o Android mata o servidor em algumas horas. Faça na ordem.

| Onde | O que fazer |
|---|---|
| Configurações → Sobre o telefone → Informações do software | toque **7×** em "Número de compilação" |
| Configurações → Opções do desenvolvedor | ative **"Desativar restrições de processos filhos"** |
| Configurações → Bateria → Proteção da bateria | selecione **Máximo** (trava em 80%) |
| Configurações → Bateria → Limites de uso em segundo plano | **desative** "Suspender aplicativos não usados" |
| Configurações → Aplicativos → Termux → Bateria | marque **Não restrito** |
| Configurações → Tela | desative o Always On Display |
| App **Termux:Boot** | **abrir uma vez** (sem isso o Android não envia o aviso de boot) |

Depois do Termux instalado, abra-o e rode:

```bash
termux-wake-lock        # impede a CPU de dormir
```

> Se o aparelho tiver PIN, após cada reboot o Android exige o desbloqueio antes de liberar o armazenamento. A tela frontal resolve isso em 2 segundos.

---

## Parte 1 — Termux (5 min)

Baixe **do GitHub oficial**, nunca da Play Store (a versão da loja está abandonada):

1. https://github.com/termux/termux-app/releases → `termux-app_v0.118.x+github-debug_arm64-v8a.apk`
2. https://github.com/termux/termux-boot/releases → `termux-boot-app_v0.8.x.apk`

Instale os dois e **abra o Termux:Boot uma vez** (ele só registra a permissão de boot quando é aberto).

Opcional, para acesso privado de qualquer lugar:

3. **Tailscale** pela Play Store → entre na sua conta → ative a VPN → nas configurações do Android, marque **VPN sempre ativa**.

---

## Parte 2 — instalar o kit (5–10 min)

Leve a pasta `vps-fold6/` para o celular. Três jeitos:

```bash
# A) Google Drive (mais fácil)
#    suba a pasta, instale o Drive no celular, baixe em Downloads
termux-setup-storage
cp -r ~/storage/downloads/vps-fold6 ~/

# B) via git (se o kit estiver num repositório)
pkg install -y git && git clone https://github.com/voce/vps-fold6.git ~/vps-fold6

# C) via adb, do computador (com depuração USB ativa)
adb push vps-fold6 /sdcard/Download/
```

Instale:

```bash
cd ~/vps-fold6
bash install.sh
```

O instalador é **idempotente** (pode rodar de novo sem quebrar nada). Ele:

- instala `proot-distro`, `openssh`, `curl`, `git`
- copia tudo para `~/vps`
- baixa `caddy` e `cloudflared` (binários estáticos ARM64)
- configura SSH na porta **8022** e pede sua chave pública
- registra o boot automático em `~/.termux/boot/90-vps.sh`
- sobe o watchdog

Ao final ele imprime o IP local e a chave pública da máquina.

---

## Parte 3 — validar

```bash
vpsctl doctor
```

Tudo verde = pronto. Qualquer ✖ vem com a correção sugerida logo abaixo.

```bash
vpsctl ls          # nenhum projeto ainda
vpsctl edge        # caddy up, túnel "não configurado" (normal)
```

---

## Parte 4 — primeiro projeto

### Python (ex.: SMA-LAI)

```bash
vpsctl new sma --tipo python --repo https://github.com/voce/sma.git
```

Isso baixa a imagem `debian:12` e cria um container isolado chamado `vps-sma`
(em `$PREFIX/var/lib/proot-distro/containers/vps-sma/`), com:

- Python 3.12 + `uv`
- Postgres e Redis **nativos no Termux** (compartilhados), com banco e usuário
  exclusivos do projeto: `DATABASE_URL` e `REDIS_URL` chegam prontos em
  `/etc/vps/banco.env`. Eles ficam fora do container porque dentro do proot o
  `initdb` aborta (`data directory has wrong ownership`) — e assim cada app
  custa ~80 MB menos de RAM.
- Supervisor gerenciando o app (os bancos rodam nativos no Termux)

**Quanto demora:** a primeira vez leva **20–40 min** — quase tudo é `apt` dentro
do proot, que no celular é lento. Rode com a tela ligada e o carregador
conectado. Da segunda vez em diante (imagem em cache) leva ~20 s.

Sem `--repo`, o projeto já nasce **respondendo**: um `app.py` (ou `index.js`)
mínimo, só com a stdlib, devolve `{"ok": true}` na porta do projeto. `vpsctl
doctor` mostra `✔ <nome>: porta 9001 escutando` e você tem algo de pé antes de
escrever a primeira linha. Depois é só trocar o arquivo e rodar `vpsctl deploy`.

Ajuste o que o app precisa:

```bash
vpsctl env sma      # edita /srv/app.env: BUILD_CMD, START_CMD, variáveis
vpsctl deploy sma   # roda o build e reinicia
vpsctl logs sma -f
```

### Node

```bash
vpsctl new api --tipo node --repo https://github.com/voce/api.git
vpsctl env api       # confirme START_CMD (padrão: node dist/index.js)
vpsctl deploy api
```

> **Atenção ao editar `/srv/app.env`:** os valores que têm espaço **precisam de
> aspas** — `START_CMD="python3 /srv/app/app.py"`. Sem aspas o bash, ao ler o
> arquivo, entende `START_CMD=python3` e tenta *executar* `/srv/app/app.py`
> (erro `Permission denied` e o Supervisor reiniciando em loop). O `vpsctl new`
> já grava com aspas; só cuide disso se editar à mão.

### Imagem Docker pronta (sem adaptar código)

Qualquer imagem de **um serviço só** roda direto do Docker Hub / GHCR:

```bash
vpsctl new n8n  --imagem n8nio/n8n:latest --porta 5678
vpsctl new gitea --imagem gitea/gitea:latest --porta 3000
vpsctl new minio --imagem minio/minio:latest  --porta 9000
```

Aqui o container executa o **entrypoint da própria imagem**; você não instala
nada dentro dele. A configuração fica em `~/vps/apps/<nome>/app.env`:

```bash
vpsctl env n8n
#   IMAGE_PORT=5678
#   IMAGE_ARGS=
#   IMAGE_ENV="N8N_HOST=n8n.seudominio.com N8N_PORT=5678"
#   IMAGE_BINDS="$HOME/vps/apps/n8n/data:/home/node/.n8n"
vpsctl restart n8n
```

> Imagens que escutam em porta privilegiada são redirecionadas pelo proot
> (`80 → 2080`, `443 → 2443`, `22 → 2022`). O `vpsctl` já calcula a porta do
> host sozinho — o `expose` aponta para ela.

### Estático (sem container, sem processo)

```bash
vpsctl new site --tipo static
rsync -av ./dist/ u0_aXXX@IP:~/vps/apps/site/site/
```

### Sem banco

```bash
vpsctl new bot --tipo python --sem-db --sem-redis
```

---

## Parte 5 — publicar

### Acesso privado (Tailscale) — sempre funciona

O mesmo Tailscale que publica os projetos também te dá acesso privado à máquina:

```bash
ssh -p 8022 u0_aXXX@100.x.y.z        # IP do Tailscale no painel (ou fold6.<tailnet>.ts.net)
```

Bancos e portas internas não escutam fora de `127.0.0.1` — acesse por túnel SSH:

```bash
ssh -p 8022 -L 5433:127.0.0.1:5432 u0_aXXX@100.x.y.z
# agora localhost:5433 no seu note é o Postgres do celular
```

### Público **sem conta nenhuma** (túnel rápido do Cloudflare)

```bash
vpsctl rapido sma        # abre um túnel e imprime a URL
vpsctl rapido            # mostra a URL atual
vpsctl rapido off        # encerra
```

Zero conta, zero domínio, HTTPS válido. **A URL é aleatória e muda a cada
reinício** do túnel — serve para webhook, demo para alguém ver agora, teste de
integração. Não serve como endereço fixo: um webhook cadastrado em terceiro
quebra quando a URL troca.

> Cuidado escondido: o `cloudflared` lê a variável de ambiente `TUNNEL_NAME`
> (que o kit usa para o túnel nomeado) e, se ela estiver definida, tenta criar um
> túnel *nomeado* e falha com `Error locating origin cert`. O kit já isola isso
> com `env -u TUNNEL_NAME -u TUNNEL_TOKEN`.

### Público **sem domínio** (Tailscale Funnel) — recomendado se você não tem domínio

Precisa de conta gratuita no Tailscale, nada mais.

```bash
vpsctl edge tailscale          # sobe o tailscaled e imprime o link de login
# abra o link no navegador e entre (cria a conta na hora, sem cartão)

vpsctl publico sma /sma        # publica https://<host>.ts.net/sma
vpsctl publico api /api
vpsctl publico                 # lista as URLs
vpsctl privado sma             # tira do ar
```

A primeira vez o Tailscale pede para **habilitar o Funnel na tailnet** — o próprio
comando imprime o link (`login.tailscale.com/f/funnel?node=...`). É um clique.

O que você ganha: URL **fixa** (`https://fold6.seu-id.ts.net/sma`), HTTPS válido,
acessível de qualquer lugar. O que você **não** ganha: subdomínio por projeto —
por isso cada app fica num caminho.

**O prefixo é removido.** `https://host/sma/qualquer` chega no app como
`/qualquer`. Isso é comportamento do Funnel e é o que você quer (o framework
continua achando que está na raiz). A consequência é que cada projeto precisa
ter porta própria — o que já é verdade para `--tipo node|python|--imagem`, e para
`--tipo static` o kit sobe um Caddy dedicado com `try_files` (fallback de SPA).

Por baixo, o que o kit resolveu para isso funcionar no Android (e que ninguém
documenta):

| Problema | Solução |
|---|---|
| não há `/dev/net/tun` sem root | `tailscaled --tun=userspace-networking` |
| binário Go não acha `/etc/resolv.conf` (não existe) | `proot -b $PREFIX/etc/resolv.conf:/etc/resolv.conf` |
| cert do Let's Encrypt falhava (`x509: unknown authority`) | `SSL_CERT_FILE=$PREFIX/etc/tls/cert.pem` |
| TLS quebrado com `no TailscaleVarRoot` | `--statedir=$HOME/.ts` (é lá que o ACME guarda o cert) |
| CLI do Funnel fica pendurado se o Funnel não está habilitado | `timeout` + link de habilitação na mensagem |

### Público com domínio próprio (Cloudflare Tunnel) — 2 modos

Se um dia você quiser `sma.seudominio.com` (subdomínio por app, sem limite de
banda do Funnel), o kit já está pronto — é só um domínio no Cloudflare.

> Validado no aparelho: o modo local (`vpsctl edge setup --local`) funciona de
> ponta a ponta — login, `tunnel create`, `route dns` e o túnel rodando 24/7.
> Dois cuidados que custaram tempo: todo `cloudflared` precisa passar pelo
> wrapper `cf` (resolv.conf via `proot -b`, `SSL_CERT_FILE`, `env -u TUNNEL_NAME`)
> e a config **não** deve declarar `metrics:` — se uma instância antiga estiver
> viva, a nova morre com `bind: address already in use` e o site fica em 530.

**Modo token (recomendado, mais simples)**

1. `dash.cloudflare.com` → Zero Trust → Networks → Tunnels → **Create a tunnel** → Cloudflared
2. Copie o token do comando exibido
3. Cole em `~/vps/etc/global.env`: `TUNNEL_TOKEN=...`
4. `vpsctl edge setup`
5. No painel do túnel, adicione **Public hostname**: `app.seudominio.com` → `http://127.0.0.1:8080`

**Modo local (automatiza o DNS)**

```bash
vpsctl edge setup --local      # abre login da Cloudflare
vpsctl expose sma sma.seudominio.com
vpsctl expose api api.seudominio.com
```

O `expose` cria o CNAME e recarrega o Caddy. Um comando por domínio.

> O Caddy responde **403** para qualquer origem que não seja `localhost` ou a tailnet (`100.64.0.0/10`). Ou seja: mesmo na mesma Wi-Fi, ninguém acessa `:8080` direto — só pelo túnel ou pelo Tailscale.

---

## Parte 6 — operação

```bash
vpsctl ls                     # projetos, portas, domínios, estado
vpsctl up|down|restart <app>  # liga/desliga (persiste no boot)
vpsctl logs <app> -f
vpsctl ssh <app>              # shell dentro do container
vpsctl edge                   # status da borda
vpsctl doctor                 # diagnóstico
```

### Painel OLED na tela do Fold

Na tela (OLED) dá para deixar o Fold mostrando o estado do servidor: relógio
em **horário de Brasília**, bateria (carga, temperatura, tomada), processador
com uso e frequência dos **8 núcleos**, temperaturas (CPU/GPU/memória/bateria),
memória, armazenamento, **projetos ordenados pelo uso** (requisições no último
minuto, CPU e memória de cada container, latência do `/api/health`), serviços
de base, backup e os processos do servidor que mais usam memória. O layout
ocupa a tela inteira sem rolar, da tela de capa (com faixa reservada para o
furo da câmera) ao Fold aberto (retrato e paisagem).

```bash
vpsctl tela            # liga o coletor e abre o painel no navegador do Fold
vpsctl tela status     # coletor no ar? URL e hora da última leitura
vpsctl tela parar      # desliga (o runner não sobe mais sozinho)
```

- Endereço local: `http://127.0.0.1:8080/__vps/tela/` (também pelo IP da
  tailnet, na mesma porta; a LAN é bloqueada pelo guard de `remote_ip`). Não é
  publicado na internet: as rotas `/__vps/*` só existem no `:8080` local.
- A página usa preto puro (OLED apaga os pixels). Ao tocar em **Acender**, ela
  entra em tela cheia e pede *wake lock* ao navegador para a tela não apagar
  enquanto o painel está aberto. Se a tela cheia cair (o Chrome exige um
  gesto), toque em qualquer lugar do painel ou no botão **Tela cheia** no
  rodapé.
- Para abrir já **sem nenhuma barra do Chrome**, use o menu do Chrome →
  *Adicionar à tela inicial*: o painel tem manifest PWA (`display: fullscreen`)
  e ícones gerados pelo coletor em `~/vps/tela/`; o atalho abre direto em tela
  cheia.
- O coletor (`bin/vps-tela.py`) grava `~/vps/tela/stats.json` a cada 2 s; o
  Caddy serve a página e o JSON em `/__vps/tela/` e `/__vps/stats.json`. O
  layout se adapta: 4 colunas no Fold aberto (retrato ou paisagem) e 2 colunas
  no ecrã de capa.
- Depois de `vpsctl tela`, o watchdog mantém o coletor vivo e ele volta junto
  com o servidor após um reboot. Para desligar de vez: `vpsctl tela parar`.
- A bateria vem do `termux-battery-status` (app Termux:API); sem ele, o resto
  do painel continua funcionando.
- **Uso por projeto:** as requisições vêm do log de acesso do Caddy (JSON,
  contadas por `Host` no último minuto); CPU e memória vêm dos processos da
  árvore do proot de cada container; a latência vem de `GET /api/health` (cai
  para TCP se o projeto não tiver a rota). Por isso publique com
  `vpsctl expose` e exponha `/api/health`: o contrato para quem cria projetos
  está em `docs/AGENTES.md` ("Fazer o projeto aparecer certo no painel OLED").

### Segredos

Chaves de API e senhas **não** vão em `global.env` nem em `app.env` (um deploy
pode reescrever `app.env`). Elas ficam num arquivo só delas, dentro do container:

```bash
# no container (vpsctl ssh <app>)
cat > /srv/secrets.env <<'EOF'
ANTHROPIC_API_KEY="..."
SMTP_PASSWORD="..."
EOF
chmod 600 /srv/secrets.env
```

E o `start.sh` do projeto precisa carregá-lo:

```bash
[ -f /srv/app.env ] && . /srv/app.env
[ -f /srv/secrets.env ] && . /srv/secrets.env
[ -f /etc/vps/banco.env ] && . /etc/vps/banco.env
```

`vpsctl backup` inclui o `/srv` do container, então o `secrets.env` entra no
backup — guarde-o com o mesmo cuidado do resto.

### Backup (diário, deduplicado)

O watchdog faz **um snapshot por dia** na hora configurada, sem `cron` (que no
Android morre junto com o app).

```bash
vpsctl backup init       # uma vez: cria senha e repositório
vpsctl backup            # snapshot agora
vpsctl backup status     # modo, repositório, snapshots, retenção
vpsctl backup senha      # mostra a senha e publica a cópia de recuperação
vpsctl backup drive      # passo a passo para autorizar o Google Drive
```

Dois modos, escolhidos por `RESTIC_REPOSITORY` no `~/vps/etc/global.env`:

| modo | como funciona | quando usar |
|---|---|---|
| **restic** (recomendado) | snapshots **deduplicados e incrementais**, cifrados no cliente, com política de retenção | muitos projetos; quer que 15 GB durem meses |
| `.tgz` | um arquivo completo por dia | sem restic instalado; quer um arquivo simples de copiar |

```bash
# restic
RESTIC_REPOSITORY=rclone:gdrive:backups/fold6
RESTIC_KEEP_DAILY=7
RESTIC_KEEP_WEEKLY=4
RESTIC_KEEP_MONTHLY=6

# .tgz
BACKUP_DIAS=14
RCLONE_REMOTE=gdrive:backups/fold6
```

**Por que restic:** o mesmo bloco de dados é gravado uma vez. Medido no Fold:
dois snapshots completos do mesmo conteúdo ocuparam **1,75 MiB e 1,81 MiB** —
59 KB de diferença. No modo `.tgz` seriam 1,7 MB por dia, para sempre.

O que entra em cada snapshot:

| item | o que é |
|---|---|
| `*.sql.gz` | `pg_dump` de cada projeto com Postgres |
| `/srv` de cada container | código, `dist`, `app.env`, `secrets.env` (sem `node_modules`/`.venv`/`.git`) |
| `global.env`, `Caddyfile`, `cloudflared.yml`, `tunnel-id` | configuração da borda |
| `segredos/` | `cert.pem` do túnel, estado do tailscaled, chaves SSH, `credentials.json` |

**A senha do repositório** fica em `~/vps/etc/restic.pass`. Sem ela os snapshots
são **irrecuperáveis** — e se ela existir só no celular, a morte do aparelho
leva o backup junto. Por isso:

```bash
vpsctl backup senha
```

Ele mostra a senha no terminal **e publica uma cópia de recuperação** em
`BACKUP_RECOVERY_REMOTE` (por padrão `gdrive:backups/fold6-recuperacao`), com
`restic.pass` e um `COMO-RESTAURAR.txt`. O `backup init` já faz isso
automaticamente quando a variável está definida.

> **O que essa cópia protege e o que não protege.** Com a senha ao lado dos
> dados, quem tiver acesso à sua conta do Drive consegue abrir os snapshots.
> Ela continua protegendo contra o Google, contra um arquivo vazado sozinho e
> contra o aparelho ser roubado — mas **não** contra a conta do Drive
> comprometida. O diretório de recuperação é separado justamente para poder ser
> movido a outro provedor depois. Guarde a senha também no gerenciador de
> senhas: duas cópias, dois fracassos independentes.
>
> O `segredos/` do snapshot contém credenciais de túnel, tailnet e SSH:
> mantenha o destino privado.

**Google Drive, uma vez só:**

```bash
pkg install rclone
rclone config          # nome: gdrive · tipo: drive · autorize no navegador
rclone lsd gdrive:     # tem que listar suas pastas
```

Para não depender do `client_id` compartilhado do rclone (limitado a partir de
abr/2027), crie o seu: Google Cloud → projeto → ativar Drive API → cliente OAuth
tipo "Desktop" → **Publicar app** (sem isso o token expira em 7 dias). É grátis.

**Restaurar:**

```bash
restic snapshots                                  # escolha o snapshot
restic restore latest --target /tmp/restore       # tudo
restic dump latest '.../meuapp.sql.gz' | gunzip | psql -h 127.0.0.1 -U meuapp meuappdb
```

O `vpsctl doctor` acusa `✖` se o último snapshot passar de 48 h.

---

## Onde costuma quebrar

| Sintoma | Causa | Correção |
|---|---|---|
| `vpsctl doctor`: watchdog ✖ | Termux dormiu/foi morto | rode `bash install.sh`; confira "Não restrito" e o phantom killer |
| App cai sozinho depois de horas | Android matou processos filhos | ativar "Desativar restrições de processos filhos" |
| Tudo morre após reboot | Termux:Boot **nunca foi aberto** (`stopped=true`) | toque no ícone do Termux:Boot uma vez; confira com `dumpsys package com.termux.boot \| grep stopped` |
| `initdb` trava em "selecting default max_connections" | processo iniciado por `adb shell run-as` fica em `runas_app` | rode o VPS de dentro do app: `bash ~/vps/bin/vps-boot.sh` |
| `could not create lock file "/tmp/.s.PGSQL.5432.lock"` | no Android não existe `/tmp` gravável | `unix_socket_directories` tem que ser `$PREFIX/tmp` (o kit já faz) |
| `caddy` não executa | download corrompido | `bash install.sh` de novo (baixa só o que falta) |
| `curl: cannot locate symbol SSL_set_quic_tls_early_data_enabled` | upgrade parcial do Termux (libcurl novo, openssl velho) | `apt update && apt full-upgrade -y` (o `install.sh` já tenta) |
| `pkg: No mirror or mirror group selected` | falta o symlink `chosen_mirrors` | `termux-change-repo` (o `install.sh` recria sozinho) |
| `proot-distro install` falha | rede, espaço ou imagem com camada zstd | `df -h ~`; tente outra tag (o parser não lê zstd) |
| `proot-distro` não tem `ps`/`copy` | versão 4.x (layout antigo) | `pkg upgrade proot-distro` (o kit exige 5.x) |
| imagem Docker sobe e morre | falta `IMAGE_ENV`/volume | `vpsctl logs <app>`; ajuste `vpsctl env <app>` |
| App "up" mas 502 no domínio | porta errada no `START_CMD` | `vpsctl env <app>`; a porta é `$PORT` |
| Supervisor em loop, `app.py: Permission denied` | `START_CMD` sem aspas no `app.env` | use `START_CMD="python3 /srv/app/app.py"` (aspas!) |
| SSE/webhook corta em ~100 s | timeout da Cloudflare | envie heartbeat (`: ping` a cada 10 s) no stream |
| `pg_dump` falha no backup | projeto parado | `vpsctl up <app>` antes do backup |
| Tudo lento e quente | carga sustentada | é térmica de celular: distribua, ou migre para N100 |
| Port forwarding não funciona mesmo com regra certa | **CGNAT** da operadora (WAN com IP `100.64–127.x`) | não há o que configurar: use túnel (Tailscale/Cloudflare) ou peça IPv4 público à operadora |

---

## Limites (para não se decepcionar)

- **RAM útil:** ~7 GB (o Android come 3–4 dos 12). 4–5 projetos completos cabem; 8 é o limite antes do OOM killer.
- **Disco:** ~450 GB livres; cada container Debian ocupa ~600 MB–1 GB; imagens Docker variam (100 MB–1 GB).
- **CPU sustentada:** 5–8 W; throttling em cargas longas (compilar, transcodificar). Requisição web é bursty, não incomoda.
- **Uptime realista:** 95–99%. Atualização da Samsung = reboot + PIN.
- **Sem swap.** Memória é o recurso escasso: prefira 1 worker por app.

**Quando migrar:** se precisar de `docker compose`, `systemd`, ou uptime de 99,9%. O kit é portável: os mesmos `app.env` e comandos sobem num mini PC N100 trocando `proot-distro` por `systemd --user` ou Docker.

---

## Energia 24/7 e outros backends

Um celular como servidor morre por **bateria/térmica**, não por CPU. O mínimo:

- **Proteção da bateria → Máximo (80%)** (já listado acima) e o aparelho num
  dissipador passivo, longe do sol.
- Opcional: **bypass de carga** (`settings put system pass_through 1` via
  Shizuku) mantém a bateria parada em ~45% e a placa alimentada pelo carregador
  — precisa de carregador **USB-C PD com PPS**.
- `vpsctl doctor` mostra temperatura e avisa acima de 42 °C.

E o backend? O padrão do kit é `proot-distro` 5 porque usa **os 8 núcleos**,
roda **imagens Docker** (via OCI, sem daemon) e é o que o Termux entrega pronto.
As alternativas têm trade-offs concretos — o UML ARM64 roda `dockerd`, mas é
**uniprocessor**, ~12× mais lento em syscall e um kernel fora da árvore não
mantido; o root por exploit é **por boot** e não tem perfil para o SM-F956B.
Os números e as fontes estão em [`docs/HARDWARE.md`](docs/HARDWARE.md).

---

## Estrutura

```
~/vps/                        (seu estado: fácil de copiar/backup)
├── bin/            vpsctl, vps-runner.sh, vps-lib.sh
├── etc/            global.env, provision-project.sh, termux-boot-90-vps.sh
├── edge/           Caddyfile, cloudflared.yml, bin/{caddy,cloudflared}
├── apps/<nome>/    meta.env (portas, domínio, estado) + app.env (estático/imagem)
├── logs/           runner, caddy, cloudflared, <app>
├── state/          pids, tentativas
├── backups/
└── docs/

$PREFIX/var/lib/proot-distro/containers/<vps-nome>/
├── rootfs/         o "disco" do projeto
└── manifest.json   imagem de origem (permite reset)

~/vps/apps/<nome>/site/       arquivos estáticos (servidos direto pelo Caddy)
```

Documentação complementar: [`docs/ARQUITETURA.md`](docs/ARQUITETURA.md) · [`docs/EXEMPLOS.md`](docs/EXEMPLOS.md) · [`docs/LICOES.md`](docs/LICOES.md) · [`docs/HARDWARE.md`](docs/HARDWARE.md)

---

## Contribuindo

Contribuições são bem-vindas: correções de documentação, receitas novas em
`docs/EXEMPLOS.md`, bugs nos scripts e melhorias no kit ou no painel OLED.
Leia [`CONTRIBUTING.md`](CONTRIBUTING.md) antes de abrir um PR (estilo de
commits, como testar no aparelho e o que nunca commitar). Ao participar, você
concorda com o [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).

Encontrou um problema de segurança? Siga [`SECURITY.md`](SECURITY.md) em vez de
abrir uma issue pública.

## Licença

[MIT](LICENSE) © 2026 João Victor Monteiro de Macedo.
