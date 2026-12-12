#!/data/data/com.termux/files/usr/bin/sh
# ============================================================================
# Termux:Boot — sobe o VPS depois de um reboot do Android.
# Instalado por install.sh em ~/.termux/boot/90-vps.sh
#
# Pré-requisito: app Termux:Boot instalado E aberto uma vez (registra o boot).
# Este arquivo roda no domínio SELinux do app (untrusted_app). Importante:
# não inicie o VPS por adb, porque em `runas_app` o initdb do Postgres trava.
# ============================================================================
termux-wake-lock >/dev/null 2>&1

# SSH (o "console" do VPS) — sobe primeiro, para não depender do resto.
sshd >/dev/null 2>&1 || true

# Espera a rede/armazenamento ficarem prontos (o Android desbloqueia o disco
# só depois do PIN, quando há senha configurada)
sleep 10

if [ -x "$HOME/vps/bin/vps-boot.sh" ]; then
  nohup "$HOME/vps/bin/vps-boot.sh" >> "$HOME/vps/logs/boot.log" 2>&1 &
elif [ -x "$HOME/vps/bin/vps-runner.sh" ]; then
  nohup "$HOME/vps/bin/vps-runner.sh" >> "$HOME/vps/logs/boot.log" 2>&1 &
fi
