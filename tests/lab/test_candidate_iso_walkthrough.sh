#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
KEYRING="${ROOT_DIR}/packages/alonix-core/alonix-trusted.gpg"
ISO_PATH="${LAB_DIR}/iso/alonix-0.9.1-1-x86_64.iso"
PKG_081_URL="https://mralony.github.io/Alonix/repo/stable/current/0d3f70ef9ad0-alonix-core-0.8.1-1-x86_64.pkg.tar.zst"
SHOT_DIR="${ROOT_DIR}/tests/lab/screenshots"

DOM_PREP="alonix-iso-walk-prep"
DOM_LIVE="alonix-iso-walk-live"
PREP_DISK="${LAB_DIR}/${DOM_PREP}.qcow2"
PREP_NVRAM="${LAB_DIR}/${DOM_PREP}-VARS.fd"
TARGET_DISK="${LAB_DIR}/${DOM_LIVE}-disk.qcow2"
LIVE_NVRAM="${LAB_DIR}/${DOM_LIVE}-VARS.fd"

mkdir -p "$SHOT_DIR"

cleanup() {
  for d in "$DOM_PREP" "$DOM_LIVE"; do
    if virsh dominfo "$d" >/dev/null 2>&1; then
      virsh destroy "$d" >/dev/null 2>&1 || true
      virsh undefine "$d" --nvram >/dev/null 2>&1 || virsh undefine "$d" >/dev/null 2>&1 || true
    fi
  done
  rm -f "$PREP_DISK" "$PREP_NVRAM" "$TARGET_DISK" "$LIVE_NVRAM"
}
trap cleanup EXIT

wait_ip() {
  local dom="$1"
  for _ in $(seq 1 60); do
    ip="$(virsh domifaddr "$dom" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
    if [[ -n "$ip" ]]; then echo "$ip"; return 0; fi
    sleep 2
  done
  return 1
}

