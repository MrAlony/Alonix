#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
ISO_PATH="${LAB_DIR}/iso/alonix-0.8.0-1-x86_64.iso"
SHOT_DIR="${ROOT_DIR}/tests/lab/screenshots"
mkdir -p "$SHOT_DIR"

DOM="alonix-test-iso"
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
qemu-img create -f qcow2 "$DISK" 20G
cp /usr/share/edk2/x64/OVMF_VARS.4m.fd "$NVRAM"
chmod 644 "$NVRAM"

echo "=== 1. Boot Alonix ISO in UEFI VM with NETWORKING DISABLED (--network none) ==="
virt-install \
  --name "$DOM" \
  --memory 4096 --vcpus 4 --cpu host-passthrough --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$NVRAM",cdrom,hd \
  --cdrom "$ISO_PATH" \
  --disk path="$DISK",format=qcow2,bus=virtio \
  --osinfo archlinux \
  --network none \
  --graphics spice,listen=127.0.0.1 \
  --video virtio \
  --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 \
  --noautoconsole

# Wait for ISO boot to reach TTY1 guided installer
sleep 45
virsh screenshot "$DOM" "${SHOT_DIR}/iso_guided_boot.ppm" || true

# Drive the visible TTY1 guided installer via virsh send-key?
# Even more reliable: wait for TTY1 guided prompt, send keystrokes for:
#   1 (drive /dev/vda) -> Enter
#   2 (whole-disk-erase) -> Enter
#   alonixuser -> Enter
#   alonix-iso -> Enter
#   AlonixIso!23 -> Enter -> AlonixIso!23 -> Enter
#   YES -> Enter
send_text() {
  local text="$1"
  python3 - "$DOM" "$text" <<'PY'
import subprocess, sys, time
dom, txt = sys.argv[1], sys.argv[2]
MAP = {
    **{c: f"KEY_{c.upper()}" for c in "abcdefghijklmnopqrstuvwxyz0123456789"},
    "-": "KEY_MINUS", ".": "KEY_DOT", "/": "KEY_SLASH", "\n": "KEY_ENTER", " ": "KEY_SPACE",
}
for ch in txt:
    if ch == "!":
        subprocess.run(["virsh", "send-key", dom, "KEY_LEFTSHIFT", "KEY_1"], check=True, stdout=subprocess.DEVNULL)
    elif ch.isupper():
        subprocess.run(["virsh", "send-key", dom, "KEY_LEFTSHIFT", f"KEY_{ch}"], check=True, stdout=subprocess.DEVNULL)
    else:
        subprocess.run(["virsh", "send-key", dom, MAP[ch]], check=True, stdout=subprocess.DEVNULL)
    time.sleep(0.05)
PY
}

echo "=== 2. Drive guided installer on TTY1 offline ==="
send_text $'1\n'
sleep 1
send_text $'2\n'
sleep 1
send_text $'alonixuser\n'
sleep 1
send_text $'alonix-iso\n'
sleep 1
send_text $'AlonixIso!23\n'
sleep 1
send_text $'AlonixIso!23\n'
sleep 2
send_text $'YES\n'

# Wait for offline install to finish (pacman + pacstrap + boot + first_login)
for _ in $(seq 1 60); do
  sleep 5
  virsh screenshot "$DOM" "${SHOT_DIR}/iso_install_progress.ppm" >/dev/null 2>&1 || true
done

echo "=== 3. Eject ISO, boot installed disk offline, open Spotlight ==="
virsh destroy "$DOM" || true
# Eject CDROM media and boot from HD
virsh change-media "$DOM" sda --eject --config 2>/dev/null || true
virsh start "$DOM"
sleep 18

# Log in on TTY1 as alonixuser -> launches Hyprland automatically
send_text $'alonixuser\n'
sleep 2
send_text $'AlonixIso!23\n'
sleep 8

# Open Spotlight with Super+Space and capture screenshot
virsh send-key "$DOM" KEY_LEFTMETA KEY_SPACE
sleep 3
virsh screenshot "$DOM" "${SHOT_DIR}/iso_installed_desktop_spotlight.ppm"
# Verify disk actually has installed OS (> 500 MiB allocated on qcow2)
ALLOC_BYTES="$(qemu-img info -U --output=json "$DISK" | python3 -c "import json,sys; print(json.load(sys.stdin)['actual-size'])")"
echo "Installed qcow2 actual-size=${ALLOC_BYTES} bytes"
test "$ALLOC_BYTES" -gt 500000000
echo "ISO_OFFLINE_INSTALL_TEST_COMPLETED"
