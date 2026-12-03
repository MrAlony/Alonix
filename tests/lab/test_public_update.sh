#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
KEYRING="${LAB_DIR}/alonix-trusted.gpg"
PUBLIC_URL="https://mralony.github.io/Alonix/repo/stable/current"

DOM="alonix-test-pub-upg"
DISK="${LAB_DIR}/${DOM}.qcow2"
NVRAM="${LAB_DIR}/${DOM}-VARS.fd"

cleanup() {
  if virsh dominfo "$DOM" >/dev/null 2>&1; then
    virsh destroy "$DOM" >/dev/null 2>&1 || true
    virsh undefine "$DOM" --nvram >/dev/null 2>&1 || virsh undefine "$DOM" >/dev/null 2>&1 || true
  fi
  rm -f "$DISK" "$NVRAM"
}
trap cleanup EXIT

cleanup
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$DISK"
cp "$BASE_NVRAM" "$NVRAM"
chmod 644 "$NVRAM"

virt-install \
  --name "$DOM" \
  --memory 2048 --vcpus 2 --cpu host-passthrough --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$NVRAM" \
  --disk path="$DISK",format=qcow2,bus=virtio \
  --import --osinfo archlinux --network network=default,model=virtio \
  --graphics none --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 --noautoconsole

for _ in $(seq 1 60); do
  IP="$(virsh domifaddr "$DOM" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
  [[ -n "${IP:-}" ]] && break
  sleep 2
done
for _ in $(seq 1 40); do
  ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "tester@${IP}" true 2>/dev/null && break
  sleep 2
done

echo "=== 1. Install 0.8.1-1 directly from public GitHub Pages HTTPS endpoint ==="
scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$KEYRING" "tester@${IP}:/tmp/alonix-trusted.gpg"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}" "bash -s" <<EOF
set -euo pipefail
sudo pacman-key --add /tmp/alonix-trusted.gpg
FPR=\$(gpg --show-keys --with-colons /tmp/alonix-trusted.gpg | awk -F: '/^fpr:/{print \$10; exit}')
sudo pacman-key --lsign-key "\$FPR"
# Install 0.8.1-1 package directly from public HTTPS endpoint first
PKG_081="0d3f70ef9ad0-alonix-core-0.8.1-1-x86_64.pkg.tar.zst"
curl -fsSL "${PUBLIC_URL}/\${PKG_081}" -o "/tmp/\${PKG_081}"
curl -fsSL "${PUBLIC_URL}/\${PKG_081}.sig" -o "/tmp/\${PKG_081}.sig"
sudo pacman -Sy --noconfirm
sudo pacman -U --noconfirm "/tmp/\${PKG_081}"
printf '\n[alonix-lab]\nSigLevel = Required DatabaseRequired\nServer = %s\n' "${PUBLIC_URL}" | sudo tee -a /etc/pacman.conf >/dev/null
sudo useradd -m -G wheel -s /bin/bash alonixadmin
echo 'alonixadmin:AlonixTest!23' | sudo chpasswd
echo '%wheel ALL=(ALL:ALL) ALL' | sudo tee /etc/sudoers.d/10-wheel >/dev/null
sudo chmod 440 /etc/sudoers.d/10-wheel
sudo mkdir -p /home/alonixadmin/.ssh
sudo cp /home/tester/.ssh/authorized_keys /home/alonixadmin/.ssh/authorized_keys
sudo chown -R alonixadmin:alonixadmin /home/alonixadmin/.ssh
sudo chmod 700 /home/alonixadmin/.ssh
sudo chmod 600 /home/alonixadmin/.ssh/authorized_keys
EOF

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP}" "bash -s" <<'EOF'
set -euo pipefail
test "$(pacman -Q alonix-core)" = "alonix-core 0.8.1-1"
alonix init
alonix set kitty font_size 17
alonix commit -m "personal font_size=17"
grep -q 'font_size 17' ~/.config/kitty/alonix-theme.conf
echo "=== 2. Check independent Alonix & Arch status ==="
alonix update
echo "=== 3. Upgrade 0.8.1-1 -> 0.8.2-1 from public GitHub Pages HTTPS ==="
python3 -c '
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp("alonix", ["alonix", "update", "--apply"])
buf = b""
sent = False
while True:
    try:
        data = os.read(fd, 4096)
        if not data: break
        sys.stdout.buffer.write(data); sys.stdout.flush()
        buf += data
        if not sent and b"password" in buf.lower():
            os.write(fd, b"AlonixTest!23\n")
            sent = True
    except OSError:
        break
_, status = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(status))
'
test "$(pacman -Q alonix-core)" = "alonix-core 0.8.2-1"
test -x /usr/bin/alonix-wifi
test -x /usr/bin/alonix-welcome
test -x /usr/bin/alonix-updater-ui
pacman -Q ttf-atkinson-hyperlegible otf-font-awesome linux-firmware wireless-regdb >/dev/null
grep -q '\[actions.alonix_welcome\]' /usr/share/alonix/desktop/actions.toml
grep -q 'font_size 17' ~/.config/kitty/alonix-theme.conf
echo "PUBLIC_GITHUB_PAGES_UPDATE_DELIVERED_OK"
EOF

echo "=== 4. Verify unreachable endpoint reports accurate Alonix failure ==="
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}" "sudo sed -i 's|Server = .*|Server = https://127.0.0.1:19999/nonexistent|' /etc/pacman.conf"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP}" "alonix update | grep -qi 'unreachable'"
echo "UNREACHABLE_ENDPOINT_DIAGNOSTIC_OK"
echo "PUBLIC_UPDATE_TEST_PASSED"
