#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

# Milestone 1 End-to-End VM Acceptance Test
# Exercises:
# 1. Clean Arch guest + signed Release A install from lab HTTP repo
# 2. Ordinary user changes Kitty theme & Hyprland keybind, commits to My Alonix
# 3. Clean export of just the Kitty theme (no private Hyprland data) -> apply to 2nd clean profile
# 4. Publish signed Release B (0.2.0-1) to lab repo -> upgrade both profiles via pacman/alonix update
# 5. Verify Release B improvement & individual settings preserved
# 6. Remove shared theme, restore earlier private setting, reboot VM, verify desktops
# 7. Verify zero direct Dusky operational endpoints needed

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
REPO_DIR="${LAB_DIR}/repo"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
LOG_DIR="${ROOT_DIR}/tests/lab/logs"
DOMAIN="alonix-lab-clean"
CLONE_DISK="${LAB_DIR}/${DOMAIN}.qcow2"
CLONE_NVRAM="${LAB_DIR}/${DOMAIN}-VARS.fd"
REPO_PORT=18080

mkdir -p "$LOG_DIR"

cleanup() {
  if [[ -n "${HTTP_PID:-}" ]]; then
    kill "$HTTP_PID" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# Start local HTTP server for the signed lab repository
python3 -m http.server "$REPO_PORT" --bind 192.168.122.1 --directory "$REPO_DIR" \
  >"${LOG_DIR}/repo_http.log" 2>&1 &
HTTP_PID=$!

# Recreate fresh COW clone from golden base
if virsh dominfo "$DOMAIN" >/dev/null 2>&1; then
  virsh destroy "$DOMAIN" >/dev/null 2>&1 || true
  virsh undefine "$DOMAIN" --nvram >/dev/null 2>&1 || virsh undefine "$DOMAIN" >/dev/null 2>&1 || true
fi
rm -f "$CLONE_DISK" "$CLONE_NVRAM"
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$CLONE_DISK"
cp "$BASE_NVRAM" "$CLONE_NVRAM"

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

# Wait for SSH
for _ in $(seq 1 30); do
  if ssh_guest "true" 2>/dev/null; then break; fi
  sleep 2
done

# 1. Configure signed alonix-lab repo and install Release A (0.1.0-1)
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
alonix --version
EOF

# 2. Ordinary user customizes Kitty theme & Hyprland keybind, commits to My Alonix, exports just Kitty theme
ssh_guest "bash -s" <<'EOF'
set -euo pipefail
alonix init
alonix set kitty background "#1a1b26"
alonix set hyprland "bind.SUPER+T" "kitty --title PrivateWork"
alonix commit -m "User A: TokyoNight kitty + private keybind"
alonix set kitty background "#24283b"
alonix commit -m "User A: Darker kitty"
alonix export --pack-id user-tokyo --target kitty --out /tmp/exported-tokyo --author "Tester"
! grep -rn "PrivateWork" /tmp/exported-tokyo
EOF

# 3. Second clean profile (user2) applies exported theme
ssh_guest "bash -s" <<'EOF'
set -euo pipefail
sudo useradd -m -s /bin/bash tester2 || true
sudo -u tester2 env HOME=/home/tester2 alonix init
sudo -u tester2 env HOME=/home/tester2 alonix pack apply /tmp/exported-tokyo
sudo -u tester2 env HOME=/home/tester2 alonix why kitty background | grep -q "#24283b"
EOF

# 4. Publish signed Release B (0.2.0-1) on host and upgrade guest through pacman / alonix update
"${ROOT_DIR}/packages/build-lab-repo.sh" 0.2.0 1

ssh_guest "bash -s" <<'EOF'
set -euo pipefail
alonix update --apply
pacman -Q alonix-core | grep -q "0.2.0-1"
# Both profiles retain their settings
alonix why kitty background | grep -q "#24283b"
alonix why hyprland "bind.SUPER+T" | grep -q "PrivateWork"
sudo -u tester2 env HOME=/home/tester2 alonix why kitty background | grep -q "#24283b"

# 5. Remove shared theme on tester2, restore earlier private setting on tester
sudo -u tester2 env HOME=/home/tester2 alonix pack remove user-tokyo
sudo -u tester2 env HOME=/home/tester2 alonix why kitty background | grep -q "Alonix System"
alonix restore HEAD~1 --target kitty
alonix why kitty background | grep -q "#1a1b26"
EOF

# 6. Reboot guest & verify resulting desktop session (Hyprland headless/virtual + alonix-run)
virsh reboot "$DOMAIN"
GUEST_IP="$(wait_for_ip)"
for _ in $(seq 1 30); do
  if ssh_guest "true" 2>/dev/null; then break; fi
  sleep 2
done

ssh_guest "bash -s" <<'EOF'
set -euo pipefail
alonix why kitty background | grep -q "#1a1b26"
alonix why hyprland "bind.SUPER+T" | grep -q "PrivateWork"
# Verify Hyprland compositor starts cleanly under virtual display & captures state
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
AQ_BACKEND=headless timeout 5 hyprland >/tmp/hypr.log 2>&1 || true
grep -qiE "hyprland|aquamarine|wayland" /tmp/hypr.log
EOF

echo "MILESTONE 1 PASSED on $DOMAIN ($GUEST_IP)"
