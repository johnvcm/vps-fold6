# Para agentes: contrato operacional

Este arquivo é para quem **automatiza** o Fold — inclusive outro agente de IA.
Ele não repete o README: fixa as regras que, se violadas, quebram o servidor de
formas difíceis de diagnosticar.

## Invariantes (não negocie)

1. **Tudo nasce pelo app Termux, nunca por `adb shell run-as`.**
   Processos iniciados por adb ficam no domínio SELinux `runas_app`; ali o
   `initdb` do Postgres **trava para sempre** em `selecting default max_connections`
   (0% de CPU, sem erro, sem timeout). Para subir tudo:
   ```bash
   bash ~/vps/bin/vps-boot.sh        # de dentro do Termux
   ```
   Confira onde você está: `cat /proc/self/attr/current`
   (`untrusted_app_27` = bom · `runas_app` = initdb vai travar).

2. **Nunca sobrescreva `app.env` inteiro em um deploy.** Configuração do dono
   (chaves, limites) vive em `/srv/secrets.env` (chmod 600) e é carregada pelo
   `start.sh`. Um deploy que reescreve `app.env` apaga a chave da IA — já
   aconteceu. Escreva só o que você gerencia, ou crie o arquivo apenas se não
   existir.

3. **Bancos são nativos (Termux), não dentro do container.** No proot o
   `initdb` aborta com `data directory has wrong ownership` (proot emula root,
   o processo roda como postgres). Um banco e um usuário por projeto.

4. **Não existe `/tmp` gravável.** Socket do Postgres e arquivos temporários vão
   para `$PREFIX/tmp`. Scripts devem usar `mktemp`, nunca `/tmp/x`.

5. **`app.env` é lido com `source`.** Valor com espaço exige aspas:
   `START_CMD="python3 /srv/app/app.py"`. Sem aspas o bash atribui
   `START_CMD=python3` e **executa** o `.py` (`Permission denied`, supervisor em
   loop com exit 127/2).

6. **`cloudflared` sempre pelo wrapper** (`cf` / `cf_bg` em `vps-lib.sh`):
   `proot -b $PREFIX/etc/resolv.conf:/etc/resolv.conf`, `SSL_CERT_FILE`, e
   `env -u TUNNEL_NAME -u TUNNEL_TOKEN`. Sem isso: DNS não resolve, certificado
   desconhecido, ou ele tenta um túnel nomeado (`Error locating origin cert`).

7. **Não rode dois `cloudflared`.** A config não declara `metrics:` justamente
   porque uma instância antiga viva faz a nova morrer com
   `bind: address already in use` e o site fica **530**.

8. **`vpsctl destroy` apaga banco e arquivos.** Nunca em produção sem ordem
   explícita do dono.

## Receitas

### Subir um serviço novo (com banco)

```bash
vpsctl new <nome> --tipo node|python [--sem-db] [--sem-redis] [--repo URL]
vpsctl env <nome>        # ajustar START_CMD/BUILD_CMD
vpsctl deploy <nome>
vpsctl doctor            # tem que fechar com "tudo certo"
```

### Publicar com domínio próprio (Cloudflare Tunnel, modo local)

```bash
vpsctl edge setup --local      # login no navegador; cria o túnel nomeado
vpsctl expose <nome> <sub>.<dominio>     # cria CNAME + recarrega Caddy
```

Pré-requisitos que já estão feitos no Fold: `TUNNEL_NAME` em `~/vps/etc/global.env`
e `~/vps/edge/credentials.json`.

### Publicar sem domínio (Tailscale Funnel)

```bash
vpsctl edge tailscale          # imprime o link de login, se preciso
vpsctl publico <nome> [/rota]  # https://<host>.ts.net/<rota>
vpsctl privado <nome>
```

O Funnel **remove o prefixo** antes de encaminhar (`/rota/x` chega como `/x`).
Por isso cada rota aponta direto para a porta do projeto — rotear por caminho no
Caddy não funcionaria. Projetos `--tipo static` ganham um Caddy próprio com
`try_files`, numa porta só deles, exatamente por isso.

### Publicar temporário (sem conta)

```bash
vpsctl rapido <nome>     # URL *.trycloudflare.com
vpsctl rapido off
```

URL aleatória, muda a cada restart. Serve para webhook/demo, não para endereço
fixo.

### Backup

Roda sozinho todo dia (`BACKUP_HORA`, padrão 3h) pelo watchdog; não instale cron
para isso. Para conferir ou forçar:

```bash
vpsctl backup status
vpsctl backup
```

Se mexer em dados importantes, rode `vpsctl backup` **antes** e confira com
`vpsctl backup status` (modo, repositório e número de snapshots) — backup vazio
passa silencioso.

Em modo restic, **nunca** aplique retenção por idade no destino: o `forget
--prune` do restic é quem poda. Um `rclone delete --min-age` no repositório
destrói o backup inteiro.

Três detalhes do restic no Android que custam tempo:

- **Código de saída 3 é sucesso.** O sistema nega `xattr` em `/data`, o restic
  avisa e sai com 3 mesmo salvando o snapshot. Tratar 3 como falha faz o backup
  rodar duas vezes.
- **Não existe `--no-xattrs`** no build do Termux; a flag derruba o comando.
- **A senha precisa existir fora do aparelho.** `vpsctl backup senha` publica a
  cópia de recuperação; sem ela, aparelho perdido = backup ilegível.

`vpsctl doctor` acusa `✖` quando o backup local ou o envio ao Drive passa de
48 h sem sucesso. Se você mudar a rotina, mantenha essa checagem: backup que
para em silêncio é o mesmo que não existir.

### Fazer o projeto aparecer certo no painel OLED (`vpsctl tela`)

O painel mostra os projetos **em função do uso** (mais requisições no último
minuto primeiro, depois CPU e memória) e lê isso de três lugares. Para o seu
projeto aparecer bem:

1. **Crie por `vpsctl new` e publique com `vpsctl expose <nome> <dominio>`.**
   O painel conta as requisições pelo `Host` no log de acesso do Caddy
   (`~/vps/logs/caddy-access.log`, JSON). Sem `DOMAIN` no `meta.env` não há
   contagem; tráfego direto em `127.0.0.1:<porta>` não é contado.
2. **Exponha `GET /api/health` → 200**, rápido, sem autenticação e sem consulta
   pesada (um `select 1` no máximo). O painel chama a cada 2 s (timeout de
   0,5 s) para mostrar estado e latência; se a rota não existir, cai para um
   teste TCP na porta (sem validar o que respondeu).
3. **Rode o app dentro da árvore do container** (`start.sh` → Supervisor →
   proot; o `meta.env` já traz `ALIAS=vps-<nome>`). CPU, memória e contagem de
   processos do projeto são somados pela árvore do proot desse alias. App que
   daemoniza com `setsid`/`nohup` para fora do container sai da conta.

Não é preciso instrumentar o app para contar requisições: o log do Caddy já
registra cada chamada HTTP. Trabalho fora de HTTP (worker, bot) não entra nas
requisições, mas aparece em CPU/memória se rodar no container.

O coletor lê do `meta.env` só `NOME`, `TIPO`, `PORT`, `DOMAIN`, `ALIAS` e
`ENABLED` — nunca senha — e não altera nada nos projetos.

### Antes de concluir qualquer mudança

```bash
vpsctl doctor                                   # local
curl -s https://<sub>.<dominio>/__vps/health    # borda (de fora da rede)
curl -s https://<sub>.<dominio>/               # app respondendo
```

Para um serviço novo com banco, prove também que o app lê o banco
(`vpsctl logs <nome>`, uma rota que faça SELECT) e que o backup roda
(`vpsctl backup`).

## Onde está cada coisa

| caminho | o que é |
|---|---|
| `~/vps/etc/global.env` | configuração do dono (portas, túnel, limites) |
| `~/vps/edge/` | Caddyfile, `cloudflared.yml`, `credentials.json`, binários |
| `~/vps/apps/<nome>/meta.env` | estado do projeto (porta, domínio, rota, banco) |
| `~/vps/logs/` | caddy, cloudflared, runner, tailscaled, `<app>.log` |
| `~/vps/state/` | pids, marcadores de tentativa |
| `$PREFIX/var/lib/proot-distro/containers/vps-<nome>/rootfs` | sistema do projeto |
| dentro do container | `/srv/app` (código), `/srv/app.env`, `/srv/secrets.env`, `/srv/logs` |

## Diagnóstico rápido por sintoma

| sintoma | causa provável | onde olhar |
|---|---|---|
| 502/503 no domínio | app não escutou ou morreu | `vpsctl logs <app>`, `srv/logs/app.err.log` |
| **530** no domínio | túnel não conectado | `~/vps/logs/cloudflared.log` (metrics/porta) |
| 404 no domínio | `DOMAIN`/`CNAME` errado ou Caddy sem a rota | `~/vps/edge/Caddyfile`, `vpsctl ls` |
| página em branco, asset 200 | build errado (base path) | `dist/index.html` |
| `initdb` travado | processo veio do adb (`runas_app`) | `/proc/self/attr/current` |
| `wrong ownership` no initdb | Postgres dentro do container | usar banco nativo |
| `could not create lock file "/tmp/..."` | socket em `/tmp` | `unix_socket_directories=$PREFIX/tmp` |
| supervisor em loop (exit 127/2) | `START_CMD` sem aspas / caminho errado | `srv/app.env`, `srv/logs/app.err.log` |
| port forwarding não funciona | **CGNAT** da operadora | `upnpc -l \| grep ExternalIPAddress` (100.64–127.x) |
| celular "sumiu" da rede | dormiu / trocou de rede | `vpsctl doctor`, Funnel continua no ar |

## Limites que não se contornam

Sem root: não há Docker daemon, `systemd`, portas < 1024, `tun`/`iptables`,
swap, nem cgroups. `proot-distro` não aninha. Um projeto = um processo.
