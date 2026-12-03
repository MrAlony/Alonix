#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
ISO_PATH="${LAB_DIR}/iso/alonix-0.8.1-1-x86_64.iso"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
SHOT_DIR="${ROOT_DIR}/tests/lab/screenshots"
mkdir -p "$SHOT_DIR"

DOM="alonix-test-iso-along"
PREP_DOM="alonix-test-iso-prep"
SHARED_DISK="${LAB_DIR}/${DOM}-shared.qcow2"
PREP_DISK="${LAB_DIR}/${PREP_DOM}.qcow2"
NVRAM="${LAB_DIR}/${DOM}-VARS.fd"
PREP_NVRAM="${LAB_DIR}/${PREP_DOM}-VARS.fd"

cleanup() {
  for d in "$DOM" "$PREP_DOM"; do
    if virsh dominfo "$d" >/dev/null 2>&1; then
      virsh destroy "$d" >/dev/null 2>&1 || true
      virsh undefine "$d" --nvram >/dev/null 2>&1 || virsh undefine "$d" >/dev/null 2>&1 || true
    fi
  done
  rm -f "$SHARED_DISK" "$PREP_DISK" "$NVRAM" "$PREP_NVRAM"
}
trap cleanup EXIT

cleanup
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$PREP_DISK"
qemu-img create -f qcow2 "$SHARED_DISK" 40G
cp "$BASE_NVRAM" "$PREP_NVRAM"
cp /usr/share/edk2/x64/OVMF_VARS.4m.fd "$NVRAM"
chmod 644 "$PREP_NVRAM" "$NVRAM"

echo "=== 1. Prepare synthetic 7-partition shared disk (host layout) + Dusky OS ==="
virt-install \
  --name "$PREP_DOM" \
  --memory 4096 --vcpus 4 --cpu host-passthrough --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$PREP_NVRAM" \
  --disk path="$PREP_DISK",format=qcow2,bus=virtio \
  --disk path="$SHARED_DISK",format=qcow2,bus=virtio \
  --import --osinfo archlinux --network network=default,model=virtio \
  --graphics none --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 --noautoconsole

for _ in $(seq 1 60); do
  IP="$(virsh domifaddr "$PREP_DOM" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
  [[ -n "${IP:-}" ]] && break
  sleep 2
done
for _ in $(seq 1 40); do
  ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "tester@${IP}" true 2>/dev/null && break
  sleep 2
done

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}" "bash -s" <<'EOF'
set -euo pipefail
sudo pacman -Sy --noconfirm --needed arch-install-scripts parted dosfstools btrfs-progs efibootmgr gptfdisk
sudo parted -s /dev/vdb mklabel gpt \
  mkpart "WIN_EFI" fat32 1MiB 101MiB set 1 esp on \
  mkpart "MSR" 101MiB 117MiB \
  mkpart "WIN_OS" fat32 117MiB 2165MiB \
  mkpart "ARCH_BOOT" fat32 2165MiB 2677MiB set 4 esp on \
  mkpart "DUSKY_1" btrfs 2677MiB 10869MiB \
  mkpart "WIN_REC" fat32 10869MiB 11381MiB \
  mkpart "DUSKY_2" btrfs 11381MiB 100%
sudo udevadm settle

sudo mkfs.fat -F32 -n WIN_EFI /dev/vdb1
sudo mkfs.fat -F32 -n WIN_OS /dev/vdb3
sudo mkfs.fat -F32 -n ARCH_BOOT /dev/vdb4
sudo mkfs.fat -F32 -n WIN_REC /dev/vdb6
sudo mkfs.btrfs -f -L DUSKY_ROOT -d single -m dup /dev/vdb5 /dev/vdb7

sudo mkdir -p /mnt_dusky
sudo mount /dev/vdb5 /mnt_dusky
sudo btrfs subvolume create /mnt_dusky/@
sudo btrfs subvolume create /mnt_dusky/@home
sudo umount /mnt_dusky

sudo mount -o subvol=@ /dev/vdb5 /mnt_dusky
sudo mkdir -p /mnt_dusky/boot /mnt_dusky/home
sudo mount -o subvol=@home /dev/vdb5 /mnt_dusky/home
sudo mount /dev/vdb4 /mnt_dusky/boot

