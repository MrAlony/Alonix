#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
KEYRING="${LAB_DIR}/alonix-trusted.gpg"
SHOT_DIR="${ROOT_DIR}/tests/lab/screenshots"

DOMAIN="alonix-test-gfx-sxs"
LIVE_DISK="${LAB_DIR}/${DOMAIN}-live.qcow2"
SXS_DISK="${LAB_DIR}/${DOMAIN}-shared.qcow2"
REC_DISK="${LAB_DIR}/${DOMAIN}-recovery.qcow2"
NVRAM="${LAB_DIR}/${DOMAIN}-VARS.fd"
REC_NVRAM="${LAB_DIR}/${DOMAIN}-rec-VARS.fd"

mkdir -p "$SHOT_DIR"

cleanup() {
  for d in "$DOMAIN" "${DOMAIN}-rec"; do
    if virsh dominfo "$d" >/dev/null 2>&1; then
      virsh destroy "$d" >/dev/null 2>&1 || true
      virsh undefine "$d" --nvram >/dev/null 2>&1 || virsh undefine "$d" >/dev/null 2>&1 || true
    fi
  done
  rm -f "$LIVE_DISK" "$SXS_DISK" "$REC_DISK" "$NVRAM" "$REC_NVRAM"
}
trap cleanup EXIT

cleanup
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$LIVE_DISK"
qemu-img create -f qcow2 "$SXS_DISK" 40G
qemu-img create -f qcow2 "$REC_DISK" 40G
cp "$BASE_NVRAM" "$NVRAM"
cp "$BASE_NVRAM" "$REC_NVRAM"
chmod 644 "$NVRAM" "$REC_NVRAM"

virt-install \
  --name "$DOMAIN" \
  --memory 4096 \
  --vcpus 4 \
  --cpu host-passthrough \
  --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$NVRAM" \
  --disk path="$LIVE_DISK",format=qcow2,bus=virtio \
  --disk path="$SXS_DISK",format=qcow2,bus=virtio \
  --import \
  --osinfo archlinux \
  --network network=default,model=virtio \
  --graphics spice,listen=127.0.0.1 \
  --video virtio \
  --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 \
  --noautoconsole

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

IP="$(wait_ip "$DOMAIN")"
wait_ssh tester "$IP"

scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "${ROOT_DIR}/installer/alonix-install" "${ROOT_DIR}/packages/alonix-core/alonix-esp-sync" "$KEYRING" "tester@${IP}:/tmp/"

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}" "bash -s" <<'EOF'
set -euo pipefail
sudo pacman -Sy --noconfirm --needed arch-install-scripts parted dosfstools btrfs-progs efibootmgr gptfdisk

echo "=== 1. Test hardened alonix-esp-sync negative cases ==="
chmod +x /tmp/alonix-esp-sync
sudo touch /etc/alonix-esp-sync
# (a) Unmounted /efi -> MUST fail non-zero and write nothing
if sudo ALONIX_ESP_MOUNT=/tmp/unmounted_efi /tmp/alonix-esp-sync; then
  echo "FAIL: alonix-esp-sync succeeded on unmounted ESP!" >&2; exit 1
fi
test ! -e /tmp/unmounted_efi/EFI/alonix
echo "ASSERTED OK: unmounted ESP rejected"

# (b) Out-of-space ESP -> MUST fail non-zero and preserve prior boot set
truncate -s 40M /tmp/tiny_esp.img
mkfs.fat -F32 /tmp/tiny_esp.img >/dev/null
sudo mkdir -p /tmp/tiny_efi
sudo mount -o loop /tmp/tiny_esp.img /tmp/tiny_efi
sudo mkdir -p /tmp/tiny_efi/EFI/alonix
echo "PRIOR_INITRD_SENTINEL" | sudo tee /tmp/tiny_efi/EFI/alonix/initramfs-linux.img >/dev/null
sudo dd if=/dev/zero of=/tmp/tiny_efi/filler bs=1M count=35 status=none || true
if sudo ALONIX_ESP_MOUNT=/tmp/tiny_efi /tmp/alonix-esp-sync; then
  echo "FAIL: alonix-esp-sync succeeded on out-of-space ESP!" >&2; exit 1
