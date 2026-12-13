# Changelog

Formato: [Keep a Changelog](https://keepachangelog.com/pt-BR/1.1.0/) ·
versionamento semântico. Cada tag `vX.Y.Z` corresponde a um estado que rodou no
aparelho.

## [1.0.0] — 2026-12-13

Primeira versão considerada estável: o kit instalou, publicou com domínio,
migrou um app real (MeuApp) do GCP e está rodando 24/7 no Fold.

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