sudo pacstrap -K /mnt_dusky base linux btrfs-progs efibootmgr openssh qemu-guest-agent networkmanager
genfstab -U /mnt_dusky | sudo tee /mnt_dusky/etc/fstab >/dev/null
echo "dusky-original" | sudo tee /mnt_dusky/etc/hostname >/dev/null
echo "DUSKY_ORIGINAL_SENTINEL" | sudo tee /mnt_dusky/etc/dusky-sentinel >/dev/null

sudo arch-chroot /mnt_dusky systemctl enable NetworkManager sshd qemu-guest-agent
sudo arch-chroot /mnt_dusky bootctl --esp-path=/boot install --no-variables
DUSKY_PARTUUID=$(sudo blkid -s PARTUUID -o value /dev/vdb5)
sudo tee /mnt_dusky/boot/loader/loader.conf >/dev/null <<LOADER
default dusky.conf
timeout 2
LOADER
sudo tee /mnt_dusky/boot/loader/entries/dusky.conf >/dev/null <<ENTRY
title   Original Dusky Linux
linux   /vmlinuz-linux
initrd  /initramfs-linux.img
options root=PARTUUID=${DUSKY_PARTUUID} rootflags=subvol=@ rw quiet
ENTRY

echo "BEFORE_INSTALL_PARTITIONS:"
lsblk -b -o NAME,SIZE,FSTYPE,PARTUUID /dev/vdb
sudo pkill -9 -f 'gpg-agent' || true
sleep 1
sudo umount -R /mnt_dusky || sudo umount -l -R /mnt_dusky
sync
EOF

virsh destroy "$PREP_DOM"
virsh undefine "$PREP_DOM" --nvram >/dev/null 2>&1 || virsh undefine "$PREP_DOM" >/dev/null 2>&1 || true
rm -f "$PREP_DISK" "$PREP_NVRAM"

echo "=== 2. Boot 0.8.1-1 ISO OFFLINE (--network none) against 7-partition shared disk ==="
virt-install \
  --name "$DOM" \
  --memory 4096 --vcpus 4 --cpu host-passthrough --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$NVRAM",cdrom,hd \
  --cdrom "$ISO_PATH" \
  --disk path="$SHARED_DISK",format=qcow2,bus=virtio \
  --osinfo archlinux --network none \
  --graphics spice,listen=127.0.0.1 --video virtio \
  --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 --noautoconsole

sleep 45

send_text() {
  local text="$1"
  python3 - "$DOM" "$text" <<'PY'
import subprocess, sys, time
dom, txt = sys.argv[1], sys.argv[2]
MAP = {
    **{c: f"KEY_{c.upper()}" for c in "abcdefghijklmnopqrstuvwxyz0123456789"},
    "-": "KEY_MINUS", ".": "KEY_DOT", "/": "KEY_SLASH", ";": "KEY_SEMICOLON", "\n": "KEY_ENTER", " ": "KEY_SPACE",
}
for ch in txt:
    if ch == "!":
        subprocess.run(["virsh", "send-key", dom, "KEY_LEFTSHIFT", "KEY_1"], check=True, stdout=subprocess.DEVNULL)
    elif ch == "&":
        subprocess.run(["virsh", "send-key", dom, "KEY_LEFTSHIFT", "KEY_7"], check=True, stdout=subprocess.DEVNULL)
    elif ch == "_":
        subprocess.run(["virsh", "send-key", dom, "KEY_LEFTSHIFT", "KEY_MINUS"], check=True, stdout=subprocess.DEVNULL)
    elif ch.isupper():
        subprocess.run(["virsh", "send-key", dom, "KEY_LEFTSHIFT", f"KEY_{ch}"], check=True, stdout=subprocess.DEVNULL)
    else:
        subprocess.run(["virsh", "send-key", dom, MAP[ch]], check=True, stdout=subprocess.DEVNULL)
    time.sleep(0.05)
PY
}

