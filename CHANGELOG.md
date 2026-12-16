# Changelog

Formato: [Keep a Changelog](https://keepachangelog.com/pt-BR/1.1.0/) ·
versionamento semântico. Cada tag `vX.Y.Z` corresponde a um estado que rodou no
aparelho.

## [1.7.1] — 2026-12-16

### Corrigido

- **Segurança — guard de `remote_ip` no Caddy**: o `gen_caddyfile` não gerava o
  guard prometido pela documentação. Qualquer aparelho na mesma Wi-Fi acessava
  `:8080` (rotas por caminho, Host dos domínios e o painel `/__vps/tela/`).
  Agora cada site (`:8080` e `:8443`) roda dentro de um `route` com o guard
  primeiro (`127.0.0.1`, `::1`, `100.64.0.0/10` e a ULA do Tailscale); o resto
  recebe **403**. Validado no aparelho: LAN 403, tailnet e domínio público 200.
- `install.sh` aplica `chmod 600` em `~/vps/etc/global.env` (novo ou existente).
- `vpsctl edge setup --local` aplica `chmod 600` em `credentials.json` e o
  estado do Tailscale (`$HOME/.ts`) fica `700`.

### Mudado

- Workflow `checagens` fixa `actions/checkout` por SHA (v4.2.2) e ganhou
  `.github/dependabot.yml` (atualizações semanais de GitHub Actions).
- Histórico do git reescrito com `git filter-repo` para trocar nome/domínio do
  app pessoal de exemplo por `MeuApp`/`meuapp`/`seudominio.com` em todos os
  commits antigos — sem segredos reais no histórico (varredura de tokens, IPs
  e chaves antes e depois); backup em bundle fora do repositório.

## [1.7.0] — 2026-12-16

### Adicionado

- **Preparação para código aberto**: licença MIT, `CONTRIBUTING.md`,
  `SECURITY.md` (modelo de ameaça e como relatar), `CODE_OF_CONDUCT.md`,
  templates de issue e pull request, `CODEOWNERS`, `.github/workflows/checks.yml`
  (sintaxe dos scripts shell, compilação do coletor Python e exemplo sem
  domínio pessoal).
- `.gitignore` cobre `global.env`, `app.env`, `secrets.env`, `*.pass`, `.env`,
  `__pycache__/` e artefatos locais.
- Exemplos de backup/restore com nomes genéricos (`meuapp`); casos em
  `docs/LICOES.md` sem domínio ou nome de projeto pessoal.

## [1.6.0] — 2026-12-15

### Adicionado

- **Tela cheia no painel OLED**: botão "Tela cheia" no rodapé e toque em
  qualquer lugar do painel entram em fullscreen (o listener certo é `click`;
  `pointerdown` não conta como gesto para a Fullscreen API no Chrome Android).
- **Atalho em tela cheia (PWA)**: manifest + ícones 192/512 gerados pelo
  coletor (`~/vps/tela/`) com `display: fullscreen` — "Adicionar à tela
  inicial" no Chrome abre o painel sem barra de endereço. Caddy serve
  `/__vps/tela/*` com `application/manifest+json` no manifest.
- Layout da tela de capa passou a usar as bordas laterais (margem de 8 px em
  vez de 16 px) e tipografia maior (relógio, bateria, núcleos, temperaturas,
  projetos, sistema e processos), mantendo ajuste sem rolagem nem corte de
  360×780 a 412×968 e no dobrável aberto (673×841 e 841×673).

## [1.5.0] — 2026-12-15

### Adicionado

- **Painel OLED v2 (`vpsctl tela`)**, redesenhado para usar a tela toda:
  - relógio em **horário de Brasília** (o aparelho está em GMT — o relógio
    usava a hora errada);
  - **uso e frequência dos 8 núcleos** (lidos do `cpuidle` de cada núcleo, já
    que o `top` do Android não mostra por núcleo) e uso total;
  - **projetos ordenados pelo uso**: requisições no último minuto (log de
    acesso do Caddy em JSON, por `Host`), CPU instantânea e memória por
    container (árvore do proot), latência do `GET /api/health` (fallback TCP);
  - temperatura, memória, armazenamento, backup, serviços de base e processos
    do servidor;
  - layout de altura fixa (`100dvh`) sem rolagem: tela de capa 360×780 a
    412×968 (com faixa segura no topo para o furo da câmera) e Fold aberto
    673×841 / 841×673, sem cortes nem overflow;
  - processos do Android (`com.termux*`) fora da lista.
- Caddy: `log` nas rotas e `format json` no log de acesso — necessário para
  contar requisições por projeto.
- `docs/AGENTES.md`: contrato de uso dos projetos (publicar com
  `vpsctl expose`, expor `GET /api/health` → 200 rápido, rodar dentro do
  container sem daemonizar).

## [1.4.1] — 2026-12-15

### Adicionado

- **Painel OLED se atualiza sozinho por completo**: além dos dados (a cada 2 s),
  o coletor agora informa em `stats.json` a identidade da página instalada
  (`pagina`: mtime + tamanho de `index.html`). A aba aberta compara com a versão
  que carregou e se recarrega quando o HTML mudar num novo deploy (com
  `Cache-Control: no-store` na página para o reload trazer o arquivo novo).
- **Wake lock sobrevive ao reload**: o estado "acordado" fica em
  `localStorage`; ao recarregar, o painel não mostra a abertura de novo e pede
  o *wake lock* direto (se o navegador recusar sem toque, volta a abertura para
  a tela não apagar em silêncio). O primeiro toque devolve a tela cheia e, se o
  lock sumir com a aba visível, ele é re-pedido (ao voltar a ficar visível e a
  cada 20 s).

## [1.4.0] — 2026-12-15

### Adicionado

- **Painel OLED (`vpsctl tela`)**: deixa o Fold mostrando os stats do servidor em
  preto puro — relógio, bateria (carga, temperatura, tomada), CPU com frequência
  dos 4 clusters, temperaturas (CPU/GPU/memória/bateria), memória,
  armazenamento, serviços com latência, backup e processos por memória.
  - Coletor `bin/vps-tela.py` (Python stdlib) grava `~/vps/tela/stats.json` a
    cada 2 s; página `bin/vps-tela.html` lê via `/__vps/stats.json`.
  - Rotas no Caddy (`/__vps/tela/` e `/__vps/stats.json`) dentro do `:8080`
    local (local não sai para a internet).
  - Tela cheia + *wake lock* ao tocar em "Acender" (tela não apaga).
  - Layout responsivo: cabe exato no Fold aberto (673×841 e 841×673) e vira 2
    colunas no ecrã de capa.
  - `vpsctl tela [abrir|parar|status]`; o watchdog reergue o coletor e ele
    volta após reboot quando ativado uma vez.

## [1.3.0] — 2026-12-14

### Adicionado

- **`EXTRA_HOSTS`**: expõe um mesmo app num segundo hostname do túnel, direto na
  porta do app (ex.: `EXTRA_HOSTS="auth.seudominio.com=9004"`). Usado para o
  login com Google no app Android pelo navegador do sistema. Aplicar com
  `vpsctl edge restart` (e criar o CNAME do novo host).
- **`docs/LICOES.md`**: aprendizados de implantação destilados de um app real —
  streaming SSE atrás do túnel, login Google (GIS no navegador + OAuth pelo
  navegador do sistema no app), cache de SPA/service worker, agente de IA
  (orçamento, cache de prompt, contexto, paralelo, retry), backup e checklist
  para o próximo projeto.

## [1.2.0] — 2026-12-14

### Adicionado

- **Cópia de recuperação do backup**: `vpsctl backup senha` publica a senha do
  repositório e um `COMO-RESTAURAR.txt` em `BACKUP_RECOVERY_REMOTE` (fora do
  repositório). O `backup init` publica automaticamente quando a variável está
  definida. Sem isso, aparelho perdido significava backups ilegíveis.
- Documentação do trade-off de segurança (protege contra Google/arquivo
  isolado/aparelho roubado; não contra conta do Drive comprometida).

### Corrigido

- `--no-xattrs` não existe no restic 0.20 do Termux (derrubava o backup).
- Saída com código 3 (xattr negado no Android) é sucesso, não falha.

## [1.1.0] — 2026-12-14

### Adicionado

- **Modo restic** no backup diário: snapshots deduplicados e incrementais,
  cifrados no cliente, com retenção 7 diários / 4 semanais / 6 mensais
  (`RESTIC_REPOSITORY`, `RESTIC_KEEP_*`). O `.tgz` continua disponível como
  fallback quando o restic não está configurado.
- `vpsctl backup init` cria a senha do repositório (`~/vps/etc/restic.pass`,
  0600) e o repositório.

### Corrigido

- `restic backup` sai com código **3** no Android (xattr negado em `/data`) mesmo
  salvando o snapshot; era tratado como falha e o `.tgz` rodava por cima.
- Retenção por idade (`rclone delete --min-age`) nunca toca no repositório
  restic — faria o backup inteiro desaparecer. O `prune` do restic poda.
- `prune` passou a rodar só aos domingos (reescreve pacotes, ~1 min).

### Medido

Dois snapshots completos do mesmo conteúdo no Drive: **1,754 MiB → 1,813 MiB**
(59 KB de diferença) para 3,47 MiB de dados. No modo `.tgz` seriam 1,7 MB por
dia, para sempre.

## [1.0.0] — 2026-12-13

Primeira versão considerada estável: o kit instalou, publicou com domínio,
migrou um app real de outro provedor e está rodando 24/7 no Fold.

### Adicionado

- **Backup diário automático** pelo watchdog (sem `cron`, que morre no Android):
  um `.tgz` por dia com bancos (`pg_dump`), `/srv` dos projetos, configs da borda
  e `segredos.tgz` (túnel, tailnet, SSH) para restore completo.
- **Envio para o Google Drive** por `rclone` (`RCLONE_REMOTE`), com retenção de
  `BACKUP_DIAS` nos dois lados.
- **Vigia no `doctor`**: acusa `✖` se o backup local ou o envio passarem de 48 h
  sem sucesso.
- `vpsctl backup [agora|status|drive]`.
- **Tailscale Funnel** (`vpsctl publico/privado`) e **túnel rápido** temporário
  (`vpsctl rapido`), para publicar sem domínio.
- `docs/AGENTES.md`: contrato operacional com invariantes, receitas e
  diagnóstico por sintoma.
- `AGENTS.md` na raiz e `examples/app-node/` (API + SPA na mesma porta).
- `vps-boot.sh`: ordem de subida (SSH → bancos → túnel → watchdog).

### Corrigido (achados rodando de verdade)

- `initdb` travava em `selecting default max_connections` quando o processo vinha
  do `adb` (domínio SELinux `runas_app`).
- `unix_socket_directories` em `/tmp` matava o Postgres no Android
  (`could not create lock file`).
- `START_CMD` sem aspas fazia o supervisor executar o `.py` (`exit 127/2`).
- `cloudflared` sem `proot -b` (resolv.conf) e sem `SSL_CERT_FILE` não resolvia
  DNS nem confiava no certificado.
- `metrics:` na config do túnel causava `bind: address already in use` → site em
  `530`.
- `env -u TUNNEL_NAME` necessário, senão o binário tentava túnel nomeado
  (`Error locating origin cert`).
- Funnel remove o prefixo do caminho: rotear por caminho no Caddy não funciona;
  cada rota aponta para a porta do projeto, e estático ganha Caddy próprio.
- `doctor` com `termux-battery-status` pendurava fora do app (`timeout`).

### Notas

- Acesso direto por port forwarding exige IPv4 público; em CGNAT (WAN em
  `100.64.0.0/10`) só túnel funciona.
- O `rclone` avisa que o `client_id` compartilhado será fortemente limitado a
  partir de abril/2027 — criar um próprio é recomendado antes disso.