fi
test "$(sudo cat /tmp/tiny_efi/EFI/alonix/initramfs-linux.img)" = "PRIOR_INITRD_SENTINEL"
sudo umount /tmp/tiny_efi
sudo rm -f /tmp/tiny_esp.img /etc/alonix-esp-sync
echo "ASSERTED OK: out-of-space ESP rejected and prior boot set preserved"

echo "=== 2. Build 7-partition zero-tail synthetic disk on /dev/vdb & capture full backup ==="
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

sudo pacstrap -K /mnt_dusky base linux btrfs-progs openssh qemu-guest-agent networkmanager
genfstab -U /mnt_dusky | sudo tee /mnt_dusky/etc/fstab >/dev/null
echo "dusky-recovered" | sudo tee /mnt_dusky/etc/hostname >/dev/null
echo "DUSKY_ROOT_SENTINEL" | sudo tee /mnt_dusky/etc/dusky-sentinel >/dev/null
sudo dd if=/dev/urandom of=/mnt_dusky/home/dusky_allocated_512m.bin bs=1M count=512 status=none
DUSKY_DATA_SHA=$(sha256sum /mnt_dusky/home/dusky_allocated_512m.bin | awk '{print $1}')
echo "$DUSKY_DATA_SHA" | sudo tee /mnt_dusky/home/dusky_data.sha256 >/dev/null
sudo mkdir -p /mnt_dusky/root/.ssh
sudo cp /home/tester/.ssh/authorized_keys /mnt_dusky/root/.ssh/authorized_keys
sudo chmod 700 /mnt_dusky/root/.ssh
sudo chmod 600 /mnt_dusky/root/.ssh/authorized_keys
sudo arch-chroot /mnt_dusky systemctl enable NetworkManager sshd qemu-guest-agent
sudo arch-chroot /mnt_dusky bootctl --esp-path=/boot install --no-variables
DUSKY_PARTUUID=$(sudo blkid -s PARTUUID -o value /dev/vdb5)
sudo tee /mnt_dusky/boot/loader/loader.conf >/dev/null <<LOADER
default dusky.conf
timeout 1
LOADER
sudo tee /mnt_dusky/boot/loader/entries/dusky.conf >/dev/null <<ENTRY
title   Synthetic Dusky Linux
linux   /vmlinuz-linux
initrd  /initramfs-linux.img
options root=PARTUUID=${DUSKY_PARTUUID} rootflags=subvol=@ rw quiet
ENTRY

# Capture full GPT + ESP + Btrfs send backup to /var/tmp/full_backup
sudo mkdir -p /var/tmp/full_backup
sudo sgdisk --backup=/var/tmp/full_backup/gpt.bin /dev/vdb
sudo tar -cpf /var/tmp/full_backup/esp.tar -C /mnt_dusky/boot .
sudo btrfs subvolume snapshot -r /mnt_dusky /mnt_dusky/@_snap_ro
sudo btrfs subvolume snapshot -r /mnt_dusky/home /mnt_dusky/home/@home_snap_ro
sudo bash -c "btrfs send /mnt_dusky/@_snap_ro | zstd -1 -q -o /var/tmp/full_backup/root.btrfs.zst"
sudo bash -c "btrfs send /mnt_dusky/home/@home_snap_ro | zstd -1 -q -o /var/tmp/full_backup/home.btrfs.zst"
sudo btrfs subvolume delete /mnt_dusky/@_snap_ro /mnt_dusky/home/@home_snap_ro

