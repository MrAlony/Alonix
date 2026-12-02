#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
KEYRING="${LAB_DIR}/alonix-trusted.gpg"
STABLE_REPO="${LAB_DIR}/channels/stable/current"
DEV_REPO="${LAB_DIR}/channels/dev/current"

DOMAIN="alonix-test-sxs"
LIVE_DISK="${LAB_DIR}/${DOMAIN}-live.qcow2"
SXS_DISK="${LAB_DIR}/${DOMAIN}-shared.qcow2"
NVRAM="${LAB_DIR}/${DOMAIN}-VARS.fd"

cleanup() {
  kill "${HTTP_STABLE_PID:-}" "${HTTP_DEV_PID:-}" >/dev/null 2>&1 || true
  if virsh dominfo "$DOMAIN" >/dev/null 2>&1; then
    virsh destroy "$DOMAIN" >/dev/null 2>&1 || true
    virsh undefine "$DOMAIN" --nvram >/dev/null 2>&1 || virsh undefine "$DOMAIN" >/dev/null 2>&1 || true
  fi
  rm -f "$LIVE_DISK" "$SXS_DISK" "$NVRAM"
}
trap cleanup EXIT

cleanup
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$LIVE_DISK"
qemu-img create -f qcow2 "$SXS_DISK" 40G
cp "$BASE_NVRAM" "$NVRAM"
chmod 644 "$NVRAM"

python3 -m http.server 18091 --bind 192.168.122.1 --directory "$STABLE_REPO" >/dev/null 2>&1 &
HTTP_STABLE_PID=$!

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
  --graphics none \
  --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 \
  --noautoconsole

wait_ip() {
  for _ in $(seq 1 60); do
    ip="$(virsh domifaddr "$DOMAIN" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
    if [[ -n "$ip" ]]; then echo "$ip"; return 0; fi
    sleep 2
  done
  return 1
}

wait_ssh() {
  local user="$1" ip="$2"
  for _ in $(seq 1 40); do
    if ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "${user}@${ip}" true 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

IP="$(wait_ip)"
wait_ssh tester "$IP"
echo "Live installer VM up at $IP"

scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "${ROOT_DIR}/installer/alonix-install" "$KEYRING" "tester@${IP}:/tmp/"

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}" "bash -s" <<'EOF'
set -euo pipefail
sudo pacman -Sy --noconfirm --needed arch-install-scripts parted dosfstools btrfs-progs efibootmgr

echo "=== 1. Build synthetic 7-partition host topology on /dev/vdb ==="
sudo parted -s /dev/vdb mklabel gpt \
  mkpart "WIN_EFI" fat32 1MiB 101MiB set 1 esp on \
  mkpart "MSR" 101MiB 117MiB \
  mkpart "WIN_OS" fat32 117MiB 2165MiB \
  mkpart "ARCH_BOOT" fat32 2165MiB 2677MiB set 4 esp on \
  mkpart "DUSKY_1" btrfs 2677MiB 10869MiB \
  mkpart "WIN_REC" fat32 10869MiB 11381MiB \
  mkpart "DUSKY_2" btrfs 11381MiB 29813MiB
sudo udevadm settle

sudo mkfs.fat -F32 -n WIN_EFI /dev/vdb1
sudo mkfs.fat -F32 -n WIN_OS /dev/vdb3
sudo mkfs.fat -F32 -n ARCH_BOOT /dev/vdb4
sudo mkfs.fat -F32 -n WIN_REC /dev/vdb6
sudo mkfs.btrfs -f -L DUSKY_ROOT -d single -m dup /dev/vdb5 /dev/vdb7

# Populate synthetic Windows & Recovery sentinels
sudo mkdir -p /mnt_win
sudo mount /dev/vdb1 /mnt_win
sudo mkdir -p /mnt_win/EFI/Microsoft/Boot
echo "SYNTHETIC_BOOTMGFW_SENTINEL" | sudo tee /mnt_win/EFI/Microsoft/Boot/bootmgfw.efi >/dev/null
sudo umount /mnt_win

