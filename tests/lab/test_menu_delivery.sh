#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
KEYRING="${LAB_DIR}/alonix-trusted.gpg"

GEN_080="$(ls -d "${LAB_DIR}"/channels/stable/generations/*-0.8.0-1-* | tail -n 1)"
GEN_080_REL="${GEN_080#"${LAB_DIR}/channels/"}"

DOM_UPG="alonix-test-menu-upg"
DOM_FRESH="alonix-test-menu-fresh"
DISK_UPG="${LAB_DIR}/${DOM_UPG}.qcow2"
DISK_FRESH="${LAB_DIR}/${DOM_FRESH}.qcow2"
DISK_TAMPER="${LAB_DIR}/${DOM_FRESH}-tamper.qcow2"
NVRAM_UPG="${LAB_DIR}/${DOM_UPG}-VARS.fd"
NVRAM_FRESH="${LAB_DIR}/${DOM_FRESH}-VARS.fd"
SRV_PID=""

cleanup() {
  if [[ -n "${SRV_PID:-}" ]]; then kill "$SRV_PID" >/dev/null 2>&1 || true; fi
  for d in "$DOM_UPG" "$DOM_FRESH"; do
    if virsh dominfo "$d" >/dev/null 2>&1; then
      virsh destroy "$d" >/dev/null 2>&1 || true
      virsh undefine "$d" --nvram >/dev/null 2>&1 || virsh undefine "$d" >/dev/null 2>&1 || true
    fi
  done
  rm -f "$DISK_UPG" "$DISK_FRESH" "$DISK_TAMPER" "$NVRAM_UPG" "$NVRAM_FRESH"
}
trap cleanup EXIT

cleanup
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$DISK_UPG"
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$DISK_FRESH"
qemu-img create -f qcow2 "$DISK_TAMPER" 24G
cp "$BASE_NVRAM" "$NVRAM_UPG"
cp "$BASE_NVRAM" "$NVRAM_FRESH"
chmod 644 "$NVRAM_UPG" "$NVRAM_FRESH"

pkill -f alonix-repo-server.sh || true
sleep 1
"${ROOT_DIR}/packages/alonix-repo-server.sh" >/dev/null 2>&1 &
SRV_PID=$!
sleep 1

start_vm() {
  local dom="$1" disk="$2" nvram="$3"
  virt-install \
    --name "$dom" \
    --memory 2048 --vcpus 2 --cpu host-passthrough --machine q35 \
    --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$nvram" \
    --disk path="$disk",format=qcow2,bus=virtio \
    --import --osinfo archlinux --network network=default,model=virtio \
    --graphics none --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 --noautoconsole
}

wait_ip() {
  local dom="$1" ip=""
  for _ in $(seq 1 60); do
    ip="$(virsh domifaddr "$dom" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
    [[ -n "$ip" ]] && break
    sleep 2
  done
  for _ in $(seq 1 40); do
    ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "tester@${ip}" true 2>/dev/null && break
    sleep 2
  done
  echo "$ip"
}

start_vm "$DOM_UPG" "$DISK_UPG" "$NVRAM_UPG"
start_vm "$DOM_FRESH" "$DISK_FRESH" "$NVRAM_FRESH"
IP_UPG="$(wait_ip "$DOM_UPG")"
IP_FRESH="$(wait_ip "$DOM_FRESH")"

setup_repo_and_user() {
  local ip="$1" repo_url="$2" user="$3"
  scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$KEYRING" "tester@${ip}:/tmp/alonix-trusted.gpg"
  ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${ip}" "bash -s" <<EOF
set -euo pipefail
sudo pacman-key --add /tmp/alonix-trusted.gpg
FPR=\$(gpg --show-keys --with-colons /tmp/alonix-trusted.gpg | awk -F: '/^fpr:/{print \$10; exit}')
sudo pacman-key --lsign-key "\$FPR"
if ! grep -q '^\[alonix-lab\]' /etc/pacman.conf; then
  printf '\n[alonix-lab]\nSigLevel = Required DatabaseRequired\nServer = %s\n' "$repo_url" | sudo tee -a /etc/pacman.conf >/dev/null
else
  sudo sed -i 's|SigLevel = .*|SigLevel = Required DatabaseRequired|' /etc/pacman.conf
  sudo sed -i 's|Server = .*|Server = '"$repo_url"'|' /etc/pacman.conf
fi
sudo pacman -Syyu --noconfirm alonix-core
if ! id "$user" >/dev/null 2>&1; then
  sudo useradd -m -G wheel -s /bin/bash "$user"
fi
echo '${user}:AlonixTest!23' | sudo chpasswd
echo '%wheel ALL=(ALL:ALL) ALL' | sudo tee /etc/sudoers.d/10-wheel >/dev/null
sudo chmod 440 /etc/sudoers.d/10-wheel
sudo mkdir -p "/home/${user}/.ssh"
sudo cp /home/tester/.ssh/authorized_keys "/home/${user}/.ssh/authorized_keys"
sudo chown -R "${user}:${user}" "/home/${user}/.ssh"
sudo chmod 700 "/home/${user}/.ssh"
sudo chmod 600 "/home/${user}/.ssh/authorized_keys"
EOF
}