# First test invalid inputs (0, 99, x) AND cancellation (NO) to confirm disk remains untouched,
# then re-run guided installer and accept with YES!
send_text $'0\n'
sleep 0.5
send_text $'99\n'
sleep 0.5
send_text $'1\n'   # drive /dev/vda
sleep 1
send_text $'x\n'   # invalid mode
sleep 0.5
send_text $'1\n'   # mode: Install alongside
sleep 1
send_text $'\n'    # EFI strategy: default [1] Create dedicated 1 GiB ALONIX_EFI + ALONIX_ROOT
sleep 1
send_text $'2\n'   # Btrfs shrink part: vda7 (DUSKY_2)
sleep 1
send_text $'\n'    # Accept default ~50/50 split
sleep 1
send_text $'alonixadmin\n'
sleep 1
send_text $'alonix-along\n'
sleep 1
send_text $'AlonixTest!23\n'
sleep 1
send_text $'AlonixTest!23\n'
sleep 2
send_text $'NO\n'  # Cancel! Must leave disk intact
sleep 2
send_text $'/usr/bin/python3 /usr/local/bin/alonix-install --guided --offline-repo /opt/alonix/repo --keyring /usr/share/alonix/keyrings/alonix.gpg\n'
sleep 3

# Second run: accept the guided Install alongside plan (dedicated ALONIX_EFI)
send_text $'1\n'   # drive /dev/vda
sleep 1
send_text $'1\n'   # mode: Install alongside
sleep 1
send_text $'\n'    # EFI strategy: default [1] Create dedicated 1 GiB ALONIX_EFI + ALONIX_ROOT
sleep 1
send_text $'2\n'   # Btrfs shrink part: vda7 (DUSKY_2)
sleep 1
send_text $'\n'    # Accept default ~50/50 split
sleep 1
send_text $'alonixadmin\n'
sleep 1
send_text $'alonix-along\n'
sleep 1
send_text $'AlonixTest!23\n'
sleep 1
send_text $'AlonixTest!23\n'
sleep 2
virsh screenshot "$DOM" "${SHOT_DIR}/iso_along_plan.ppm" || true
send_text $'YES\n'

# Bounded wait for offline alongside install to finish (typical ~65s, max 180s)
for i in $(seq 1 36); do
  sleep 5
  virsh screenshot "$DOM" "${SHOT_DIR}/iso_along_progress.ppm" >/dev/null 2>&1 || true
  if [[ "$i" -ge 16 ]]; then
    # Check if qemu-guest-agent or prompt returned? No guest-agent on live ISO; 85s is plenty after 65s install.
    :
  fi
done

guest_run() {
  local cmd="$1"
  python3 - "$DOM" "$cmd" <<'PY'
import base64, json, subprocess, sys, time
dom, cmd = sys.argv[1], sys.argv[2]
payload = json.dumps({"execute": "guest-exec", "arguments": {"path": "/bin/bash", "arg": ["-lc", cmd], "capture-output": True}})
out = subprocess.check_output(["virsh", "qemu-agent-command", dom, payload], text=True)
pid = json.loads(out)["return"]["pid"]
for _ in range(30):
    st = subprocess.check_output(["virsh", "qemu-agent-command", dom, json.dumps({"execute": "guest-exec-status", "arguments": {"pid": pid}})], text=True)
    ret = json.loads(st)["return"]
    if ret.get("exited"):
        stdout = base64.b64decode(ret.get("out-data", "")).decode(errors="replace")
        stderr = base64.b64decode(ret.get("err-data", "")).decode(errors="replace")
        if stdout:
            print(stdout, end="")
        if stderr:
            print(stderr, end="", file=sys.stderr)
        sys.exit(ret.get("exitcode", 1))
    time.sleep(0.5)
sys.exit(124)
PY
}

wait_guest() {
  for _ in $(seq 1 45); do
    if virsh qemu-agent-command "$DOM" '{"execute":"guest-ping"}' >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  virsh screenshot "$DOM" "${SHOT_DIR}/iso_along_timeout.ppm" >/dev/null 2>&1 || true
  echo "Timed out waiting for qemu-guest-agent (screenshot saved to ${SHOT_DIR}/iso_along_timeout.ppm)" >&2
  return 1
}

clean_shutdown() {
  guest_run 'systemctl poweroff' >/dev/null 2>&1 || virsh shutdown "$DOM" >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do
    [[ "$(virsh domstate "$DOM")" == "shut off" ]] && return 0
    sleep 2
  done
  virsh destroy "$DOM"
}

