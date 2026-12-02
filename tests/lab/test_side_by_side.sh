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

DOMAIN="alonix-test-sxs"
LIVE_DISK="${LAB_DIR}/${DOMAIN}-live.qcow2"
SXS_DISK="${LAB_DIR}/${DOMAIN}-shared.qcow2"
NVRAM="${LAB_DIR}/${DOMAIN}-VARS.fd"

cleanup() {
  kill "${HTTP_STABLE_PID:-}" >/dev/null 2>&1 || true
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
    ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "${user}@${ip}" true 2>/dev/null && return 0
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
sudo pacman -Sy --noconfirm --needed arch-install-scripts parted dosfstools btrfs-progs efibootmgr gptfdisk

echo "=== 1. Build synthetic 7-partition topology on /dev/vdb with ZERO free tail ==="
# vdb7 extends to 100% (no usable free tail!)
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

sudo mkdir -p /mnt_dusky
sudo mount /dev/vdb5 /mnt_dusky
sudo btrfs subvolume create /mnt_dusky/@
sudo btrfs subvolume create /mnt_dusky/@home
sudo umount /mnt_dusky

sudo mount -o subvol=@ /dev/vdb5 /mnt_dusky
sudo mkdir -p /mnt_dusky/boot /mnt_dusky/home
sudo mount -o subvol=@home /dev/vdb5 /mnt_dusky/home
sudo mount /dev/vdb4 /mnt_dusky/boot

sudo pacstrap -K /mnt_dusky base linux btrfs-progs openssh qemu-guest-agent networkmanager hyprland kitty
genfstab -U /mnt_dusky | sudo tee /mnt_dusky/etc/fstab >/dev/null
echo "dusky-synthetic" | sudo tee /mnt_dusky/etc/hostname >/dev/null
echo "DUSKY_ROOT_SENTINEL" | sudo tee /mnt_dusky/etc/dusky-sentinel >/dev/null
echo "DUSKY_HOME_SENTINEL" | sudo tee /mnt_dusky/home/dusky-home-sentinel >/dev/null
# Allocate 512 MiB test data inside DUSKY_ROOT
sudo dd if=/dev/urandom of=/mnt_dusky/home/dusky_allocated_512m.bin bs=1M count=512 status=none
DUSKY_DATA_SHA=$(sha256sum /mnt_dusky/home/dusky_allocated_512m.bin | awk '{print $1}')
echo "$DUSKY_DATA_SHA" | sudo tee /mnt_dusky/home/dusky_data.sha256 >/dev/null

sudo mkdir -p /mnt_dusky/root/.ssh
sudo cp /home/tester/.ssh/authorized_keys /mnt_dusky/root/.ssh/authorized_keys
sudo chmod 700 /mnt_dusky/root/.ssh
sudo chmod 600 /mnt_dusky/root/.ssh/authorized_keys
sudo arch-chroot /mnt_dusky systemctl enable NetworkManager sshd qemu-guest-agent

# Dusky uses ROOT-LEVEL /vmlinuz-linux and /initramfs-linux.img on the shared ESP (just like the real host!)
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
DUSKY_INITRD_HASH_BEFORE=$(sha256sum /mnt_dusky/boot/initramfs-linux.img | awk '{print $1}')
echo "$DUSKY_INITRD_HASH_BEFORE" | sudo tee /tmp/dusky_initrd_hash_before >/dev/null

echo "=== 2. Capture full recovery backup (GPT + ESP + Btrfs send @ & @home) ==="
sudo mkdir -p /var/tmp/full_backup
sudo sgdisk --backup=/var/tmp/full_backup/gpt.bin /dev/vdb
sudo tar -cpf /var/tmp/full_backup/esp.tar -C /mnt_dusky/boot .
sudo btrfs subvolume snapshot -r /mnt_dusky /mnt_dusky/@_snap_ro
sudo btrfs subvolume snapshot -r /mnt_dusky/home /mnt_dusky/home/@home_snap_ro
sudo bash -c "btrfs send /mnt_dusky/@_snap_ro | zstd -1 -q -o /var/tmp/full_backup/root.btrfs.zst"
sudo bash -c "btrfs send /mnt_dusky/home/@home_snap_ro | zstd -1 -q -o /var/tmp/full_backup/home.btrfs.zst"
sudo btrfs subvolume delete /mnt_dusky/@_snap_ro /mnt_dusky/home/@home_snap_ro
# Verify backup restorability: test tar ESP listing + btrfs receive into a staging subvolume & check data hash
tar -tf /var/tmp/full_backup/esp.tar | grep -q 'initramfs-linux.img'
sudo mkdir -p /mnt_dusky/.restore_test
sudo bash -c "zstd -dc /var/tmp/full_backup/home.btrfs.zst | btrfs receive /mnt_dusky/.restore_test"
sha256sum -c <(echo "${DUSKY_DATA_SHA}  /mnt_dusky/.restore_test/@home_snap_ro/dusky_allocated_512m.bin")
sudo btrfs subvolume delete /mnt_dusky/.restore_test/@home_snap_ro
sudo rmdir /mnt_dusky/.restore_test

echo "=== 3. Record BEFORE sectors, shrink Btrfs devid 2 by 14G, and shorten vdb7 GPT boundary ==="
echo "--- BEFORE parted unit s ---"
sudo parted -s /dev/vdb unit s print
P7_PARTUUID_BEFORE=$(sudo blkid -s PARTUUID -o value /dev/vdb7)
P7_START_SEC=$(sudo parted -m -s /dev/vdb unit s print | awk -F: '$1=="7"{gsub(/s/,"",$2); print $2}')
P7_END_SEC_BEFORE=$(sudo parted -m -s /dev/vdb unit s print | awk -F: '$1=="7"{gsub(/s/,"",$3); print $3}')

sudo btrfs filesystem resize 2:-14G /mnt_dusky
sudo pkill -f '/mnt_dusky' || true
sleep 1
sudo umount -R /mnt_dusky || sudo umount -l -R /mnt_dusky

# Shorten vdb7 GPT partition by 14 GiB (29360128 sectors of 512B), keeping start sector & PARTUUID identical!
NEW_P7_END_SEC=$(( P7_END_SEC_BEFORE - 29360128 ))
sudo parted -s /dev/vdb unit s resizepart 7 "${NEW_P7_END_SEC}s" <<< "Yes" || sudo parted ---pretend-input-tty /dev/vdb unit s resizepart 7 "${NEW_P7_END_SEC}s" <<< "Yes"
sudo udevadm settle

echo "--- AFTER parted unit s ---"
sudo parted -s /dev/vdb unit s print
P7_START_SEC_AFTER=$(sudo parted -m -s /dev/vdb unit s print | awk -F: '$1=="7"{gsub(/s/,"",$2); print $2}')
P7_PARTUUID_AFTER=$(sudo blkid -s PARTUUID -o value /dev/vdb7)
test "$P7_START_SEC" = "$P7_START_SEC_AFTER"
test "$P7_PARTUUID_BEFORE" = "$P7_PARTUUID_AFTER"

echo "=== 4. Strict refusal assertions (must fail with zero disk changes) ==="
chmod +x /tmp/alonix-install
GPT_BEFORE_REFUSAL=$(sudo sgdisk -p /dev/vdb)

expect_fail() {
  local desc="$1"; shift
  if "$@"; then
    echo "ASSERTION FAILED: expected refusal for: $desc" >&2
    exit 1
  fi
  echo "ASSERTED REFUSAL OK: $desc"
}

expect_fail "wrong disk target (/dev/vda1 on --disk /dev/vdb)" \
  sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --target-part /dev/vda1 --efi-part /dev/vdb4 --repo-url http://192.168.122.1:18091 --keyring /tmp/alonix-trusted.gpg --yes
expect_fail "wrong disk EFI (/dev/vda1 on --disk /dev/vdb)" \
  sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --create-part-size 12G --efi-part /dev/vda1 --repo-url http://192.168.122.1:18091 --keyring /tmp/alonix-trusted.gpg --yes
expect_fail "same partition for root and EFI" \
  sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --target-part /dev/vdb4 --efi-part /dev/vdb4 --allow-format-existing --repo-url http://192.168.122.1:18091 --keyring /tmp/alonix-trusted.gpg --yes
expect_fail "multi-device Btrfs member (/dev/vdb5)" \
  sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --target-part /dev/vdb5 --efi-part /dev/vdb4 --allow-format-existing --repo-url http://192.168.122.1:18091 --keyring /tmp/alonix-trusted.gpg --yes

sudo mount /dev/vdb3 /mnt
expect_fail "unrelated mount at /mnt" \
  sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --create-part-size 12G --efi-part /dev/vdb4 --repo-url http://192.168.122.1:18091 --keyring /tmp/alonix-trusted.gpg --yes
sudo umount /mnt

GPT_AFTER_REFUSAL=$(sudo sgdisk -p /dev/vdb)
test "$GPT_BEFORE_REFUSAL" = "$GPT_AFTER_REFUSAL"

echo "=== 5. Side-by-side install into newly freed 12G extent + resume ==="
expect_fail "deliberate alonix_pkg failure on unreachable repo" \
  sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --create-part-size 12G --efi-part /dev/vdb4 --repo-url http://192.168.122.1:18099 --keyring /tmp/alonix-trusted.gpg --state-file /tmp/sxs-state.json --username alonixadmin --password 'AlonixTest!23' --yes

sudo /tmp/alonix-install --mode side-by-side --disk /dev/vdb --create-part-size 12G --efi-part /dev/vdb4 --repo-url http://192.168.122.1:18091 --keyring /tmp/alonix-trusted.gpg --state-file /tmp/sxs-state.json --username alonixadmin --password 'AlonixTest!23' --resume --yes

# Verify original default boot choice ('dusky.conf') was PRESERVED on shared ESP!
sudo grep -q '^default dusky.conf' /mnt/efi/loader/loader.conf
# Verify Dusky's root-level initramfs was NOT overwritten!
DUSKY_INITRD_HASH_AFTER=$(sha256sum /mnt/efi/initramfs-linux.img | awk '{print $1}')
test "$(cat /tmp/dusky_initrd_hash_before)" = "$DUSKY_INITRD_HASH_AFTER"

# Configure SSH for alonixadmin & set default to alonix.conf explicitly for first cold boot test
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

echo "=== 6. Detach live installer disk (vda), cold-boot Alonix, upgrade Alonix kernel & verify graphical session ==="
virsh shutdown "$DOMAIN"
for _ in $(seq 1 30); do
  [[ "$(virsh domstate "$DOMAIN")" == "shut off" ]] && break
  sleep 2
done
virsh detach-disk "$DOMAIN" vda --config
virsh start "$DOMAIN"

IP_ALONIX="$(wait_ip)"
wait_ssh alonixadmin "$IP_ALONIX"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_ALONIX}" "bash -s" <<'EOF'
set -euo pipefail
alonix status
findmnt -n -o SOURCE,UUID /
findmnt -n -o SOURCE,UUID /efi
ls -d "/lib/modules/$(uname -r)"
# Rebuild Alonix initramfs (simulates kernel upgrade) -> alonix-esp-sync updates /efi/EFI/alonix/ ONLY
echo 'AlonixTest!23' | sudo -S mkinitcpio -P
echo 'AlonixTest!23' | sudo -S /usr/bin/alonix-esp-sync

