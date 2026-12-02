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

C1="alonix-test-c1"
C2="alonix-test-c2"

cleanup() {
  kill "${REPO_SRV_PID:-}" >/dev/null 2>&1 || true
  for d in "$C1" "$C2"; do
    if virsh dominfo "$d" >/dev/null 2>&1; then
      virsh destroy "$d" >/dev/null 2>&1 || true
      virsh undefine "$d" --nvram >/dev/null 2>&1 || virsh undefine "$d" >/dev/null 2>&1 || true
    fi
    rm -f "${LAB_DIR}/${d}.qcow2" "${LAB_DIR}/${d}-VARS.fd"
  done
}
trap cleanup EXIT

cleanup

# Persistent configurable repository endpoint serving all channels + pool/
python3 -m http.server 18095 --bind 192.168.122.1 --directory "$CHANNELS_ROOT" >/dev/null 2>&1 &
REPO_SRV_PID=$!

boot_client() {
  local dom="$1"
  local disk="${LAB_DIR}/${dom}.qcow2"
  local nvram="${LAB_DIR}/${dom}-VARS.fd"
  qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$disk"
  cp "$BASE_NVRAM" "$nvram"
  chmod 644 "$nvram"
  virt-install \
    --name "$dom" \
    --memory 2048 \
    --vcpus 2 \
    --cpu host-passthrough \
    --machine q35 \
    --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$nvram" \
    --disk path="$disk",format=qcow2,bus=virtio \
    --import \
    --osinfo archlinux \
    --network network=default,model=virtio \
    --graphics none \
    --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 \
    --noautoconsole
}

wait_ip() {
  local dom="$1"
  for _ in $(seq 1 60); do
    ip="$(virsh domifaddr "$dom" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
    if [[ -n "$ip" ]]; then echo "$ip"; return 0; fi
    sleep 2
  done
  return 1
}

wait_ssh() {
  local user="$1" ip="$2"
  for _ in $(seq 1 40); do
    ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "${user}@${ip}" true 2>/dev/null && return 0
    sleep 2
  done
  return 1
}

setup_client() {
  local ip="$1" user="$2"
  scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$KEYRING" "tester@${ip}:/tmp/alonix-trusted.gpg"
  ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${ip}" "bash -s" <<EOF
set -euo pipefail
sudo pacman-key --add /tmp/alonix-trusted.gpg
FPR=\$(gpg --show-keys --with-colons /tmp/alonix-trusted.gpg | awk -F: '/^fpr:/{print \$10; exit}')
sudo pacman-key --lsign-key "\$FPR"
if ! grep -q '^\[alonix-lab\]' /etc/pacman.conf; then
  printf '\n[alonix-lab]\nSigLevel = Required DatabaseRequired\nServer = http://192.168.122.1:18095/stable/current\n' | sudo tee -a /etc/pacman.conf >/dev/null
else
  sudo sed -i 's|SigLevel = .*|SigLevel = Required DatabaseRequired|' /etc/pacman.conf
  sudo sed -i 's|Server = http://192.168.122.1:[0-9]*.*|Server = http://192.168.122.1:18095/stable/current|' /etc/pacman.conf
fi
sudo pacman -Syyu --noconfirm alonix-core
if ! id "$user" >/dev/null 2>&1; then
  sudo useradd -m -G wheel -s /bin/bash "$user"
fi
echo "${user} ALL=(ALL) NOPASSWD: ALL" | sudo tee "/etc/sudoers.d/${user}" >/dev/null
sudo chmod 440 "/etc/sudoers.d/${user}"
sudo -u "$user" HOME="/home/${user}" alonix init
EOF
}

boot_client "$C1"
boot_client "$C2"
IP1="$(wait_ip "$C1")"
IP2="$(wait_ip "$C2")"
wait_ssh tester "$IP1"
wait_ssh tester "$IP2"

setup_client "$IP1" "client1"
setup_client "$IP2" "client2"

echo "=== Take C2 offline during publication ==="
virsh shutdown "$C2"
for _ in $(seq 1 30); do
  [[ "$(virsh domstate "$C2")" == "shut off" ]] && break
  sleep 2
done

echo "=== 1. Concurrent publication test ==="
"${ROOT_DIR}/packages/publish-repo.sh" publish dev 0.6.0 1 &
PID_A=$!
"${ROOT_DIR}/packages/publish-repo.sh" publish dev 0.6.0 2 &
PID_B=$!
wait "$PID_A" "$PID_B"

echo "=== 2. Clean build from committed source -> candidate -> promote stable ==="
"${ROOT_DIR}/packages/publish-repo.sh" clean-release candidate 0.7.0 1
CAND_SHA="$(python3 -c "import json; print(json.load(open('${CHANNELS_ROOT}/candidate/current/manifest.json'))['sha256'])")"
OLD_STABLE_GEN="$(readlink "${CHANNELS_ROOT}/stable/current")"
OLD_PKG="$(python3 -c "import json; print(json.load(open('${CHANNELS_ROOT}/stable/${OLD_STABLE_GEN}/manifest.json'))['package'])")"

# Simulate in-flight client caching old DB from its UNCHANGED configured URL before promotion
curl -fsSL "http://192.168.122.1:18095/stable/current/alonix-lab.db" -o /tmp/old-alonix-lab.db
"${ROOT_DIR}/packages/publish-repo.sh" promote candidate stable

# Now fetch old package + .sig through the client's UNCHANGED configured stable/current URL!
curl -fsSI "http://192.168.122.1:18095/stable/current/${OLD_PKG}" | grep -q '200 OK'
curl -fsSI "http://192.168.122.1:18095/stable/current/${OLD_PKG}.sig" | grep -q '200 OK'
rm -f /tmp/old-alonix-lab.db

echo "=== 3. Update online client C1 (ordinary pacman -Syu) & assert exact version ==="
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP1}" "bash -s" <<'EOF'
set -euo pipefail
sudo pacman -Syu --noconfirm
sudo -u client1 HOME=/home/client1 alonix sync-system
sudo -u client1 HOME=/home/client1 alonix status
test "$(pacman -Q alonix-core)" = "alonix-core 0.7.0-1"
EOF

echo "=== 4. Bring offline client C2 back online, catch up via alonix update --apply & assert exact version ==="
virsh start "$C2"
IP2="$(wait_ip "$C2")"
wait_ssh tester "$IP2"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP2}" "bash -s" <<'EOF'
set -euo pipefail
sudo -u client2 HOME=/home/client2 alonix update --apply
sudo -u client2 HOME=/home/client2 alonix status
test "$(pacman -Q alonix-core)" = "alonix-core 0.7.0-1"
EOF
STABLE_SHA="$(python3 -c "import json; print(json.load(open('${CHANNELS_ROOT}/stable/current/manifest.json'))['sha256'])")"
test "$CAND_SHA" = "$STABLE_SHA"

echo "TWO_CLIENT_DELIVERY_PASSED"
