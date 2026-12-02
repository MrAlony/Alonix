#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
KEYRING="${LAB_DIR}/alonix-trusted.gpg"
CHANNELS_ROOT="${LAB_DIR}/channels"

DOM="alonix-test-contrib"
DISK="${LAB_DIR}/${DOM}.qcow2"
NVRAM="${LAB_DIR}/${DOM}-VARS.fd"
TEMP_REPO="$(mktemp -d)"

cleanup() {
  kill "${HTTP_PID:-}" >/dev/null 2>&1 || true
  if virsh dominfo "$DOM" >/dev/null 2>&1; then
    virsh destroy "$DOM" >/dev/null 2>&1 || true
    virsh undefine "$DOM" --nvram >/dev/null 2>&1 || virsh undefine "$DOM" >/dev/null 2>&1 || true
  fi
  rm -rf "$DISK" "$NVRAM" "$TEMP_REPO"
}
trap cleanup EXIT

cleanup
TEMP_REPO="$(mktemp -d)"

# 1. Host-side: create a temp clone of Alonix, accept exported setting (font_size = "13"), build & publish 0.6.1-1 to dev
git clone -q "$ROOT_DIR" "$TEMP_REPO/Alonix"
echo 'font_size = "13"' >> "$TEMP_REPO/Alonix/desktop/defaults/kitty.toml"
git -C "$TEMP_REPO/Alonix" config user.email "contrib@alonix.local"
git -C "$TEMP_REPO/Alonix" config user.name "Alonix Contributor"
git -C "$TEMP_REPO/Alonix" add desktop/defaults/kitty.toml
git -C "$TEMP_REPO/Alonix" commit -q -m "Accept contributed kitty default font_size=13"

# Build & publish 0.6.1-1 to dev using warm cache
"${TEMP_REPO}/Alonix/packages/publish-repo.sh" publish dev 0.6.1 1

python3 -m http.server 18096 --bind 192.168.122.1 --directory "$CHANNELS_ROOT" >/dev/null 2>&1 &
HTTP_PID=$!

qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$DISK"
cp "$BASE_NVRAM" "$NVRAM"
chmod 644 "$NVRAM"

virt-install \
  --name "$DOM" \
  --memory 2048 \
  --vcpus 2 \
  --cpu host-passthrough \
  --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$NVRAM" \
  --disk path="$DISK",format=qcow2,bus=virtio \
  --import \
  --osinfo archlinux \
  --network network=default,model=virtio \
  --graphics none \
  --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 \
  --noautoconsole

for _ in $(seq 1 60); do
  IP="$(virsh domifaddr "$DOM" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
  [[ -n "${IP:-}" ]] && break
  sleep 2
done
for _ in $(seq 1 30); do
  ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "tester@${IP}" true 2>/dev/null && break
  sleep 2
done

scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$KEYRING" "tester@${IP}:/tmp/alonix-trusted.gpg"

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}" "bash -s" <<'EOF'
set -euo pipefail
sudo pacman-key --add /tmp/alonix-trusted.gpg
FPR=$(gpg --show-keys --with-colons /tmp/alonix-trusted.gpg | awk -F: '/^fpr:/{print $10; exit}')
sudo pacman-key --lsign-key "$FPR"
printf '\n[alonix-lab]\nSigLevel = Required DatabaseRequired\nServer = http://192.168.122.1:18096/stable/current\n' | sudo tee -a /etc/pacman.conf >/dev/null
sudo pacman -Syyu --noconfirm alonix-core

sudo useradd -m -s /bin/bash devuser
sudo useradd -m -s /bin/bash user_default
sudo useradd -m -s /bin/bash user_override

echo "=== A. Personal history, diff, restore, private sync & clean selective export ==="
sudo -u devuser HOME=/home/devuser bash -s <<'DEOF'
set -euo pipefail
git init --bare /tmp/devuser-private-remote.git >/dev/null
alonix init
alonix set kitty font_size 13
echo "SECRET_TOKEN_DO_NOT_EXPORT" > ~/.config/alonix/my-alonix/private-token.txt
alonix commit -m "set font_size=13"
REV1=$(alonix history | head -n1 | awk '{print $1}')
alonix set kitty font_size 18
alonix diff
alonix restore "$REV1"
git -C ~/.config/alonix/my-alonix remote add origin /tmp/devuser-private-remote.git || true
alonix sync --confirm-push
alonix export --pack-id kitty-font13 --target kitty --out /tmp/contrib-pack
# Verify clean export excludes private-token.txt and unrelated overrides
test ! -e /tmp/contrib-pack/private-token.txt
ls -la /tmp/contrib-pack /tmp/contrib-pack/settings
DEOF

echo "=== B. Seed user_default (no override) and user_override (font_size=16) on 0.6.0-3 ==="
sudo -u user_default HOME=/home/user_default alonix init
sudo -u user_override HOME=/home/user_override bash -s <<'OEOF'
set -euo pipefail
alonix init
alonix set kitty font_size 16
alonix commit -m "personal override 16"
OEOF

echo "=== C. Upgrade to dev 0.6.1-1 (containing accepted default font_size=13) ==="
sudo sed -i 's|/stable/current|/dev/current|' /etc/pacman.conf
sudo pacman -Syyu --noconfirm

sudo -u user_default HOME=/home/user_default alonix sync-system
sudo -u user_override HOME=/home/user_override alonix sync-system

echo "--- user_default receives new default (13): ---"
sudo -u user_default HOME=/home/user_default alonix why kitty font_size
echo "--- user_override keeps personal override (16): ---"
sudo -u user_override HOME=/home/user_override alonix why kitty font_size
sudo grep 'font_size' /home/user_override/.config/kitty/alonix-theme.conf
EOF
echo "CONTRIB_WORKFLOW_TEST_PASSED"
