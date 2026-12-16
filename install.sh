#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# install.sh — instala o VPS no Termux (idempotente, pode rodar de novo)
#
#   bash install.sh
#
# O que faz:
#   1. instala pacotes do Termux (proot-distro, openssh, curl, git...)
#   2. copia o kit para ~/vps
#   3. baixa caddy e cloudflared (binários estáticos ARM64)
#   4. configura SSH por chave
#   5. registra o boot automático (Termux:Boot)
#   6. sobe o watchdog
# ============================================================================
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VPS_HOME="${VPS_HOME:-$HOME/vps}"
EDGE_DIR="$VPS_HOME/edge"

C_RESET=$'\e[0m'; C_RED=$'\e[31m'; C_GRN=$'\e[32m'
C_YEL=$'\e[33m'; C_CYA=$'\e[36m'; C_BLD=$'\e[1m'
info() { printf '%s›%s %s\n' "$C_CYA" "$C_RESET" "$*"; }
ok()   { printf '%s✔%s %s\n' "$C_GRN" "$C_RESET" "$*"; }
warn() { printf '%s!%s %s\n' "$C_YEL" "$C_RESET" "$*" >&2; }
die()  { printf '%s✖%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

printf '\n%s VPS no Galaxy Z Fold 6 — instalação%s\n' "$C_BLD" "$C_RESET"
printf '%s────────────────────────────────────────%s\n\n' "$C_YEL" "$C_RESET"

# ---------------------------------------------------------------- 0. ambiente
[ -n "${PREFIX:-}" ] && [ -d "$PREFIX" ] || die "rode isto dentro do Termux (não no adb, não no proot)"
command -v pkg >/dev/null 2>&1 || die "pkg não encontrado — Termux instalado corretamente?"

# ---------------------------------------------------------------- 1. pacotes
info "atualizando pacotes do Termux (pode demorar um pouco)"
apt -o Dpkg::Options::=--force-confold update >/dev/null 2>&1 || warn "apt update falhou; seguindo"

# 'pkg' exige um espelho escolhido (symlink). Quem edita sources.list na mão
# deixa esse link faltando e o pkg reclama. Recria apontando para o default.
[ -e "$PREFIX/etc/termux/chosen_mirrors" ] || \
  ln -sf "$PREFIX/etc/termux/mirrors/default" "$PREFIX/etc/termux/chosen_mirrors" 2>/dev/null || true

info "instalando proot-distro, openssh, curl, git, tar, nano, procps, termux-api"
PKGS="proot-distro python openssh curl git tar xz-utils nano procps termux-tools termux-api postgresql redis rclone"
apt -o Dpkg::Options::=--force-confold install -y $PKGS >/dev/null 2>&1 \
  || apt -o Dpkg::Options::=--force-confold full-upgrade -y >/dev/null 2>&1 || true

missing=""
for c in proot-distro curl git tar ssh; do
  command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
done
[ -z "$missing" ] || die "faltando:$missing — rode 'apt update && apt full-upgrade -y' e tente de novo"

# Termux com upgrade parcial: libcurl novo + openssl velho = "cannot locate
# symbol SSL_set_quic_tls_early_data_enabled". Só um full-upgrade resolve.
if ! curl -fsSL --max-time 20 https://packages.termux.dev/apt/termux-main/dists/stable/Release -o /dev/null 2>/dev/null; then
  warn "curl quebrado (upgrade parcial) — corrigindo com apt full-upgrade"
  apt -o Dpkg::Options::=--force-confold full-upgrade -y >/dev/null 2>&1 || true
  curl -fsSL --max-time 20 https://packages.termux.dev/apt/termux-main/dists/stable/Release -o /dev/null 2>/dev/null \
    || die "curl continua quebrado: rode 'apt full-upgrade -y' na mão e tente de novo"
fi

# proot-distro 5.x (containers OCI) é obrigatório: 4.x usa outro layout e
# não tem install --name / copy / ps / kill.
if ! proot-distro ps -q >/dev/null 2>&1; then
  warn "proot-distro antigo (4.x). Atualizando..."
  pkg upgrade -y proot-distro >/dev/null 2>&1 || true
  proot-distro ps -q >/dev/null 2>&1 || \
    die "preciso do proot-distro 5.x. Rode: pkg upgrade proot-distro"
fi
ok "pacotes prontos (proot-distro 5.x)"

# ---------------------------------------------------------------- 2. estrutura
info "copiando kit para $VPS_HOME"
mkdir -p "$VPS_HOME"/{bin,etc,apps,logs,state,edge/bin,backups,docs}
cp -R "$KIT/bin/." "$VPS_HOME/bin/"
cp -R "$KIT/etc/." "$VPS_HOME/etc/"
[ -d "$KIT/docs" ] && cp -R "$KIT/docs/." "$VPS_HOME/docs/"
chmod +x "$VPS_HOME/bin/"*
ok "estrutura em $VPS_HOME"

# ---------------------------------------------------------------- 2b. bancos
# Postgres e Redis rodam NATIVOS no Termux, não dentro do container: no proot
# o initdb aborta com "data directory has wrong ownership" (o proot emula root
# e o processo roda como postgres). Usa as mesmas funções do vpsctl, que criam
# o cluster se faltar, aplicam a config e sobem. Isolamento: 1 banco/usuário
# por projeto (e um índice de Redis por projeto).
info "preparando Postgres e Redis nativos"
# shellcheck disable=SC1091
. "$VPS_HOME/bin/vps-lib.sh"
ensure_dirs
load_global
if pg_ensure; then
  ok "postgres em 127.0.0.1:$PG_PORT"
else
  warn "postgres não subiu — veja $LOG_DIR/initdb.log e $LOG_DIR/postgresql.log"
fi
if redis_ensure; then
  ok "redis em 127.0.0.1:$REDIS_PORT"
else
  warn "redis não subiu — rode: pkg install redis"
fi

# ---------------------------------------------------------------- 3. binários
download() { # url destino nome [comando_verificar]
  local url=$1 dst=$2 nome=$3 ver="${4:---version}"
  if [ -x "$dst" ] && "$dst" $ver >/dev/null 2>&1; then
    ok "$3 já instalado"
    return 0
  fi
  info "baixando $3"
  curl -fsSL --retry 3 --max-time 300 "$url" -o "$dst.tmp" || { warn "falhou baixar $3"; rm -f "$dst.tmp"; return 1; }
  chmod +x "$dst.tmp"
  mv "$dst.tmp" "$dst"
  "$dst" $ver >/dev/null 2>&1 || { warn "$3 baixou mas não executa neste Android"; return 1; }
  ok "$3 pronto"
}

download "https://caddyserver.com/api/download?os=linux&arch=arm64" \
         "$EDGE_DIR/bin/caddy" "caddy" "version"
download "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-arm64" \
         "$EDGE_DIR/bin/cloudflared" "cloudflared" "--version"

# Tailscale: é o caminho para publicar SEM domínio (Funnel). O binário é estático
# e roda em modo userspace (sem root, sem /dev/net/tun). Falha aqui não impede o
# resto — só o modo público sem domínio fica indisponível.
if [ -x "$EDGE_DIR/bin/tailscaled" ] && "$EDGE_DIR/bin/tailscaled" --version >/dev/null 2>&1; then
  ok "tailscale já instalado"
else
  info "baixando tailscale (modo público sem domínio)"
  TS_VER=$(curl -fsSL --max-time 30 https://pkgs.tailscale.com/stable/ 2>/dev/null \
             | grep -oE 'tailscale_[0-9.]+_arm64\.tgz' | sed 's/tailscale_//; s/_arm64\.tgz//' \
             | sort -V | tail -1)
  if [ -n "$TS_VER" ]; then
    TS_TMP="${TMPDIR:-$PREFIX/tmp}/ts.tgz"
    if curl -fsSL --retry 2 --max-time 300 \
         "https://pkgs.tailscale.com/stable/tailscale_${TS_VER}_arm64.tgz" -o "$TS_TMP" \
       && tar -xzf "$TS_TMP" -C "$EDGE_DIR/bin" tailscale tailscaled 2>/dev/null; then
      chmod +x "$EDGE_DIR/bin/tailscale" "$EDGE_DIR/bin/tailscaled"
      ok "tailscale $TS_VER instalado"
    else
      warn "não baixei o tailscale — o modo público sem domínio fica off"
    fi
    rm -f "$TS_TMP"
  else
    warn "não descobri a versão do tailscale (sem rede?)"
  fi
fi

# ---------------------------------------------------------------- 4. config
if [ -f "$VPS_HOME/etc/global.env" ]; then
  ok "global.env preservado (não sobrescrevi)"
else
  cp "$VPS_HOME/etc/global.env.example" "$VPS_HOME/etc/global.env"
  ok "global.env criado (edite depois se quiser)"
fi
# global.env guarda configuração do dono (e pode ter token): só o dono lê.
chmod 600 "$VPS_HOME/etc/global.env" 2>/dev/null || true

# ---------------------------------------------------------------- 5. SSH
info "configurando SSH (porta 8022)"
mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
[ -f "$HOME/.ssh/id_ed25519" ] || ssh-keygen -t ed25519 -N "" -f "$HOME/.ssh/id_ed25519" -C "vps-fold6" >/dev/null
touch "$HOME/.ssh/authorized_keys" && chmod 600 "$HOME/.ssh/authorized_keys"

if [ "${VPS_NO_PROMPT:-0}" != "1" ] && [ -t 0 ]; then
  echo
  echo "Cole a chave pública do SEU computador (ssh-ed25519 ...) e Enter."
  echo "Deixe vazio para pular e usar senha (defina com: passwd)."
  printf '> '
  read -r pubkey || true
  if [ -n "${pubkey:-}" ]; then
    grep -qxF "$pubkey" "$HOME/.ssh/authorized_keys" || echo "$pubkey" >> "$HOME/.ssh/authorized_keys"
    ok "chave adicionada"
    SSHD_CONF="$PREFIX/etc/ssh/sshd_config"
    if [ -f "$SSHD_CONF" ] && ! grep -q '^PasswordAuthentication no' "$SSHD_CONF"; then
      printf '\nPasswordAuthentication no\n' >> "$SSHD_CONF"
      ok "senha SSH desativada (só chave)"
    fi
  fi
fi

pkill -f "sshd" 2>/dev/null || true
sshd 2>/dev/null || true
ok "sshd rodando na porta 8022"
IP=$( (ifconfig 2>/dev/null || ip -4 addr 2>/dev/null) | awk '/inet /{print $2}' | grep -v '^127\.' | head -1)
echo "   IP local:      ${IP:-veja em Configurações > Wi-Fi}"
echo "   chave pública dessa máquina:"; sed 's/^/     /' "$HOME/.ssh/id_ed25519.pub"

# ---------------------------------------------------------------- 6. boot
info "registrando boot automático"
mkdir -p "$HOME/.termux/boot"
cp "$VPS_HOME/etc/termux-boot-90-vps.sh" "$HOME/.termux/boot/90-vps.sh"
chmod +x "$HOME/.termux/boot/90-vps.sh"
ok "~/.termux/boot/90-vps.sh instalado"
warn "se o app Termux:Boot não estiver instalado, instale do GitHub e abra uma vez —
       sem ele o VPS não volta sozinho depois de um reboot"

# ---------------------------------------------------------------- 7. CLI
ln -sf "$VPS_HOME/bin/vpsctl" "$PREFIX/bin/vpsctl"
ok "comando 'vpsctl' disponível"

# ---------------------------------------------------------------- 8. runner
info "iniciando watchdog"
pkill -f "vps-runner.sh" 2>/dev/null || true
termux-wake-lock >/dev/null 2>&1 || true
nohup "$VPS_HOME/bin/vps-runner.sh" >> "$VPS_HOME/logs/boot.log" 2>&1 &
sleep 3

# ---------------------------------------------------------------- resumo
printf '\n%s────────────────────────────────────────%s\n' "$C_YEL" "$C_RESET"
ok "instalação concluída"
printf '\n%sComece por aqui:%s\n\n' "$C_BLD" "$C_RESET"
cat <<'EOF'
  vpsctl doctor                      # vê se está tudo de pé
  vpsctl ls                          # lista projetos

  # criar um projeto Python com Postgres
  vpsctl new sma --tipo python --repo https://github.com/voce/sma.git

  # publicar com HTTPS
  vpsctl edge setup                  # configura o Cloudflare Tunnel
  vpsctl expose sma sma.seudominio.com

  # acessar de outro computador (Tailscale ou mesma rede)
  ssh -p 8022 u0_aXXX@IP_DO_CELULAR
EOF
printf '\n%sLembretes:%s\n' "$C_BLD" "$C_RESET"
cat <<'EOF'
  • Configurações > Bateria > Proteção da bateria → Máximo (80%)
  • Configurações > Bateria → Termux: "Não restrito"
  • Opções do desenvolvedor → "Desativar restrições de processos filhos"
  • Termux:Boot instalado e aberto uma vez
EOF
printf '\n'
