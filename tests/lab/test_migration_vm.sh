#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
DEV_REPO="${LAB_DIR}/channels/dev/current"

DOMAIN="alonix-test-mig"
DISK="${LAB_DIR}/${DOMAIN}.qcow2"
NVRAM="${LAB_DIR}/${DOMAIN}-VARS.fd"

cleanup() {
  kill "${HTTP_PID:-}" >/dev/null 2>&1 || true
  if virsh dominfo "$DOMAIN" >/dev/null 2>&1; then
    virsh destroy "$DOMAIN" >/dev/null 2>&1 || true
    virsh undefine "$DOMAIN" --nvram >/dev/null 2>&1 || virsh undefine "$DOMAIN" >/dev/null 2>&1 || true
  fi
  rm -f "$DISK" "$NVRAM"
}
trap cleanup EXIT

cleanup
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$DISK"
cp "$BASE_NVRAM" "$NVRAM"
chmod 644 "$NVRAM"

python3 -m http.server 18092 --bind 192.168.122.1 --directory "$DEV_REPO" >/dev/null 2>&1 &
HTTP_PID=$!

virt-install \
  --name "$DOMAIN" \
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
  IP="$(virsh domifaddr "$DOMAIN" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
  [[ -n "${IP:-}" ]] && break
  sleep 2
done
for _ in $(seq 1 30); do
  ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "tester@${IP}" true 2>/dev/null && break
  sleep 2
done

scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "${ROOT_DIR}/integrations/migration/alonix-migrate" "${LAB_DIR}/alonix-trusted.gpg" "tester@${IP}:/tmp/"

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}" "bash -s" <<'EOF'
set -euo pipefail
sudo pacman-key --add /tmp/alonix-trusted.gpg
FPR=$(gpg --show-keys --with-colons /tmp/alonix-trusted.gpg | awk -F: '/^fpr:/{print $10; exit}')
sudo pacman-key --lsign-key "$FPR"
if ! grep -q '^\[alonix-lab\]' /etc/pacman.conf; then
  printf '\n[alonix-lab]\nSigLevel = Required DatabaseRequired\nServer = http://192.168.122.1:18092\n' | sudo tee -a /etc/pacman.conf >/dev/null
else
  sudo sed -i 's|Server = http://192.168.122.1:[0-9]*.*|Server = http://192.168.122.1:18092|' /etc/pacman.conf
fi
sudo pacman -Syyu --noconfirm alonix-core rsync sqlite
chmod +x /tmp/alonix-migrate

sudo useradd -m -u 1500 -s /bin/bash legacyuser
sudo useradd -m -u 1600 -s /bin/bash migrateduser

sudo -u legacyuser HOME=/home/legacyuser bash -s <<'LEOF'
set -euo pipefail
mkdir -p ~/dusky ~/Projects/app1 ~/.mozilla/firefox/default ~/.var/app/com.example.App/config ~/.ssh ~/.local/share/keyrings ~/Downloads ~/Documents
echo "LEGACY_DUSKY" > ~/dusky/README.md
echo "#!/bin/sh" > ~/fix_dusky_hardware.sh
echo "FLATPAK_APP_DATA=1" > ~/.var/app/com.example.App/config/prefs.conf

git -C ~/Projects/app1 init -q
git -C ~/Projects/app1 config user.email "dev@alonix.local"
git -C ~/Projects/app1 config user.name "Dev"
echo "v1" > ~/Projects/app1/main.txt
git -C ~/Projects/app1 add main.txt
git -C ~/Projects/app1 commit -q -m "init"
echo "dirty_uncommitted" >> ~/Projects/app1/main.txt

sqlite3 ~/.mozilla/firefox/default/places.sqlite "CREATE TABLE moz_places(id INTEGER PRIMARY KEY, url TEXT); INSERT INTO moz_places(url) VALUES('https://alonix.local');"
echo "SYNTHETIC_PRIVATE_KEY" > ~/.ssh/id_ed25519
chmod 600 ~/.ssh/id_ed25519
echo "SYNTHETIC_KEYRING" > ~/.local/share/keyrings/login.keyring
truncate -s 10M ~/Downloads/sparse.img
echo "target" > ~/Documents/target.txt
ln -s target.txt ~/Documents/link.txt

alonix init
alonix set kitty font_size 15
alonix commit -m "personal font 15"
LEOF

sudo -u legacyuser HOME=/home/legacyuser /tmp/alonix-migrate inventory --home /home/legacyuser --out /tmp/mig-inv.json
sudo -u legacyuser HOME=/home/legacyuser /tmp/alonix-migrate preview --home /home/legacyuser
sudo -u legacyuser HOME=/home/legacyuser /tmp/alonix-migrate backup --home /home/legacyuser --dest /tmp/mig-backup

sudo /tmp/alonix-migrate restore --backup-dir /tmp/mig-backup --target-home /home/migrateduser --target-user migrateduser

echo "=== Verify restored migrateduser (UID 1600 != 1500) ==="
sudo -u migrateduser HOME=/home/migrateduser bash -s <<'MEOF'
set -euo pipefail
test "$(id -u)" = "1600"
test ! -e ~/dusky
test ! -e ~/fix_dusky_hardware.sh
test "$(cat ~/.var/app/com.example.App/config/prefs.conf)" = "FLATPAK_APP_DATA=1"
sqlite3 ~/.mozilla/firefox/default/places.sqlite "SELECT url FROM moz_places;" | grep -q "https://alonix.local"
git -C ~/Projects/app1 status --short | grep -q "M main.txt"
test "$(stat -c '%a' ~/.ssh/id_ed25519)" = "600"
test "$(stat -c '%u' ~/.ssh/id_ed25519)" = "1600"
test "$(stat -c '%s %b' ~/Downloads/sparse.img)" = "10485760 0"
test "$(readlink ~/Documents/link.txt)" = "target.txt"
grep -q 'font_size 15' ~/.config/kitty/alonix-theme.conf
MEOF
sudo grep -q '"status": "user_sign_in_required"' /tmp/mig-backup/acceptance-report.json
echo "MIGRATION_VM_TEST_PASSED"
EOF