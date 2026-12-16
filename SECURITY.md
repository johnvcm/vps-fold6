# Segurança

O kit roda no seu próprio aparelho, com acesso à sua rede e aos seus dados.
Levamos os relatos a sério.

## Como relatar

- **Não abra uma issue pública** para vulnerabilidades.
- Use o *Report a vulnerability* do GitHub em **Security → Advisories** deste
  repositório (recomendado; fica privado entre você e o mantenedor). Se não
  conseguir, abra uma issue mínima pedindo contato privado, sem detalhes.
- Inclua: versão do kit (tag), versão do Android/Termux, passo a passo, impacto
  e o que você já tentou. **Remova tokens, chaves, IPs reais e prints de
  `secrets.env`/`global.env`** antes de enviar.

## Escopo

Vulnerabilidades nos scripts deste repositório: exposição indevida de portas,
escape do guard do Caddy, escrita fora do lugar em `vpsctl`/`install.sh`,
exposição de segredos em logs/backup/arquivos gerados, falha de autenticação
ou de permissões no que o kit configura.

Fora do escopo: vulnerabilidades no Termux, Android, proot-distro, Caddy,
cloudflared, Tailscale, restic, rclone ou nos apps que você instala — reporte
aos projetos donos. Configuração do seu aparelho (senha fraca, aparelho
desbloqueado, conta do Google comprometida) também não é do kit.

## Modelo de ameaça (resumo)

Leia [`docs/ARQUITETURA.md`](docs/ARQUITETURA.md) §5 e
[`docs/LICOES.md`](docs/LICOES.md) §7. Pontos que importam:

- **Exposição**: caddy/cloudflared expõem só o que você publica com
  `vpsctl expose`/`publico`; bancos ficam em `127.0.0.1` e o acesso é por SSH
  na tailnet. O guard do Caddy libera só localhost e `100.64.0.0/10`.
- **Segredos**: vão em `/srv/secrets.env` (chmod 600) e `~/vps/etc/global.env`
  (600); um deploy nunca deve reescrever `secrets.env`. O backup inclui esses
  arquivos — trate o destino remoto como sensível.
- **Backup**: o restic cifra no cliente; a senha fica em `restic.pass` e a
  cópia de recuperação em `BACKUP_RECOVERY_REMOTE`. Quem tiver o Drive *e* a
  senha lê o backup.
- **Sem root**: o kit não pede root nem desbloqueia o bootloader; também não
  isola redes entre projetos (a rede é compartilhada com o Android).