wait_agent() {
  local dom="$1"
  for _ in $(seq 1 90); do
    if virsh qemu-agent-command "$dom" '{"execute":"guest-ping"}' >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

agent_exec() {
  local dom="$1"
  local script="$2"
  local b64 pid_json pid st exited
  b64="$(printf '%s' "$script" | base64 -w0)"
  pid_json="$(virsh qemu-agent-command "$dom" "{\"execute\":\"guest-exec\",\"arguments\":{\"path\":\"/bin/bash\",\"arg\":[\"-c\",\"echo ${b64} | base64 -d | bash\"],\"capture-output\":true}}")"
  pid="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["return"]["pid"])' "$pid_json")"
  while true; do
    st="$(virsh qemu-agent-command "$dom" "{\"execute\":\"guest-exec-status\",\"arguments\":{\"pid\":${pid}}}")"
    exited="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["return"]["exited"])' "$st")"
    if [[ "$exited" == "True" ]]; then
      python3 -c '
import base64, json, sys
r = json.loads(sys.argv[1])["return"]
out = base64.b64decode(r.get("out-data", "")).decode(errors="replace")
err = base64.b64decode(r.get("err-data", "")).decode(errors="replace")
if out: sys.stdout.write(out)
if err: sys.stderr.write(err)
sys.exit(r.get("exitcode", 1))
' "$st"
      return $?
    fi
    sleep 1
  done
}

wait_ssh() {
  local user="$1" ip="$2"
  for _ in $(seq 1 45); do
    ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "${user}@${ip}" true 2>/dev/null && return 0
    sleep 2
  done
  return 1
}

snap() {
  local dom="$1" name="$2"
  virsh screenshot "$dom" "${SHOT_DIR}/${name}.ppm"
  python3 -c "from PIL import Image; Image.open('${SHOT_DIR}/${name}.ppm').save('${SHOT_DIR}/${name}.png')"
  rm -f "${SHOT_DIR}/${name}.ppm"
}

type_text() {
  local dom="$1" text="$2"
  python3 - "$dom" "$text" <<'PY'
import subprocess, sys, time
dom, text = sys.argv[1], sys.argv[2]
keys = {
    'A': ['KEY_LEFTSHIFT', 'KEY_A'], 'l': ['KEY_L'], 'o': ['KEY_O'], 'n': ['KEY_N'],
    'i': ['KEY_I'], 'x': ['KEY_X'], 'T': ['KEY_LEFTSHIFT', 'KEY_T'], 'e': ['KEY_E'],
    's': ['KEY_S'], 't': ['KEY_T'], '!': ['KEY_LEFTSHIFT', 'KEY_1'], '2': ['KEY_2'], '3': ['KEY_3'],
}
for ch in text:
    subprocess.run(["virsh", "send-key", dom, *keys[ch]], check=True, stdout=subprocess.DEVNULL)
    time.sleep(0.08)
PY
}

test -f "$ISO_PATH"
cleanup
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$PREP_DISK"
qemu-img create -f qcow2 "$TARGET_DISK" 28G
cp "$BASE_NVRAM" "$PREP_NVRAM"
cp /usr/share/edk2/x64/OVMF_VARS.4m.fd "$LIVE_NVRAM"
chmod 644 "$PREP_NVRAM" "$LIVE_NVRAM"

echo "=== 1. Provision synthetic multi-OS disk (Windows + Dusky + older 0.8.1-1 Alonix) ==="
virt-install \
  --name "$DOM_PREP" \
  --memory 2048 --vcpus 2 --cpu host-passthrough --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$PREP_NVRAM" \
  --disk path="$PREP_DISK",format=qcow2,bus=virtio \
  --disk path="$TARGET_DISK",format=qcow2,bus=virtio \
  --import --osinfo archlinux --network network=default,model=virtio \
  --graphics none --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 --noautoconsole

IP_PREP="$(wait_ip "$DOM_PREP")"
wait_ssh tester "$IP_PREP"

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP_PREP}" "bash -s" <<'EOF'
set -euo pipefail
sudo pacman -Sy --noconfirm --needed parted dosfstools btrfs-progs
sudo parted -s /dev/vdb mklabel gpt \
  mkpart "WIN_EFI" fat32 1MiB 101MiB set 1 esp on \
  mkpart "WIN_OS" fat32 101MiB 1125MiB \
  mkpart "ARCH_BOOT" fat32 1125MiB 1325MiB set 3 esp on \
  mkpart "DUSKY_ROOT" btrfs 1325MiB 4325MiB \
  mkpart "ALONIX_EFI" fat32 4325MiB 5349MiB set 5 esp on \
  mkpart "ALONIX_ROOT" btrfs 5349MiB 100%
sudo udevadm settle

sudo mkfs.fat -F32 -n WIN_EFI /dev/vdb1
sudo mkfs.fat -F32 -n WIN_OS /dev/vdb2
sudo mkfs.fat -F32 -n ARCH_BOOT /dev/vdb3
sudo mkfs.btrfs -f -L DUSKY_ROOT /dev/vdb4
sudo mkfs.fat -F32 -n ALONIX_EFI /dev/vdb5
sudo mkfs.btrfs -f -L ALONIX_ROOT /dev/vdb6

sudo mkdir -p /mnt_w
sudo mount /dev/vdb1 /mnt_w && sudo mkdir -p /mnt_w/EFI/Microsoft/Boot && echo "WIN_EFI_OK" | sudo tee /mnt_w/EFI/Microsoft/Boot/bootmgfw.efi >/dev/null && sudo umount /mnt_w
sudo mount /dev/vdb2 /mnt_w && sudo mkdir -p /mnt_w/AlonixCutover/backup && echo "KEEP_BACKUP_DATA" | sudo tee /mnt_w/AlonixCutover/backup/keep.txt >/dev/null && sudo umount /mnt_w
sudo mount /dev/vdb3 /mnt_w && sudo mkdir -p /mnt_w/loader/entries && echo "DUSKY_LOADER" | sudo tee /mnt_w/loader/entries/dusky.conf >/dev/null && sudo umount /mnt_w
sudo mount /dev/vdb4 /mnt_w && echo "DUSKY_SENTINEL" | sudo tee /mnt_w/dusky-sentinel >/dev/null && sudo umount /mnt_w