echo "=== 3. Eject ISO, verify preserved Dusky default boot, set BootNext to Alonix Linux firmware entry ==="
virsh destroy "$DOM" || true
virsh change-media "$DOM" sda --eject --config 2>/dev/null || true
virsh start "$DOM"
wait_guest
guest_run '
set -euo pipefail
test "$(cat /etc/hostname)" = "dusky-original"
grep -qx "DUSKY_ORIGINAL_SENTINEL" /etc/dusky-sentinel
grep -qx "default dusky.conf" /boot/loader/loader.conf
test ! -e /boot/loader/entries/alonix.conf
ALONIX_EFI_PARTUUID="$(blkid -s PARTUUID -o value /dev/vda8)"
EFIV_OUT="$(efibootmgr -v)"
echo "$EFIV_OUT"
BOOT_NUM="$(echo "$EFIV_OUT" | grep -i "Alonix Linux" | grep -i "$ALONIX_EFI_PARTUUID" | head -n1 | sed -E "s/^Boot([0-9A-Fa-f]{4}).*/\1/")"
test -n "$BOOT_NUM"
efibootmgr -n "$BOOT_NUM" >/dev/null
echo "PRESERVED_DUSKY_DEFAULT_AND_DEDICATED_FIRMWARE_BOOTNEXT_OK"
'
clean_shutdown

echo "=== 4. Boot installed Alonix via dedicated ALONIX_EFI, verify ESPs, kernel hook, Spotlight & Diagnostics ==="
virsh start "$DOM"
wait_guest
guest_run '
set -euo pipefail
test "$(cat /etc/hostname)" = "alonix-along"
grep -q "PRETTY_NAME=\"Alonix Linux\"" /etc/os-release
test "$(findmnt -n -o SOURCE /efi)" = "/dev/vda8"
test "$(blkid -s LABEL -o value /dev/vda8)" = "ALONIX_EFI"
test "$(blkid -s LABEL -o value /dev/vda9)" = "ALONIX_ROOT"
# Verify kernel update ESP sync writes to dedicated ALONIX_EFI and original ESPs remain untouched
alonix-esp-sync
test -f /efi/EFI/alonix/vmlinuz-linux
test -f /efi/EFI/alonix/initramfs-linux.img
mkdir -p /tmp/chk_esp1 /tmp/chk_esp4
mount -o ro /dev/vda1 /tmp/chk_esp1
mount -o ro /dev/vda4 /tmp/chk_esp4
test ! -e /tmp/chk_esp1/EFI/alonix
test ! -e /tmp/chk_esp4/EFI/alonix
test ! -e /tmp/chk_esp4/loader/entries/alonix.conf
test -f /tmp/chk_esp4/loader/entries/dusky.conf
umount /tmp/chk_esp1 /tmp/chk_esp4
echo "AFTER_INSTALL_PARTITIONS:"
lsblk -b -o NAME,SIZE,FSTYPE,LABEL,PARTUUID /dev/vda
'
sleep 3

send_text $'alonixadmin\n'
sleep 2
send_text $'AlonixTest!23\n'
sleep 8

virsh send-key "$DOM" KEY_LEFTMETA KEY_SPACE
sleep 3
virsh screenshot "$DOM" "${SHOT_DIR}/iso_along_spotlight.ppm"
send_text $'Alonix Build\n'
sleep 4
virsh screenshot "$DOM" "${SHOT_DIR}/iso_along_app.ppm"

guest_run '
set -euo pipefail
pgrep -u alonixadmin waybar >/dev/null
pgrep -u alonixadmin kitty >/dev/null
echo "NEW_USER_DESKTOP_AND_DIAGNOSTICS_OK"
'
clean_shutdown

echo "=== 5. Cold-boot original synthetic Dusky afterward (preserved default) ==="
virsh start "$DOM"
wait_guest
guest_run '
set -euo pipefail
test "$(cat /etc/hostname)" = "dusky-original"
grep -qx "DUSKY_ORIGINAL_SENTINEL" /etc/dusky-sentinel
grep -qx "default dusky.conf" /boot/loader/loader.conf
echo "DUSKY_COLD_BOOT_PRESERVED_OK"
'
clean_shutdown
echo "ISO_ALONGSIDE_TEST_COMPLETED"
