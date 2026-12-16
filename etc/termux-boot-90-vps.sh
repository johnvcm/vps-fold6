#!/data/data/com.termux/files/usr/bin/sh
# ============================================================================
# Termux:Boot — starts the VPS after an Android reboot.
# Installed by install.sh at ~/.termux/boot/90-vps.sh
#
# Prerequisite: Termux:Boot app installed AND opened once (registers boot).
# This file runs in the app SELinux domain (untrusted_app). Important:
# do not start the VPS from adb, because under `runas_app` the Postgres initdb hangs.
# ============================================================================
termux-wake-lock >/dev/null 2>&1

# SSH (the VPS "console") — starts first, so it does not depend on the rest.
sshd >/dev/null 2>&1 || true

# Wait for the network/storage to be ready (Android unlocks the disk
# only after the PIN, when a password is configured)
sleep 10

if [ -x "$HOME/vps/bin/vps-boot.sh" ]; then
  nohup "$HOME/vps/bin/vps-boot.sh" >> "$HOME/vps/logs/boot.log" 2>&1 &
elif [ -x "$HOME/vps/bin/vps-runner.sh" ]; then
  nohup "$HOME/vps/bin/vps-runner.sh" >> "$HOME/vps/logs/boot.log" 2>&1 &
fi