echo "=== 1. Existing account installed at 0.8.0-1 with kitty.font_size=17 ==="
setup_repo_and_user "$IP_UPG" "http://192.168.122.1:18080/${GEN_080_REL}" "alonixadmin"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_UPG}" "bash -s" <<'EOF'
set -euo pipefail
test "$(pacman -Q alonix-core)" = "alonix-core 0.8.0-1"
! grep -q 'alonix_diagnostics' /usr/share/alonix/desktop/actions.toml
alonix init
alonix set kitty font_size 17
alonix commit -m "personal font_size=17"
grep -q 'font_size 17' ~/.config/kitty/alonix-theme.conf
EOF

echo "=== 2. Upgrade existing account 0.8.0-1 -> 0.8.1-1 via alonix update --apply ==="
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP_UPG}" "sudo sed -i 's|Server = .*|Server = http://192.168.122.1:18080/stable/current|' /etc/pacman.conf"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_UPG}" "bash -s" <<'EOF'
set -euo pipefail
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
test "$(pacman -Q alonix-core)" = "alonix-core 0.8.1-1"
grep -q '\[actions.alonix_diagnostics\]' /usr/share/alonix/desktop/actions.toml
grep -q 'Alonix Build & Hardware Report' /usr/share/alonix/desktop/actions.toml
grep -q 'font_size 17' ~/.config/kitty/alonix-theme.conf

# Test alonix commit / restore / export without private secrets
alonix set kitty font_size 21
grep -q 'font_size 21' ~/.config/kitty/alonix-theme.conf
alonix restore HEAD
grep -q 'font_size 17' ~/.config/kitty/alonix-theme.conf
EXPORT_DIR="$(mktemp -d)"
alonix export --pack-id kitty-font17 --target kitty --out "$EXPORT_DIR/pack"
find "$EXPORT_DIR/pack" -type f > "$EXPORT_DIR/list.txt"
! grep -qE '(authorized_keys|id_ed25519|id_rsa|\.gnupg|AlonixTest)' "$EXPORT_DIR/list.txt"
rm -rf "$EXPORT_DIR"
echo "UPGRADED_ACCOUNT_MENU_AND_PROFILE_OK"
EOF

echo "=== 3. Fresh account installed directly from 0.8.1-1 ==="
setup_repo_and_user "$IP_FRESH" "http://192.168.122.1:18080/stable/current" "freshuser"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "freshuser@${IP_FRESH}" "bash -s" <<'EOF'
set -euo pipefail
test "$(pacman -Q alonix-core)" = "alonix-core 0.8.1-1"
alonix init
grep -q '\[actions.alonix_diagnostics\]' /usr/share/alonix/desktop/actions.toml
grep -q 'Alonix Build & Hardware Report' /usr/share/alonix/desktop/actions.toml
echo "FRESH_ACCOUNT_MENU_OK"
EOF

echo "=== 4. Tampered offline package rejection check (before any disk write) ==="
virsh attach-disk "$DOM_FRESH" "$DISK_TAMPER" vdb --driver qemu --subdriver qcow2 --live
sleep 1
scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "${ROOT_DIR}/installer/alonix-install" "tester@${IP_FRESH}:/tmp/alonix-install"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP_FRESH}" "bash -s" <<'EOF'
set -euo pipefail
mkdir -p /tmp/tamper_repo
cd /tmp/tamper_repo
curl -fsSLO "http://192.168.122.1:18080/stable/current/alonix-lab.asc"
PKG_NAME="$(curl -fsSL "http://192.168.122.1:18080/stable/current/" | grep -oE '[0-9a-f]+-alonix-core-0\.8\.1-1-x86_64\.pkg\.tar\.zst' | head -n 1)"
curl -fsSLO "http://192.168.122.1:18080/stable/current/${PKG_NAME}"
curl -fsSLO "http://192.168.122.1:18080/stable/current/${PKG_NAME}.sig"
python3 - "$PKG_NAME" <<'PY'
import sys
with open(sys.argv[1], "r+b") as f:
    b = bytearray(f.read())
    b[len(b)//2] ^= 0xFF
    f.seek(0); f.write(b)
PY
set +e
OUT="$(sudo python3 /tmp/alonix-install --mode whole-disk-erase --disk /dev/vdb --offline-repo /tmp/tamper_repo --keyring /tmp/tamper_repo/alonix-lab.asc --state-file /tmp/tamper_state.json --yes 2>&1)"
RC=$?
set -e
echo "TAMPER_RC=$RC"
echo "$OUT" | tail -n 5
test "$RC" -ne 0
echo "$OUT" | grep -q "SAFETY STOP: tampered or untrusted package"
test -z "$(sudo blkid /dev/vdb || true)"
echo "TAMPER_REJECTION_VERIFIED"
EOF

echo "MENU_DELIVERY_TEST_PASSED"
