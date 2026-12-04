#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
KEYRING="${ROOT_DIR}/packages/alonix-core/alonix-trusted.gpg"
REPAIR_BUNDLE="${LAB_DIR}/repair-0.8.4-1"
PKG_081_URL="https://mralony.github.io/Alonix/repo/stable/current/0d3f70ef9ad0-alonix-core-0.8.1-1-x86_64.pkg.tar.zst"
PKG_082_PATH="${LAB_DIR}/repair-0.8.2-1/7be06a743400-alonix-core-0.8.2-1-x86_64.pkg.tar.zst"
SHOT_DIR="${ROOT_DIR}/tests/lab/screenshots"

DOM_REC="alonix-test-repair-rec"
DOM_BOOT="alonix-test-repair-boot"
REC_DISK="${LAB_DIR}/${DOM_REC}.qcow2"
REC_NVRAM="${LAB_DIR}/${DOM_REC}-VARS.fd"
TARGET_DISK="${LAB_DIR}/${DOM_BOOT}.qcow2"
WRONG_DISK="${LAB_DIR}/${DOM_REC}-wrong.qcow2"
BOOT_NVRAM="${LAB_DIR}/${DOM_BOOT}-VARS.fd"

mkdir -p "$SHOT_DIR"

cleanup() {
  for d in "$DOM_REC" "$DOM_BOOT"; do
    if virsh dominfo "$d" >/dev/null 2>&1; then
      virsh destroy "$d" >/dev/null 2>&1 || true
      virsh undefine "$d" --nvram >/dev/null 2>&1 || virsh undefine "$d" >/dev/null 2>&1 || true
    fi
  done
  rm -f "$REC_DISK" "$REC_NVRAM" "$TARGET_DISK" "$WRONG_DISK" "$BOOT_NVRAM"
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
  for _ in $(seq 1 60); do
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
  local b64
  b64="$(printf '%s' "$script" | base64 -w0)"
  local pid_json pid
  pid_json="$(virsh qemu-agent-command "$dom" "{\"execute\":\"guest-exec\",\"arguments\":{\"path\":\"/bin/bash\",\"arg\":[\"-c\",\"echo ${b64} | base64 -d | bash\"],\"capture-output\":true}}")"
  pid="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["return"]["pid"])' "$pid_json")"
  while true; do
    local st
    st="$(virsh qemu-agent-command "$dom" "{\"execute\":\"guest-exec-status\",\"arguments\":{\"pid\":${pid}}}")"
    local exited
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

shutdown_vm() {
  local dom="$1"
  virsh shutdown "$dom" >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do
    [[ "$(virsh domstate "$dom" 2>/dev/null || true)" == "shut off" ]] && return 0
    sleep 2
  done
  virsh destroy "$dom" >/dev/null 2>&1 || true
}

cleanup
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$REC_DISK"
qemu-img create -f qcow2 "$TARGET_DISK" 24G
qemu-img create -f qcow2 "$WRONG_DISK" 2G
cp "$BASE_NVRAM" "$REC_NVRAM"
if [[ -f /usr/share/edk2/x64/OVMF_VARS.4m.fd ]]; then
  cp /usr/share/edk2/x64/OVMF_VARS.4m.fd "$BOOT_NVRAM"
else
  cp "$BASE_NVRAM" "$BOOT_NVRAM"
fi
chmod 644 "$REC_NVRAM" "$BOOT_NVRAM"

echo "=== 1. Provision 0.8.1-1 Alonix target disk + wrong ESP disk + offline repair bundle ==="
virt-install \
  --name "$DOM_REC" \
  --memory 4096 --vcpus 4 --cpu host-passthrough --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$REC_NVRAM" \
  --disk path="$REC_DISK",format=qcow2,bus=virtio \
  --disk path="$TARGET_DISK",format=qcow2,bus=virtio \
  --disk path="$WRONG_DISK",format=qcow2,bus=virtio \
  --import --osinfo archlinux --network network=default,model=virtio \
  --graphics none --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 --noautoconsole

IP_REC="$(wait_ip "$DOM_REC")"
wait_ssh tester "$IP_REC"

scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "${ROOT_DIR}/packages/repair-existing-alonix.sh" "$KEYRING" "tester@${IP_REC}:/var/tmp/"
tar -C "$LAB_DIR" -cf - "repair-0.8.4-1" | ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP_REC}" "sudo mkdir -p /var/tmp && sudo tar -C /var/tmp -xf -"

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP_REC}" "bash -s" <<EOF
set -euo pipefail
sudo pacman -Sy --noconfirm --needed arch-install-scripts parted dosfstools btrfs-progs efibootmgr gptfdisk