# Create older 0.8.1-1 Alonix root (@ and @home) + correlated /etc/fstab /efi UUID
sudo mount /dev/vdb6 /mnt_w
sudo btrfs subvolume create /mnt_w/@
sudo btrfs subvolume create /mnt_w/@home
sudo umount /mnt_w

ALONIX_EFI_UUID="$(sudo blkid -s UUID -o value /dev/vdb5)"
sudo mount -o subvol=@ /dev/vdb6 /mnt_w
sudo mkdir -p /mnt_w/etc /mnt_w/usr/share/alonix /mnt_w/home
echo "ID=alonix" | sudo tee /mnt_w/etc/os-release >/dev/null
echo "ALONIX_VERSION=0.8.1-1" | sudo tee /mnt_w/usr/share/alonix/build-info >/dev/null
printf 'UUID=%s /efi vfat rw 0 2\n' "$ALONIX_EFI_UUID" | sudo tee /mnt_w/etc/fstab >/dev/null
echo "$ALONIX_EFI_UUID" | sudo tee /mnt_w/etc/alonix-esp-uuid >/dev/null
sudo umount /mnt_w

sudo mount -o subvol=@home /dev/vdb6 /mnt_w
sudo mkdir -p /mnt_w/olduser
echo "OLD_ALONIX_HOME" | sudo tee /mnt_w/olduser/old_alonix.txt >/dev/null
sudo umount /mnt_w
EOF

virsh destroy "$DOM_PREP" >/dev/null 2>&1 || true
virsh undefine "$DOM_PREP" --nvram >/dev/null 2>&1 || true

echo "=== 2. Boot candidate ISO in UEFI VM with multi-OS disk attached ==="
virt-install \
  --name "$DOM_LIVE" \
  --memory 4096 --vcpus 4 --cpu host-passthrough --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$LIVE_NVRAM" \
  --disk path="$TARGET_DISK",format=qcow2,bus=virtio \
  --disk path="$ISO_PATH",device=cdrom,bus=sata \
  --import --osinfo archlinux --network network=default,model=virtio \
  --graphics spice,listen=127.0.0.1 --video virtio \
  --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 --noautoconsole

wait_agent "$DOM_LIVE"
UI_UP=0
for _ in $(seq 1 40); do
  if agent_exec "$DOM_LIVE" 'pgrep -f alonix-installer-ui >/dev/null'; then
    UI_UP=1
    break
  fi
  sleep 2
done
if [[ "$UI_UP" -ne 1 ]]; then
  snap "$DOM_LIVE" "iso_boot_fail"
  echo "FAIL: alonix-installer-ui did not start in live ISO!" >&2
  exit 1
fi
sleep 4

echo "=== 3. Drive graphical installer: Welcome -> Mode -> Plan -> Cancel test -> Install -> Reboot ==="
snap "$DOM_LIVE" "iso_1_welcome"

# Welcome -> Mode & Drive
virsh send-key "$DOM_LIVE" KEY_ENTER
sleep 2
snap "$DOM_LIVE" "iso_2_mode_drive"

# Mode & Drive -> Review Storage Plan
virsh send-key "$DOM_LIVE" KEY_ENTER
sleep 3
snap "$DOM_LIVE" "iso_3_storage_plan"

# Cancellation test before erasure: Shift+Tab to Cancel -> Enter
virsh send-key "$DOM_LIVE" KEY_LEFTSHIFT KEY_TAB
sleep 0.5
virsh send-key "$DOM_LIVE" KEY_ENTER
sleep 2

