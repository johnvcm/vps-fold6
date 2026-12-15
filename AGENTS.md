# AGENTS.md

Este repositório é o **kit que transforma um Galaxy Z Fold 6 (Android + Termux)
em servidor pessoal**. Se você é um agente automatizando deploys aqui, leia
`docs/AGENTES.md` antes de qualquer comando: ele fixa as regras que quebram o
servidor de forma silenciosa.

## Regras de ouro

1. **Suba tudo pelo app Termux, nunca por `adb shell run-as`.** Processo nascido
   em `runas_app` faz o `initdb` do Postgres travar para sempre.
2. **Nunca reescreva `app.env` inteiro num deploy.** Chaves e senhas vão em
   `/srv/secrets.env` (chmod 600); um deploy que troca `app.env` apaga segredo.
3. **Bancos são nativos no Termux** (um banco e um usuário por projeto), não
   dentro do container.
4. **Não existe `/tmp` gravável.** Use `mktemp` / `$PREFIX/tmp`.
5. **`app.env` é lido com `source`:** valor com espaço exige aspas
   (`START_CMD="python3 /srv/app/app.py"`).
6. **`cloudflared` só pelo wrapper** (`cf`/`cf_bg`), e **um túnel só** — dois
   processos dão `530`.
7. **`vpsctl destroy` apaga banco e arquivos.** Nunca sem ordem explícita.
8. **Sempre escute em `127.0.0.1`.** Quem expõe é o Caddy/túnel, não o app.

## Publicar um serviço novo

```bash
vpsctl new <nome> --tipo node|python [--repo URL]
vpsctl env <nome>                       # START_CMD/BUILD_CMD
vpsctl deploy <nome>
vpsctl expose <nome> <sub>.<dominio>    # Cloudflare Tunnel, HTTPS válido
vpsctl doctor                           # tem que fechar "tudo certo"
```

Sem domínio: `vpsctl publico <nome> /rota` (Tailscale Funnel) ou
`vpsctl rapido <nome>` (URL temporária).

Esqueleto pronto para copiar: `examples/app-node/` — um processo que serve
`dist/` e `/api/*` na mesma porta, sem CORS.

## Ver o estado real antes de inventar

Não confie em documentação para saber o que está rodando — pergunte ao aparelho:

```bash
vpsctl ls          # projetos, portas, domínios, estado, RAM/disco livres
vpsctl publico     # URLs do Funnel
vpsctl doctor      # tudo que deveria estar vivo
vpsctl backup status
```

Antes de criar um projeto, `vpsctl ls` evita escolher porta ocupada (o `new` já
aloca a próxima livre, mas o mapa ajuda a entender o ambiente).

## Verificar antes de dizer que acabou

```bash
vpsctl doctor
curl -s https://<sub>.<dominio>/__vps/health      # borda
curl -s https://<sub>.<dominio>/                  # app
vpsctl backup status                              # rotina de backup
```

## Git

- **`main` é o que roda no aparelho.** Não commite direto nela sem necessidade.
- Trabalhe em branch: `feat/…`, `fix/…`, `docs/…`.
- Commits em **Conventional Commits**, em português, no imperativo
  (`feat(backup): rotina diária…`). O corpo explica *por que*, não *o que*.
- Merge com `--no-ff` (o histórico mostra o agrupamento).
- Tags `vX.Y.Z` marcam versões do kit que foram para o aparelho; ver
  `CHANGELOG.md`.

## Mapa rápido

| caminho | o que é |
|---|---|
| `install.sh` | instala tudo (idempotente) |
| `bin/vpsctl` | CLI: new, deploy, expose, backup, doctor |
| `bin/vps-lib.sh` | estado, portas, bancos, Caddy, túnel, backup |
| `bin/vps-runner.sh` | watchdog (serviços + backup diário) |
| `bin/vps-boot.sh` | ordem de subida após reboot |
| `etc/provision-project.sh` | roda dentro do container |
| `docs/AGENTES.md` | **contrato operacional (leia primeiro)** |
| `docs/ARQUITETURA.md` | por que proot, CGNAT, SELinux, túnel |
| `docs/EXEMPLOS.md` | receitas por tipo de projeto |
| `docs/LICOES.md` | aprendizados de implantação (cache/SW, login Google, SSE, agente de IA) |
| `examples/app-node/` | esqueleto API + SPA numa porta |
| `bin/vps-tela.py` · `bin/vps-tela.html` | painel OLED local (`vpsctl tela`): coletor + página |