# Wrong FAT32 ESP on /dev/vdc1
sudo parted -s /dev/vdc mklabel gpt mkpart "WRONG_EFI" fat32 1MiB 513MiB set 1 esp on
sudo udevadm settle
sudo mkfs.fat -F32 -n WRONG_EFI /dev/vdc1

# 2-partition Alonix 0.8.1-1 disk on /dev/vdb (ALONIX_EFI + ALONIX_ROOT)
sudo parted -s /dev/vdb mklabel gpt \
  mkpart "ALONIX_EFI" fat32 1MiB 1025MiB set 1 esp on \
  mkpart "ALONIX_ROOT" btrfs 1025MiB 100%
sudo udevadm settle
sudo mkfs.fat -F32 -n ALONIX_EFI /dev/vdb1
sudo mkfs.btrfs -f -L ALONIX_ROOT /dev/vdb2

sudo mkdir -p /mnt_t
sudo mount /dev/vdb2 /mnt_t
sudo btrfs subvolume create /mnt_t/@
sudo btrfs subvolume create /mnt_t/@home
sudo umount /mnt_t

sudo mount -o subvol=@ /dev/vdb2 /mnt_t
sudo mkdir -p /mnt_t/home /mnt_t/efi /mnt_t/etc/alonix
sudo mount -o subvol=@home /dev/vdb2 /mnt_t/home
sudo mount /dev/vdb1 /mnt_t/efi

sudo pacstrap -K /mnt_t base linux btrfs-progs openssh qemu-guest-agent networkmanager \
  hyprland kitty waybar gtk3 python-gobject xorg-xwayland ttf-dejavu sudo

# Install 0.8.1-1 package (without firmware/Atkinson/public repo)
curl -fsSL "${PKG_081_URL}" -o /tmp/alonix-core-0.8.1-1.pkg.tar.zst
curl -fsSL "${PKG_081_URL}.sig" -o /tmp/alonix-core-0.8.1-1.pkg.tar.zst.sig
sudo arch-chroot /mnt_t pacman-key --add /dev/stdin < /var/tmp/alonix-trusted.gpg
FPR=\$(gpg --show-keys --with-colons /var/tmp/alonix-trusted.gpg | awk -F: '/^fpr:/{print \$10; exit}')
sudo arch-chroot /mnt_t pacman-key --lsign-key "\$FPR"
sudo mkdir -p /mnt_t/var/cache/pacman/pkg
sudo cp /tmp/alonix-core-0.8.1-1.pkg.tar.zst /tmp/alonix-core-0.8.1-1.pkg.tar.zst.sig /mnt_t/var/cache/pacman/pkg/
sudo chmod 644 /mnt_t/var/cache/pacman/pkg/alonix-core-0.8.1-1.pkg.tar.zst*
sudo arch-chroot /mnt_t pacman -Sy --noconfirm
sudo arch-chroot /mnt_t pacman -U --noconfirm /var/cache/pacman/pkg/alonix-core-0.8.1-1.pkg.tar.zst
sudo rm -f /mnt_t/var/cache/pacman/pkg/alonix-core-0.8.1-1.pkg.tar.zst*

genfstab -U /mnt_t | sudo tee /mnt_t/etc/fstab >/dev/null
echo "alonix-repaired-vm" | sudo tee /mnt_t/etc/hostname >/dev/null
sudo touch /mnt_t/etc/alonix/repo-pending /mnt_t/etc/alonix-esp-sync