# Verify old_alonix.txt is untouched after cancellation AND test pre-write safety stops
agent_exec "$DOM_LIVE" '
set -euo pipefail
export HOME=/root
mkdir -p /tmp/chk_cancel
mount -o ro,subvol=@home /dev/vda6 /tmp/chk_cancel
test "$(cat /tmp/chk_cancel/olduser/old_alonix.txt)" = "OLD_ALONIX_HOME"
umount /tmp/chk_cancel
echo "CANCEL_BEFORE_ERASURE_PRESERVED_OK"

# Negative test 1: changed target_partuuid MUST abort before formatting
python3 - <<PY
import json
p = json.load(open("/tmp/alonix-install-plan.json"))
p["target_partuuid"] = "00000000-0000-0000-0000-000000000000"
json.dump(p, open("/tmp/bad-partuuid-plan.json", "w"))
PY
if printf "AlonixTest!23\n" | /usr/bin/alonix install-backend execute --plan /tmp/bad-partuuid-plan.json --username alonix --hostname alonix-pc --password-stdin --offline-repo /opt/alonix/repo --keyring /usr/share/alonix/keyrings/alonix.gpg >/tmp/neg_uuid.log 2>&1; then
  echo "FAIL: accepted changed target_partuuid!" >&2; exit 1
fi
grep -q "PARTUUID changed" /tmp/neg_uuid.log || { echo "NEG_UUID_LOG:" >&2; cat /tmp/neg_uuid.log >&2; exit 1; }
echo "PREWRITE_PARTUUID_MISMATCH_STOPPED_OK"

# Negative test 2: missing/damaged offline signature or package MUST abort before formatting
mkdir -p /tmp/bad_repo
cp -a /opt/alonix/repo/SHA256SUMS /tmp/bad_repo/
if printf "AlonixTest!23\n" | /usr/bin/alonix install-backend execute --plan /tmp/alonix-install-plan.json --username alonix --hostname alonix-pc --password-stdin --offline-repo /tmp/bad_repo --keyring /usr/share/alonix/keyrings/alonix.gpg >/tmp/neg_repo.log 2>&1; then
  echo "FAIL: accepted missing SHA256SUMS.sig!" >&2; exit 1
fi
grep -q "missing SHA256SUMS or SHA256SUMS.sig" /tmp/neg_repo.log || { echo "NEG_REPO_LOG:" >&2; cat /tmp/neg_repo.log >&2; exit 1; }
rm -rf /tmp/bad_repo /tmp/bad-partuuid-plan.json

# Confirm old_alonix.txt is still untouched
mount -o ro,subvol=@home /dev/vda6 /tmp/chk_cancel
test "$(cat /tmp/chk_cancel/olduser/old_alonix.txt)" = "OLD_ALONIX_HOME"
umount /tmp/chk_cancel
echo "PREWRITE_OFFLINE_VERIFY_STOPPED_OK"
'

# Re-enter Welcome -> Mode -> Plan -> Account
virsh send-key "$DOM_LIVE" KEY_ENTER
sleep 2
virsh send-key "$DOM_LIVE" KEY_ENTER
sleep 2
virsh send-key "$DOM_LIVE" KEY_ENTER
sleep 2
snap "$DOM_LIVE" "iso_4_account"

# Account screen: user=alonix, host=alonix-pc -> Tab to pw1 -> type pw -> Tab to pw2 -> type pw -> Tab, Tab -> Install
virsh send-key "$DOM_LIVE" KEY_TAB
sleep 0.2
virsh send-key "$DOM_LIVE" KEY_TAB
sleep 0.2
type_text "$DOM_LIVE" "AlonixTest!23"
virsh send-key "$DOM_LIVE" KEY_TAB
sleep 0.2
type_text "$DOM_LIVE" "AlonixTest!23"
virsh send-key "$DOM_LIVE" KEY_TAB
sleep 0.2
virsh send-key "$DOM_LIVE" KEY_TAB
sleep 0.2
virsh send-key "$DOM_LIVE" KEY_ENTER
sleep 5
snap "$DOM_LIVE" "iso_5_progress"