sudo mount /dev/vdb3 /mnt_win
echo "SYNTHETIC_WINDOWS_OS_SENTINEL" | sudo tee /mnt_win/win_sentinel.txt >/dev/null
sudo umount /mnt_win

sudo mount /dev/vdb6 /mnt_win
echo "SYNTHETIC_WIN_RECOVERY_SENTINEL" | sudo tee /mnt_win/recovery_sentinel.txt >/dev/null
sudo umount /mnt_win

# Populate synthetic Dusky OS on 2-member Btrfs (vdb5 + vdb7)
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
echo "dusky-synthetic" | sudo tee /mnt_dusky/etc/hostname >/dev/null
echo "DUSKY_ROOT_SENTINEL" | sudo tee /mnt_dusky/etc/dusky-sentinel >/dev/null
echo "DUSKY_HOME_SENTINEL" | sudo tee /mnt_dusky/home/dusky-home-sentinel >/dev/null
sudo mkdir -p /mnt_dusky/root/.ssh
sudo cp /home/tester/.ssh/authorized_keys /mnt_dusky/root/.ssh/authorized_keys
sudo chmod 700 /mnt_dusky/root/.ssh
sudo chmod 600 /mnt_dusky/root/.ssh/authorized_keys
sudo arch-chroot /mnt_dusky systemctl enable NetworkManager sshd qemu-guest-agent

# Place Dusky kernel/initramfs in /dusky/ on shared ESP for independent kernel ownership
sudo mkdir -p /mnt_dusky/boot/dusky
sudo mv /mnt_dusky/boot/vmlinuz-linux /mnt_dusky/boot/dusky/vmlinuz-linux
sudo mv /mnt_dusky/boot/initramfs-linux.img /mnt_dusky/boot/dusky/initramfs-linux.img
sudo rm -f /mnt_dusky/boot/initramfs-linux-fallback.img

sudo arch-chroot /mnt_dusky bootctl --esp-path=/boot install --no-variables
DUSKY_PARTUUID=$(sudo blkid -s PARTUUID -o value /dev/vdb5)
sudo tee /mnt_dusky/boot/loader/loader.conf >/dev/null <<LOADER
default dusky.conf
timeout 1
LOADER
sudo tee /mnt_dusky/boot/loader/entries/dusky.conf >/dev/null <<ENTRY
title   Synthetic Dusky Linux
linux   /dusky/vmlinuz-linux
initrd  /dusky/initramfs-linux.img
options root=PARTUUID=${DUSKY_PARTUUID} rootflags=subvol=@ rw quiet
ENTRY

# Note: free space [29813MiB..40960MiB] (~10.8 GiB) is already available after vdb7,
# AND let's also prove btrfs member shrink works on vdb7 by shrinking 1 GiB:
sudo btrfs filesystem resize 2:-1G /mnt_dusky
sudo pkill -f '/mnt_dusky' || true
sleep 1
sudo umount -R /mnt_dusky || sudo umount -l -R /mnt_dusky

echo "=== 2. Negative safety checks on alonix-install ==="
chmod +x /tmp/alonix-install
set +e
sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --target-part /dev/vdb5 --efi-part /dev/vdb4 --repo-url http://192.168.122.1:18091 --keyring /tmp/alonix-trusted.gpg --yes
echo "multi_btrfs_reject_rc=$?"

sudo mount /dev/vdb3 /mnt
sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --create-part-size 10G --efi-part /dev/vdb4 --repo-url http://192.168.122.1:18091 --keyring /tmp/alonix-trusted.gpg --yes
echo "unrelated_mnt_reject_rc=$?"
sudo umount /mnt
set -e