sudo arch-chroot /mnt_t useradd -m -G wheel -s /bin/bash alonixadmin
echo 'alonixadmin:AlonixTest!23' | sudo arch-chroot /mnt_t chpasswd
echo '%wheel ALL=(ALL:ALL) ALL' | sudo tee /mnt_t/etc/sudoers.d/10-wheel >/dev/null
sudo chmod 440 /mnt_t/etc/sudoers.d/10-wheel
sudo mkdir -p /mnt_t/home/alonixadmin/.ssh /mnt_t/etc/systemd/system/getty@tty1.service.d
sudo cp /home/tester/.ssh/authorized_keys /mnt_t/home/alonixadmin/.ssh/authorized_keys
sudo chown -R 1000:1000 /mnt_t/home/alonixadmin/.ssh
sudo chmod 700 /mnt_t/home/alonixadmin/.ssh
sudo chmod 600 /mnt_t/home/alonixadmin/.ssh/authorized_keys

sudo tee /mnt_t/etc/systemd/system/getty@tty1.service.d/autologin.conf >/dev/null <<'AUTO'
[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -f -- \u' --noclear --autologin alonixadmin %I $TERM
AUTO

sudo arch-chroot /mnt_t su - alonixadmin -c "alonix init && alonix set kitty font_size 17 && alonix commit -m 'personal font_size=17'"
sudo tee /mnt_t/home/alonixadmin/.bash_profile >/dev/null <<'BP'
[[ -f ~/.bashrc ]] && . ~/.bashrc
if [[ -z "\${DISPLAY:-}" && -z "\${WAYLAND_DISPLAY:-}" && "\$(tty)" == "/dev/tty1" ]]; then
  if command -v start-hyprland >/dev/null 2>&1; then
    exec dbus-run-session start-hyprland
  else
    exec dbus-run-session Hyprland
  fi
fi
BP
sudo chown 1000:1000 /mnt_t/home/alonixadmin/.bash_profile
sudo arch-chroot /mnt_t systemctl enable NetworkManager sshd qemu-guest-agent seatd
sudo arch-chroot /mnt_t bootctl --esp-path=/efi install --no-variables
ROOT_PARTUUID=\$(sudo blkid -s PARTUUID -o value /dev/vdb2)
sudo tee /mnt_t/efi/loader/loader.conf >/dev/null <<'LOADER'
default alonix.conf
timeout 1
LOADER
sudo tee /mnt_t/efi/loader/entries/alonix.conf >/dev/null <<ENTRY
title   Alonix Linux
linux   /EFI/alonix/vmlinuz-linux
initrd  /EFI/alonix/initramfs-linux.img
options root=PARTUUID=\${ROOT_PARTUUID} rootflags=subvol=@ rw quiet
ENTRY
sudo pkill -f '/mnt_t' || true
sleep 1
sudo umount -R /mnt_t || sudo umount -l -R /mnt_t
EOF

echo "=== 2. Part A: Shut down recovery VM, detach NIC (--network none), and rehearse offline repair ==="
shutdown_vm "$DOM_REC"
MAC_REC="$(virsh domiflist "$DOM_REC" | awk '/network/{if (!found) {print $5; found=1}}')"
if [[ -n "${MAC_REC:-}" ]]; then
  virsh detach-interface "$DOM_REC" network --mac "$MAC_REC" --config
fi
virsh start "$DOM_REC"
wait_agent "$DOM_REC"

agent_exec "$DOM_REC" '
set -euo pipefail
chmod +x /var/tmp/repair-existing-alonix.sh
# Verify no network routes exist
if ip route show default | grep -q .; then
  echo "FAIL: expected --network none!" >&2; exit 1
fi
echo "OFFLINE_CONFIRMED: no default route"

# Negative test: wrong ESP /dev/vdc1 MUST be rejected
if /var/tmp/repair-existing-alonix.sh /dev/vdb2 /dev/vdc1 /var/tmp/repair-0.8.4-1 /var/tmp/alonix-trusted.gpg >/tmp/neg.log 2>&1; then
  cat /tmp/neg.log >&2
  echo "FAIL: repair-existing-alonix.sh accepted wrong ESP!" >&2
  exit 1
fi
grep -q "SAFETY STOP: ESP mismatch!" /tmp/neg.log
echo "ASSERTED_OK: wrong ESP rejected with SAFETY STOP: ESP mismatch!"

# Positive test: matching ESP /dev/vdb1
/var/tmp/repair-existing-alonix.sh /dev/vdb2 /dev/vdb1 /var/tmp/repair-0.8.4-1 /var/tmp/alonix-trusted.gpg | tee /tmp/pos1.log
grep -q "REPAIR_APPLIED_SUCCESSFULLY" /tmp/pos1.log

# Idempotency / retry test: run a second time
/var/tmp/repair-existing-alonix.sh /dev/vdb2 /dev/vdb1 /var/tmp/repair-0.8.4-1 /var/tmp/alonix-trusted.gpg | tee /tmp/pos2.log
grep -q "REPAIR_APPLIED_SUCCESSFULLY" /tmp/pos2.log
echo "IDEMPOTENCY_OK"
mkdir -p /tmp/chk_efi
mount -o ro /dev/vdb1 /tmp/chk_efi
parted -s /dev/vdb print
find /tmp/chk_efi -maxdepth 4
umount /tmp/chk_efi
'

shutdown_vm "$DOM_REC"
virsh detach-disk "$DOM_REC" vdb --config >/dev/null 2>&1 || true

echo "=== 3. Boot repaired Alonix disk directly into Hyprland desktop & verify ==="
virt-install \
  --name "$DOM_BOOT" \
  --memory 4096 --vcpus 4 --cpu host-passthrough --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$BOOT_NVRAM" \
  --disk path="$TARGET_DISK",format=qcow2,bus=virtio \
  --import --osinfo archlinux --network network=default,model=virtio \
  --graphics spice,listen=127.0.0.1 --video virtio \
  --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 --noautoconsole

if ! IP_BOOT="$(wait_ip "$DOM_BOOT")"; then
  virsh screenshot "$DOM_BOOT" "${SHOT_DIR}/debug_boot.ppm" || true
  python3 -c "from PIL import Image; Image.open('${SHOT_DIR}/debug_boot.ppm').save('${SHOT_DIR}/debug_boot.png')" 2>/dev/null || true
  echo "FAIL: DOM_BOOT did not get an IP; saved screenshot to ${SHOT_DIR}/debug_boot.png" >&2
  exit 1
fi
wait_ssh alonixadmin "$IP_BOOT"
sleep 5

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_BOOT}" "bash -s" <<'EOF'
set -euo pipefail
test "$(pacman -Q alonix-core)" = "alonix-core 0.8.4-1"
pacman -Q linux-firmware wireless-regdb ttf-atkinson-hyperlegible >/dev/null
test ! -e /etc/alonix/repo-pending
grep -q 'https://mralony.github.io/Alonix/repo/stable/current' /etc/pacman.conf
test -s /efi/EFI/alonix/vmlinuz-linux
test -s /efi/EFI/alonix/initramfs-linux.img
grep -q 'font_size 17' ~/.config/kitty/alonix-theme.conf
if ! pgrep -x Hyprland >/dev/null; then
  systemctl status getty@tty1 --no-pager || true
  cat ~/.bash_profile || true
  exit 1
