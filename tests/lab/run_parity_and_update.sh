#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
BASE_DISK="${ALONIX_BASE_DISK:-${LAB_DIR}/alonix-lab-base.qcow2}"
BASE_NVRAM="${ALONIX_BASE_NVRAM:-${LAB_DIR}/alonix-lab-base-VARS.fd}"
REPO_DIR="${LAB_DIR}/repo"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
SHOT_DIR="${ROOT_DIR}/tests/lab/screenshots"
RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
DOMAIN="alonix-test-${RUN_ID}"
CLONE_DISK="${LAB_DIR}/${DOMAIN}.qcow2"
CLONE_NVRAM="${LAB_DIR}/${DOMAIN}-VARS.fd"
REPO_PORT=18080

if [[ "$DOMAIN" == "alonix-lab-parity" ]]; then
  echo "Refusing to overwrite protected review VM alonix-lab-parity" >&2
  exit 1
fi

mkdir -p "$SHOT_DIR"

cleanup() {
  if [[ -n "${HTTP_PID:-}" ]]; then
    kill "$HTTP_PID" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

python3 -m http.server "$REPO_PORT" --bind 192.168.122.1 --directory "$REPO_DIR" \
  >/dev/null 2>&1 &
HTTP_PID=$!

if virsh dominfo "$DOMAIN" >/dev/null 2>&1; then
  virsh destroy "$DOMAIN" >/dev/null 2>&1 || true
  virsh undefine "$DOMAIN" --nvram >/dev/null 2>&1 || virsh undefine "$DOMAIN" >/dev/null 2>&1 || true
fi
rm -f "$CLONE_DISK" "$CLONE_NVRAM"
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$CLONE_DISK"
cp "$BASE_NVRAM" "$CLONE_NVRAM"
chmod 644 "$CLONE_NVRAM"

virt-install \
  --name "$DOMAIN" \
  --memory 4096 \
  --vcpus 4 \
  --cpu host-passthrough \
  --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$CLONE_NVRAM" \
  --disk path="$CLONE_DISK",format=qcow2,bus=virtio \
  --import \
  --osinfo archlinux \
  --network network=default,model=virtio \
  --graphics spice,listen=127.0.0.1 \
  --video virtio \
  --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 \
  --serial pty \
  --noautoconsole

wait_for_ip() {
  for _ in $(seq 1 60); do
    ip="$(virsh domifaddr "$DOMAIN" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
    if [[ -n "$ip" ]]; then
      echo "$ip"
      return 0
    fi
    sleep 2
  done
  return 1
}

GUEST_IP="$(wait_for_ip)"
echo "Guest '$DOMAIN' up at $GUEST_IP"

ssh_guest() {
  ssh -i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${GUEST_IP}" "$@"
}

for _ in $(seq 1 30); do
  if ssh_guest "true" 2>/dev/null; then break; fi
  sleep 2
done

# 1. Install signed alonix-core 0.3.0-1 and create fresh user 'alonixuser' with tty1 autologin
ssh_guest "bash -s" <<EOF
set -euo pipefail
curl -fsSL "http://192.168.122.1:${REPO_PORT}/alonix-lab.asc" -o /tmp/alonix-lab.asc
sudo pacman-key --add /tmp/alonix-lab.asc
FPR=\$(gpg --show-keys --with-colons /tmp/alonix-lab.asc | awk -F: '/^fpr:/ {print \$10; exit}')
sudo pacman-key --lsign-key "\$FPR"
if ! grep -q '^\[alonix-lab\]' /etc/pacman.conf; then
  printf '\n[alonix-lab]\nSigLevel = Required DatabaseOptional\nServer = http://192.168.122.1:${REPO_PORT}\n' | sudo tee -a /etc/pacman.conf >/dev/null
fi
sudo pacman -Syu --noconfirm alonix-core

sudo useradd -m -G wheel,video,render,seat -s /bin/bash alonixuser
echo "alonixuser ALL=(ALL) NOPASSWD: ALL" | sudo tee /etc/sudoers.d/99-alonixuser >/dev/null
sudo chmod 440 /etc/sudoers.d/99-alonixuser
sudo mkdir -p /home/alonixuser/.ssh
sudo cp /home/tester/.ssh/authorized_keys /home/alonixuser/.ssh/authorized_keys
sudo chown -R alonixuser:alonixuser /home/alonixuser/.ssh
sudo chmod 700 /home/alonixuser/.ssh
sudo chmod 600 /home/alonixuser/.ssh/authorized_keys

sudo -u alonixuser env HOME=/home/alonixuser alonix init
B64_BP="aWYgWyAtaiAiIiBdOyB0aGVuIHRydWU7IGZpCg=="
B64_BP=\$(printf 'if [ -z "\${WAYLAND_DISPLAY:-}" ] && [ "\$(tty)" = "/dev/tty1" ]; then\n  exec start-hyprland 2>/tmp/hypr-tty1.log || exec Hyprland 2>/tmp/hypr-tty1.log\nfi\n' | base64 -w0)
echo 'aWYgWyAteiAiJHtXQVlMQU5EX0RJU1BMQVk6LX0iIF0gJiYgWyAiJCh0dHkpIiA9ICIvZGV2L3R0eTEiIF07IHRoZW4KICBleGVjIHN0YXJ0LWh5cHJsYW5kIDI+L3RtcC9oeXByLXR0eTEubG9nIHx8IGV4ZWMgSHlwcmxhbmQgMj4vdG1wL2h5cHItdHR5MS5sb2cKZmkK' | base64 -d | sudo -u alonixuser tee -a /home/alonixuser/.bash_profile >/dev/null

sudo mkdir -p /etc/systemd/system/getty@tty1.service.d
sudo tee /etc/systemd/system/getty@tty1.service.d/autologin.conf >/dev/null <<'AUTO'
[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -f -- \\u' --noclear --autologin alonixuser %I \$TERM
AUTO
EOF

virsh reboot "$DOMAIN"
GUEST_IP="$(wait_for_ip)"
for _ in $(seq 1 30); do
  if ssh_guest "true" 2>/dev/null; then break; fi
  sleep 2
done

# Wait for graphical session to settle
sleep 8
virsh screenshot "$DOMAIN" "${SHOT_DIR}/01_idle_desktop.png"

ssh_user() {
  ssh -i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixuser@${GUEST_IP}" "$@"
}

# Verify Waybar, awww, Hyprland, and keybinds in live graphical session
ssh_user "bash -s" <<'EOF'
set -euo pipefail
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export HYPRLAND_INSTANCE_SIGNATURE="$(ls "$XDG_RUNTIME_DIR/hypr" | head -n1)"
export WAYLAND_DISPLAY="wayland-1"

pgrep -a Hyprland
pgrep -a waybar
pgrep -a awww-daemon
awww query
hyprctl binds -j | python -c '
import json,sys
bindings=json.load(sys.stdin)
for mask,key,name in [(64,"space","Alonix Spotlight"),(72,"space","Alonix Control Center"),(65,"w","Windows in Alonix"),(64,"q","Launch Terminal"),(64,"d","Smart Float")]:
    matches=[b["description"] for b in bindings if b["modmask"]==mask and b["key"].lower()==key and not b["release"] and not b["submap"]]
    if matches != [name]:
        raise SystemExit(f"{mask}+{key}: expected {name}, got {matches}")
'
EOF
virsh send-key "$DOMAIN" KEY_LEFTMETA KEY_SPACE
ssh_user 'for i in {1..30}; do pgrep -xf "rofi .* -show spotlight .*" >/dev/null && exit 0; sleep 0.2; done; exit 1'
virsh screenshot "$DOMAIN" "${SHOT_DIR}/02_spotlight.png"

# Dismiss spotlight and open Kitty + Store
ssh_user "bash -s" <<'EOF'
set -euo pipefail
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export HYPRLAND_INSTANCE_SIGNATURE="$(ls "$XDG_RUNTIME_DIR/hypr" | head -n1)"
export WAYLAND_DISPLAY="wayland-1"
pkill -x rofi || true
hyprctl dispatch exec "alonix-run kitty --title AlonixStore -e /usr/bin/alonix-store"
sleep 3
EOF
virsh screenshot "$DOMAIN" "${SHOT_DIR}/03_store.png"

# Close Store, test Cooling & Windows-in-Dusky fallback status
ssh_user "bash -s" <<'EOF'
set -euo pipefail
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export HYPRLAND_INSTANCE_SIGNATURE="$(ls "$XDG_RUNTIME_DIR/hypr" | head -n1)"
export WAYLAND_DISPLAY="wayland-1"
pkill -x kitty || true
windows-in-dusky status
dusky-cooling status

# Personal override before Release B upgrade
alonix set kitty background "#1a1b26"
alonix commit -m "alonixuser: personal kitty bg"
alonix set kitty background "#24283b"
alonix commit -m "alonixuser: darker kitty bg"
EOF

echo "PARITY PHASE COMPLETE on $DOMAIN ($GUEST_IP)"
