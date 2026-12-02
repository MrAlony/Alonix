#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
KEYRING="${LAB_DIR}/alonix-trusted.gpg"

SLIRP_DISK="${LAB_DIR}/alonix-test-slirp.qcow2"
SLIRP_NVRAM="${LAB_DIR}/alonix-test-slirp-VARS.fd"
RET_DOM="alonix-test-ret"
RET_DISK="${LAB_DIR}/${RET_DOM}.qcow2"
RET_NVRAM="${LAB_DIR}/${RET_DOM}-VARS.fd"

cleanup() {
  if [[ -n "${QEMU_SLIRP_PID:-}" ]]; then kill "$QEMU_SLIRP_PID" >/dev/null 2>&1 || true; fi
  if virsh dominfo "$RET_DOM" >/dev/null 2>&1; then
    virsh destroy "$RET_DOM" >/dev/null 2>&1 || true
    virsh undefine "$RET_DOM" --nvram >/dev/null 2>&1 || virsh undefine "$RET_DOM" >/dev/null 2>&1 || true
  fi
  rm -f "$SLIRP_DISK" "$SLIRP_NVRAM" "$RET_DISK" "$RET_NVRAM"
}
trap cleanup EXIT

cleanup
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$SLIRP_DISK"
cp "$BASE_NVRAM" "$SLIRP_NVRAM"
chmod 644 "$SLIRP_NVRAM"

qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$RET_DISK"
cp "$BASE_NVRAM" "$RET_NVRAM"
chmod 644 "$RET_NVRAM"

# 1. Start SLIRP client (QEMU user-mode networking, OUTSIDE 192.168.122.0/24 libvirt bridge!)
cp /usr/share/edk2/x64/OVMF_CODE.4m.fd /tmp/OVMF_CODE_SLIRP.fd
qemu-system-x86_64 \
  -enable-kvm -cpu host -m 2048 -smp 2 \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/x64/OVMF_CODE.4m.fd \
  -drive if=pflash,format=raw,file="$SLIRP_NVRAM" \
  -drive file="$SLIRP_DISK",if=virtio,format=qcow2 \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:22222-:22 \
  -device virtio-net-pci,netdev=net0 \
  -display none -daemonize -pidfile /tmp/slirp_qemu.pid
QEMU_SLIRP_PID="$(cat /tmp/slirp_qemu.pid)"

# 2. Start returning libvirt client (offline during later publication)
virt-install \
  --name "$RET_DOM" \
  --memory 2048 --vcpus 2 --cpu host-passthrough --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$RET_NVRAM" \
  --disk path="$RET_DISK",format=qcow2,bus=virtio \
  --import --osinfo archlinux --network network=default,model=virtio \
  --graphics none --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 --noautoconsole

for _ in $(seq 1 40); do
  ssh -i "$SSH_KEY" -p 22222 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 tester@127.0.0.1 true 2>/dev/null && break
  sleep 2
done
for _ in $(seq 1 60); do
  IP_RET="$(virsh domifaddr "$RET_DOM" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
  [[ -n "${IP_RET:-}" ]] && break
  sleep 2
done
for _ in $(seq 1 40); do
  ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "tester@${IP_RET}" true 2>/dev/null && break
  sleep 2
done

# Provision both clients at 0.7.2-1 using packaged trust keyring & personal override
provision_client() {
  local host="$1" port="$2" repo_url="$3"
  scp -i "$SSH_KEY" -P "$port" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$KEYRING" "tester@${host}:/tmp/alonix-trusted.gpg"
  ssh -i "$SSH_KEY" -p "$port" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${host}" "bash -s" <<EOF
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
if ! id alonixadmin >/dev/null 2>&1; then
  sudo useradd -m -G wheel -s /bin/bash alonixadmin
fi
echo 'alonixadmin:AlonixTest!23' | sudo chpasswd
echo '%wheel ALL=(ALL:ALL) ALL' | sudo tee /etc/sudoers.d/10-wheel >/dev/null
sudo chmod 440 /etc/sudoers.d/10-wheel
sudo mkdir -p /home/alonixadmin/.ssh
sudo cp /home/tester/.ssh/authorized_keys /home/alonixadmin/.ssh/authorized_keys
sudo chown -R alonixadmin:alonixadmin /home/alonixadmin/.ssh
sudo chmod 700 /home/alonixadmin/.ssh
sudo chmod 600 /home/alonixadmin/.ssh/authorized_keys
sudo -u alonixadmin HOME=/home/alonixadmin alonix init
sudo -u alonixadmin HOME=/home/alonixadmin alonix set kitty font_size 17
sudo -u alonixadmin HOME=/home/alonixadmin alonix commit -m "personal font_size=17"
EOF
}

provision_client 127.0.0.1 22222 "http://10.0.2.2:18080/stable/current"
provision_client "$IP_RET" 22 "http://192.168.122.1:18080/stable/current"

# Shut down returning client before releasing 0.7.3-1
virsh shutdown "$RET_DOM"
for _ in $(seq 1 30); do
  [[ "$(virsh domstate "$RET_DOM")" == "shut off" ]] && break
  sleep 2
done

echo "=== 3. Build & promote 0.7.5-1, exit build, and RESTART persistent repo server ==="
"${ROOT_DIR}/packages/publish-repo.sh" clean-release candidate 0.7.5 1
"${ROOT_DIR}/packages/publish-repo.sh" promote candidate stable

pkill -f alonix-repo-server.sh || true
sleep 1
"${ROOT_DIR}/packages/alonix-repo-server.sh" >/dev/null 2>&1 &
SRV_PID=$!
trap 'kill $SRV_PID 2>/dev/null || true; cleanup' EXIT
sleep 1

echo "=== 4. Cross-network SLIRP client updates with password-required user & verifies override ==="
ssh -i "$SSH_KEY" -p 22222 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@127.0.0.1" "bash -s" <<'EOF'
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
test "$(pacman -Q alonix-core)" = "alonix-core 0.7.5-1"
grep -q 'font_size 17' ~/.config/kitty/alonix-theme.conf
alonix status | head -n 5
EOF

echo "=== 5. Returning client comes back online and catches up to 0.7.5-1 ==="
virsh start "$RET_DOM"
for _ in $(seq 1 60); do
  IP_RET="$(virsh domifaddr "$RET_DOM" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
  [[ -n "${IP_RET:-}" ]] && break
  sleep 2
done
for _ in $(seq 1 40); do
  ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "alonixadmin@${IP_RET}" true 2>/dev/null && break
  sleep 2
done
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_RET}" "bash -s" <<'EOF'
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
test "$(pacman -Q alonix-core)" = "alonix-core 0.7.5-1"
grep -q 'font_size 17' ~/.config/kitty/alonix-theme.conf
alonix status | head -n 5
EOF

echo "PERSISTENT_CROSS_NETWORK_RELEASE_PASSED"