fi
echo "REPAIRED_BOOT_VERIFIED_OK"
EOF

echo "=== 4. Part B: Test graphical alonix-updater-ui (0.8.2-1 -> 0.8.4-1 + timeout recovery + Open Welcome) ==="
scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "$PKG_082_PATH" "${PKG_082_PATH}.sig" "${ROOT_DIR}/integrations/desktop/alonix-updater-ui" "alonixadmin@${IP_BOOT}:/tmp/"

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_BOOT}" "bash -s" <<'EOF'
set -euo pipefail
echo 'AlonixTest!23' | sudo -S pacman -U --noconfirm /tmp/7be06a743400-alonix-core-0.8.2-1-x86_64.pkg.tar.zst
echo 'AlonixTest!23' | sudo -S install -m 0755 /tmp/alonix-updater-ui /usr/bin/alonix-updater-ui
test "$(pacman -Q alonix-core)" = "alonix-core 0.8.2-1"

# Verify timeout / error recovery leaves Check Again and Install Updates sensitive
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export WAYLAND_DISPLAY="$(ls "$XDG_RUNTIME_DIR"/wayland-* 2>/dev/null | head -n1 | xargs -r basename)"
python3 - <<'PY'
import importlib.machinery, importlib.util, gi
gi.require_version("Gtk", "3.0")
from gi.repository import Gtk, GLib
loader = importlib.machinery.SourceFileLoader("updater_ui", "/usr/bin/alonix-updater-ui")
spec = importlib.util.spec_from_loader("updater_ui", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
win = mod.UpdaterWindow()
win._apply_check(124, "Timed out after 30s", "full", False, False)
assert win.recheck_btn.get_sensitive(), "Check Again remained disabled on timeout!"
assert win.apply_btn.get_sensitive(), "Install Updates remained disabled on timeout!"
assert win.wifi_btn.get_visible(), "Connect to Wi-Fi should be visible on timeout!"
win.destroy()
print("GUI_TIMEOUT_RECOVERY_OK")
PY

# Close auto-started Welcome so we can verify Open Welcome button launches it cleanly
pkill -f alonix-welcome || true
sleep 1

# Launch real /usr/bin/alonix-updater-ui in the live Hyprland session
nohup env XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" WAYLAND_DISPLAY="$WAYLAND_DISPLAY" /usr/bin/alonix-updater-ui >/tmp/updater_ui.log 2>&1 &
sleep 8
pgrep -af '/usr/bin/alonix-updater-ui'
EOF

virsh screenshot "$DOM_BOOT" "${SHOT_DIR}/updater_ui_before.ppm"

# Install Updates is focused after check completes -> Return opens password dialog
virsh send-key "$DOM_BOOT" KEY_ENTER
sleep 2

# Type AlonixTest!23 into the GTK password dialog
python3 - "$DOM_BOOT" <<'PY'
import subprocess, sys, time
dom = sys.argv[1]
keys = {
    'A': ['KEY_LEFTSHIFT', 'KEY_A'], 'l': ['KEY_L'], 'o': ['KEY_O'], 'n': ['KEY_N'],
    'i': ['KEY_I'], 'x': ['KEY_X'], 'T': ['KEY_LEFTSHIFT', 'KEY_T'], 'e': ['KEY_E'],
    's': ['KEY_S'], 't': ['KEY_T'], '!': ['KEY_LEFTSHIFT', 'KEY_1'], '2': ['KEY_2'], '3': ['KEY_3'],
}
for ch in "AlonixTest!23":
    subprocess.run(["virsh", "send-key", dom, *keys[ch]], check=True, stdout=subprocess.DEVNULL)
    time.sleep(0.08)
subprocess.run(["virsh", "send-key", dom, "KEY_ENTER"], check=True, stdout=subprocess.DEVNULL)
PY

# Wait up to 120s for pacman -Syu + alonix sync-system to finish upgrading to 0.8.3-1
if ! ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_BOOT}" "bash -s" <<'EOF'
set -euo pipefail
for _ in $(seq 1 60); do
  if [[ "$(pacman -Q alonix-core 2>/dev/null || true)" == "alonix-core 0.8.4-1" ]] && ! pgrep -x pacman >/dev/null; then
    sleep 3
    break
  fi
  sleep 2