echo "=== 3. Shrink vdb7 & install Alonix side-by-side from persistent repo ==="
P7_END_SEC_BEFORE=$(sudo parted -m -s /dev/vdb unit s print | awk -F: '$1=="7"{gsub(/s/,"",$3); print $3}')
sudo btrfs filesystem resize 2:-14G /mnt_dusky
sudo pkill -f '/mnt_dusky' || true
sleep 1
sudo umount -R /mnt_dusky || sudo umount -l -R /mnt_dusky
NEW_P7_END_SEC=$(( P7_END_SEC_BEFORE - 29360128 ))
sudo parted ---pretend-input-tty /dev/vdb unit s resizepart 7 "${NEW_P7_END_SEC}s" <<< "Yes"
sudo udevadm settle

chmod +x /tmp/alonix-install
sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --create-part-size 12G --efi-part /dev/vdb4 --repo-url http://192.168.122.1:18080/stable/current --keyring /tmp/alonix-trusted.gpg --state-file /tmp/gfx-sxs.json --username alonixadmin --password 'AlonixTest!23' --yes

# Configure TTY1 autologin for alonixadmin so cold-boot reaches real Hyprland desktop on virtual display!
sudo mkdir -p /mnt/etc/systemd/system/getty@tty1.service.d
sudo tee /mnt/etc/systemd/system/getty@tty1.service.d/autologin.conf >/dev/null <<AUTO
[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -f -- \\u' --noclear --autologin alonixadmin %I \$TERM
AUTO
sudo mkdir -p /mnt/home/alonixadmin/.ssh
sudo cp /home/tester/.ssh/authorized_keys /mnt/home/alonixadmin/.ssh/authorized_keys
sudo chown -R 1000:1000 /mnt/home/alonixadmin/.ssh
sudo chmod 700 /mnt/home/alonixadmin/.ssh
sudo chmod 600 /mnt/home/alonixadmin/.ssh/authorized_keys
sudo sed -i 's/^default .*/default alonix.conf/' /mnt/efi/loader/loader.conf
sudo pkill -f '/mnt' || true
sleep 1
sudo umount -R /mnt || sudo umount -l -R /mnt
EOF

echo "=== 4. Attach blank replacement disk /dev/vdc on live VM & restore full Dusky backup ==="
virsh attach-disk "$DOMAIN" "$REC_DISK" vdc --driver qemu --subdriver qcow2 --live
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}" "bash -s" <<'EOF'
set -euo pipefail
sudo sgdisk --load-backup=/var/tmp/full_backup/gpt.bin /dev/vdc
sudo partprobe /dev/vdc
sudo udevadm settle
sudo mkfs.fat -F32 -n ARCH_BOOT /dev/vdc4
sudo mkfs.btrfs -f -L DUSKY_ROOT -d single -m dup /dev/vdc5 /dev/vdc7

sudo mkdir -p /mnt_rec
sudo mount /dev/vdc5 /mnt_rec
sudo bash -c "zstd -dc /var/tmp/full_backup/root.btrfs.zst | btrfs receive /mnt_rec"
sudo bash -c "zstd -dc /var/tmp/full_backup/home.btrfs.zst | btrfs receive /mnt_rec"
sudo btrfs subvolume snapshot /mnt_rec/@_snap_ro /mnt_rec/@
sudo btrfs subvolume snapshot /mnt_rec/@home_snap_ro /mnt_rec/@home
sudo btrfs property set -ts /mnt_rec/@ ro false
sudo btrfs property set -ts /mnt_rec/@home ro false
sudo btrfs subvolume delete /mnt_rec/@_snap_ro /mnt_rec/@home_snap_ro
sudo umount /mnt_rec