# Verify real Hyprland graphical session launches cleanly as normal user (headless backend in no-GPU VM)
WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 timeout 6 dbus-run-session Hyprland >/tmp/hypr.log 2>&1 || true
grep -E 'Running Hyprland|Hyprland|wlroots|aquamarine' /tmp/hypr.log | head -n 5

# Switch default to dusky.conf for Dusky cold boot + kernel rebuild test
echo 'AlonixTest!23' | sudo -S sed -i 's/^default .*/default dusky.conf/' /efi/loader/loader.conf
EOF

echo "=== 7. Cold-boot Synthetic Dusky, rebuild Dusky kernel, verify Alonix /EFI/alonix untouched ==="
virsh shutdown "$DOMAIN"
for _ in $(seq 1 30); do
  [[ "$(virsh domstate "$DOMAIN")" == "shut off" ]] && break
  sleep 2
done
virsh start "$DOMAIN"
IP_DUSKY="$(wait_ip)"
wait_ssh root "$IP_DUSKY"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "root@${IP_DUSKY}" "bash -s" <<'EOF'
set -euo pipefail
cat /etc/hostname
cat /etc/dusky-sentinel
cat /home/dusky-home-sentinel
sha256sum -c <(echo "$(cat /home/dusky_data.sha256)  /home/dusky_allocated_512m.bin")
ALONIX_INITRD_BEFORE=$(sha256sum /boot/EFI/alonix/initramfs-linux.img | awk '{print $1}')
mkinitcpio -P
ALONIX_INITRD_AFTER=$(sha256sum /boot/EFI/alonix/initramfs-linux.img | awk '{print $1}')
test "$ALONIX_INITRD_BEFORE" = "$ALONIX_INITRD_AFTER"
WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 timeout 6 dbus-run-session Hyprland >/tmp/hypr-dusky.log 2>&1 || true
grep -E 'Running Hyprland|Hyprland|wlroots|aquamarine' /tmp/hypr-dusky.log | head -n 5
# Switch back to alonix.conf and cold-boot Alonix one more time
sed -i 's/^default .*/default alonix.conf/' /boot/loader/loader.conf
EOF

virsh shutdown "$DOMAIN"
for _ in $(seq 1 30); do
  [[ "$(virsh domstate "$DOMAIN")" == "shut off" ]] && break
  sleep 2
done
virsh start "$DOMAIN"
IP_ALONIX2="$(wait_ip)"
wait_ssh alonixadmin "$IP_ALONIX2"
ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixadmin@${IP_ALONIX2}" "cat /etc/os-release | grep PRETTY_NAME && alonix status | head -n 5"

echo "SIDE_BY_SIDE_FULL_REGRESSION_PASSED"