done
if [[ "$(pacman -Q alonix-core)" != "alonix-core 0.8.4-1" ]]; then
  echo "UPGRADE_TIMEOUT_LOG:"
  cat /tmp/updater_ui.log || true
  exit 1
fi
grep -q 'font_size 17' ~/.config/kitty/alonix-theme.conf
EOF
then
  virsh screenshot "$DOM_BOOT" "${SHOT_DIR}/updater_ui_fail.ppm" || true
  python3 -c "from PIL import Image; Image.open('${SHOT_DIR}/updater_ui_fail.ppm').save('${SHOT_DIR}/updater_ui_fail.png')" 2>/dev/null || true
  exit 1
fi

virsh screenshot "$DOM_BOOT" "${SHOT_DIR}/updater_ui_done.ppm"

# Open Welcome is focused after completion -> Return launches alonix-welcome
virsh send-key "$DOM_BOOT" KEY_ENTER
sleep 3

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_BOOT}" "bash -s" <<'EOF'
set -euo pipefail
pgrep -af 'alonix-welcome' >/dev/null
echo "GUI_UPDATER_AND_OPEN_WELCOME_OK"
EOF

virsh screenshot "$DOM_BOOT" "${SHOT_DIR}/updater_open_welcome.ppm"
python3 - <<PY
from PIL import Image
for name in ("updater_ui_before", "updater_ui_done", "updater_open_welcome"):
    Image.open(f"${SHOT_DIR}/{name}.ppm").save(f"${SHOT_DIR}/{name}.png")
PY
echo "ALL_REPAIR_AND_GUI_UPDATER_TESTS_PASSED"