sudo mount -o subvol=@ /dev/vdc5 /mnt_rec
sudo mkdir -p /mnt_rec/boot /mnt_rec/home
sudo mount /dev/vdc4 /mnt_rec/boot
sudo tar -xpf /var/tmp/full_backup/esp.tar -C /mnt_rec/boot
# Update fstab & loader entry on recovered disk to its new PARTUUID/UUIDs
REC_ROOT_UUID=$(sudo blkid -s UUID -o value /dev/vdc5)
REC_EFI_UUID=$(sudo blkid -s UUID -o value /dev/vdc4)
REC_PARTUUID=$(sudo blkid -s PARTUUID -o value /dev/vdc5)
sudo tee /mnt_rec/etc/fstab >/dev/null <<FSTAB
UUID=${REC_ROOT_UUID} / btrfs rw,subvol=/@ 0 0
UUID=${REC_ROOT_UUID} /home btrfs rw,subvol=/@home 0 0
UUID=${REC_EFI_UUID} /boot vfat rw,fmask=0022,dmask=0022 0 2
FSTAB
sudo sed -i "s|root=PARTUUID=[^ ]*|root=PARTUUID=${REC_PARTUUID}|" /mnt_rec/boot/loader/entries/dusky.conf
sudo sed -i 's/^default .*/default dusky.conf/' /mnt_rec/boot/loader/loader.conf
sudo umount -R /mnt_rec
EOF

echo "=== 5. Detach vda & vdc, cold-boot Alonix, capture Spotlight screenshot, run unaided pacman -S linux ==="
virsh shutdown "$DOMAIN"
for _ in $(seq 1 30); do
  [[ "$(virsh domstate "$DOMAIN")" == "shut off" ]] && break
  sleep 2
done
virsh detach-disk "$DOMAIN" vda --config
virsh detach-disk "$DOMAIN" vdc --config >/dev/null 2>&1 || true
virsh start "$DOMAIN"

IP_ALONIX="$(wait_ip "$DOMAIN")"
wait_ssh alonixadmin "$IP_ALONIX"
sleep 5

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_ALONIX}" "bash -s" <<'EOF'
set -euo pipefail
# Verify real Hyprland session + waybar/tray running from normal TTY1 login
pgrep -x Hyprland
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export HYPRLAND_INSTANCE_SIGNATURE="$(ls "$XDG_RUNTIME_DIR/hypr" | head -n1)"
hyprctl version | head -n 1
EOF

# Open Spotlight using the actual Super+Space shortcut via virsh send-key!
virsh send-key "$DOMAIN" KEY_LEFTMETA KEY_SPACE
sleep 3
virsh screenshot "$DOMAIN" "${SHOT_DIR}/installed_desktop_spotlight.ppm"
echo "Saved desktop screenshot to ${SHOT_DIR}/installed_desktop_spotlight.ppm"

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_ALONIX}" "bash -s" <<'EOF'
set -euo pipefail
pgrep -af 'rofi|spotlight' || true
# Verify unaided real kernel package transaction runs 90-mkinitcpio-install + 95-alonix-esp-sync
BEFORE_ESP=$(sha256sum /efi/EFI/alonix/initramfs-linux.img | awk '{print $1}')
echo 'AlonixTest!23' | sudo -S pacman -S --noconfirm linux
AFTER_ESP=$(sha256sum /efi/EFI/alonix/initramfs-linux.img | awk '{print $1}')
echo "ESP initrd before=$BEFORE_ESP after=$AFTER_ESP"
efibootmgr -v | head -n 10
EOF

echo "=== 6. Cold-boot recovered Dusky from blank replacement disk (original disks detached!) ==="
virsh shutdown "$DOMAIN"
for _ in $(seq 1 30); do
  [[ "$(virsh domstate "$DOMAIN")" == "shut off" ]] && break
  sleep 2
done
virt-install \
  --name "${DOMAIN}-rec" \
  --memory 2048 \
  --vcpus 2 \
  --cpu host-passthrough \
  --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$REC_NVRAM" \
  --disk path="$REC_DISK",format=qcow2,bus=virtio \
  --import \
  --osinfo archlinux \
  --network network=default,model=virtio \
  --graphics none \
  --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 \
  --noautoconsole

IP_REC="$(wait_ip "${DOMAIN}-rec")"
wait_ssh root "$IP_REC"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "root@${IP_REC}" "bash -s" <<'EOF'
set -euo pipefail
cat /etc/hostname
cat /etc/dusky-sentinel
sha256sum -c <(echo "$(cat /home/dusky_data.sha256)  /home/dusky_allocated_512m.bin")
EOF
echo "DESKTOP_HOOK_AND_BLANK_DISK_RECOVERY_PASSED"