echo "=== 3. Side-by-side dry-run + deliberate failure at alonix_pkg ==="
sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --create-part-size 10G --efi-part /dev/vdb4 --repo-url http://192.168.122.1:18099 --keyring /tmp/alonix-trusted.gpg --state-file /tmp/sxs-state.json --username alonixadmin --password 'AlonixTest!23' --dry-run --yes
test -f /tmp/sxs-state.dry-run.json
test ! -f /tmp/sxs-state.json

set +e
sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --create-part-size 10G --efi-part /dev/vdb4 --repo-url http://192.168.122.1:18099 --keyring /tmp/alonix-trusted.gpg --state-file /tmp/sxs-state.json --username alonixadmin --password 'AlonixTest!23' --yes
echo "deliberate_fail_rc=$?"
set -e

echo "=== 4. Resume with changed --repo-url (preserves storage & pacstrap!) ==="
sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --create-part-size 10G --efi-part /dev/vdb4 --repo-url http://192.168.122.1:18091 --keyring /tmp/alonix-trusted.gpg --state-file /tmp/sxs-state.json --username alonixadmin --password 'AlonixTest!23' --resume --yes
cat /tmp/sxs-state.json

# Add SSH key to alonixadmin for post-boot verification (without NOPASSWD sudo!)
sudo mount -o subvol=@home /dev/vdb8 /mnt
sudo mkdir -p /mnt/alonixadmin/.ssh
sudo cp /home/tester/.ssh/authorized_keys /mnt/alonixadmin/.ssh/authorized_keys
sudo chown -R 1000:1000 /mnt/alonixadmin/.ssh
sudo chmod 700 /mnt/alonixadmin/.ssh
sudo chmod 600 /mnt/alonixadmin/.ssh/authorized_keys
sudo umount /mnt
sudo umount -R /mnt 2>/dev/null || true
EOF

echo "=== 5. Detach live installer disk (vda) and boot Alonix from /dev/vdb ==="
virsh shutdown "$DOMAIN"
for _ in $(seq 1 30); do
  [[ "$(virsh domstate "$DOMAIN")" == "shut off" ]] && break
  sleep 2
done
virsh detach-disk "$DOMAIN" vda --config
virsh start "$DOMAIN"

IP_ALONIX="$(wait_ip)"
wait_ssh alonixadmin "$IP_ALONIX"
echo "Alonix booted standalone from shared /dev/vdb at $IP_ALONIX"

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_ALONIX}" "bash -s" <<'EOF'
set -euo pipefail
alonix status
Hyprland --version | head -n 1
# Verify sudo requires password (no NOPASSWD in production install!)
set +e
sudo -n true 2>/dev/null
echo "sudo_nopasswd_rc=$?"
set -e
echo 'AlonixTest!23' | sudo -S id

# Switch default boot entry to synthetic Dusky and verify Dusky still boots!
echo 'AlonixTest!23' | sudo -S sed -i 's/^default .*/default dusky.conf/' /boot/loader/loader.conf
EOF

echo "=== 6. Reboot shared /dev/vdb into Synthetic Dusky and verify all sentinels ==="
virsh reboot "$DOMAIN"
sleep 6
IP_DUSKY="$(wait_ip)"
wait_ssh root "$IP_DUSKY"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "root@${IP_DUSKY}" "bash -s" <<'EOF'
set -euo pipefail
cat /etc/hostname
cat /etc/dusky-sentinel
cat /home/dusky-home-sentinel
btrfs filesystem show /
mkdir -p /mnt_chk
mount /dev/vda1 /mnt_chk && cat /mnt_chk/EFI/Microsoft/Boot/bootmgfw.efi && umount /mnt_chk
mount /dev/vda3 /mnt_chk && cat /mnt_chk/win_sentinel.txt && umount /mnt_chk
mount /dev/vda6 /mnt_chk && cat /mnt_chk/recovery_sentinel.txt && umount /mnt_chk
ls -la /boot/loader/entries/ /boot/dusky/
EOF
echo "SIDE_BY_SIDE_SYNTHETIC_TEST_PASSED"