# Wait for installation backend to finish
for _ in $(seq 1 90); do
  if ! agent_exec "$DOM_LIVE" 'pgrep -f "install-backend execute" >/dev/null'; then
    sleep 3
    break
  fi
  sleep 2
done
snap "$DOM_LIVE" "iso_6_complete"

# Inject SSH key into newly installed root for post-reboot assertions without changing user experience
agent_exec "$DOM_LIVE" "
set -euo pipefail
mkdir -p /tmp/post_mnt
mount -o subvol=@home /dev/vda6 /tmp/post_mnt
mkdir -p /tmp/post_mnt/alonix/.ssh
cat <<'KEY' > /tmp/post_mnt/alonix/.ssh/authorized_keys
$(cat "${SSH_KEY}.pub")
KEY
chown -R 1000:1000 /tmp/post_mnt/alonix/.ssh
chmod 700 /tmp/post_mnt/alonix/.ssh
chmod 600 /tmp/post_mnt/alonix/.ssh/authorized_keys
umount /tmp/post_mnt
"

echo "=== 4. Click Restart into Alonix with ISO still attached & verify new root ==="
virsh send-key "$DOM_LIVE" KEY_ENTER
sleep 10

IP_NEW="$(wait_ip "$DOM_LIVE")"
wait_ssh alonix "$IP_NEW"
sleep 6

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonix@${IP_NEW}" "bash -s" <<'EOF'
set -euo pipefail
# Verify we booted from the newly installed root (not the live ISO!)
test "$(findmnt -n -o SOURCE /)" = "/dev/vda6[/@]"
test "$(pacman -Q alonix-core)" = "alonix-core 0.9.1-1"
test ! -e /home/olduser/old_alonix.txt
test -x /usr/bin/alonix-wifi
nmcli general status >/dev/null

# Verify preserved Windows & Dusky partitions
echo 'AlonixTest!23' | sudo -S mkdir -p /tmp/verify_p
sudo mount -o ro /dev/vda1 /tmp/verify_p && test "$(cat /tmp/verify_p/EFI/Microsoft/Boot/bootmgfw.efi)" = "WIN_EFI_OK" && sudo umount /tmp/verify_p
sudo mount -o ro /dev/vda2 /tmp/verify_p && test "$(cat /tmp/verify_p/AlonixCutover/backup/keep.txt)" = "KEEP_BACKUP_DATA" && sudo umount /tmp/verify_p
sudo mount -o ro /dev/vda3 /tmp/verify_p && test "$(cat /tmp/verify_p/loader/entries/dusky.conf)" = "DUSKY_LOADER" && sudo umount /tmp/verify_p
sudo mount -o ro /dev/vda4 /tmp/verify_p && test "$(cat /tmp/verify_p/dusky-sentinel)" = "DUSKY_SENTINEL" && sudo umount /tmp/verify_p

# Verify first-hour desktop, packaged Windows VM units, polkit policy, and Rust updater backend
pgrep -x Hyprland >/dev/null
pgrep -af alonix-welcome >/dev/null
test -f /usr/share/polkit-1/actions/org.alonix.update.policy
test -f /usr/share/alonix/gpu-vm/50_win.py
test -f /usr/lib/systemd/user/windows-in-dusky-operation@.service
test -f /usr/lib/systemd/user/windows-in-dusky-viewer@.service
alonix update --json | grep -q '"sources"'
echo "NEW_ROOT_AND_FIRST_HOUR_VERIFIED_OK"
EOF

snap "$DOM_LIVE" "iso_7_first_login"
virsh send-key "$DOM_LIVE" KEY_LEFTMETA KEY_SPACE
sleep 3
snap "$DOM_LIVE" "iso_8_spotlight"
echo "CANDIDATE_ISO_WALKTHROUGH_PASSED"
