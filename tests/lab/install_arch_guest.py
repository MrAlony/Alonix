#!/usr/bin/env python3
"""
Automate UEFI + BTRFS Arch Linux installation inside alonix-lab-base
via `virsh console` (pure Python stdlib, no external deps).
"""
import base64
import os
import pty
import re
import select
import sys
import time


def wait_for(fd: int, needle: bytes, timeout: int = 120) -> bytes:
    buf = b""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 1.0)
        if fd in r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
            if needle in buf:
                return buf
    raise TimeoutError(f"Timed out waiting for {needle!r}")


def send_cmd(fd: int, cmd: str, marker: str, timeout: int = 300) -> None:
    payload = f"{cmd}; echo __DONE_{marker}=$?__\n".encode()
    os.write(fd, payload)
    pattern = re.compile(rf"__DONE_{marker}=([0-9]+)__".encode())
    buf = b""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 1.0)
        if fd in r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
            m = pattern.search(buf)
            if m:
                code = m.group(1)
                if code != b"0":
                    raise RuntimeError(f"Command failed ({code!r}): {cmd}")
                return
    raise TimeoutError(f"Timed out waiting for completion of {marker}")


def main() -> int:
    if len(sys.argv) < 3:
        print("usage: install_arch_guest.py <domain> <ssh_pubkey_path>", file=sys.stderr)
        return 1

    domain = sys.argv[1]
    with open(sys.argv[2], "r", encoding="utf-8") as f:
        ssh_pub = f.read().strip()

    pid, fd = pty.fork()
    if pid == 0:
        os.execvp("virsh", ["virsh", "console", domain])

    try:
        # Wait for systemd-boot menu on serial, then append console=ttyS0,115200
        wait_for(fd, b"Arch Linux install medium", timeout=60)
        time.sleep(0.5)
        os.write(fd, b"e")
        time.sleep(1.0)
        os.write(fd, b" console=ttyS0,115200\r")

        # Wait for boot prompt (send occasional newline)
        deadline = time.monotonic() + 180
        buf = b""
        while time.monotonic() < deadline:
            r, _, _ = select.select([fd], [], [], 5.0)
            if fd in r:
                chunk = os.read(fd, 4096)
                buf += chunk
                sys.stdout.buffer.write(chunk)
                sys.stdout.buffer.flush()
                if b"@archiso" in buf or b"archiso login:" in buf:
                    break
            else:
                os.write(fd, b"\n")
        else:
            raise TimeoutError("Arch ISO did not reach shell prompt")

        if b"archiso login:" in buf and b"@archiso" not in buf:
            os.write(fd, b"root\n")
            wait_for(fd, b"@archiso", timeout=30)

        # Partition /dev/vda: 512M EFI + rest BTRFS
        send_cmd(fd, "wipefs -af /dev/vda && parted -s /dev/vda mklabel gpt mkpart ESP fat32 1MiB 513MiB set 1 esp on mkpart root btrfs 513MiB 100%", "PART")
        send_cmd(fd, "mkfs.fat -F32 /dev/vda1 && mkfs.btrfs -f /dev/vda2", "MKFS")
        send_cmd(fd, "mount /dev/vda2 /mnt && btrfs subvolume create /mnt/@ && btrfs subvolume create /mnt/@home && btrfs subvolume create /mnt/@snapshots && umount /mnt", "SUBVOL")
        send_cmd(fd, "mount -o noatime,compress=zstd:1,subvol=@ /dev/vda2 /mnt && mkdir -p /mnt/{boot,home,.snapshots} && mount -o noatime,compress=zstd:1,subvol=@home /dev/vda2 /mnt/home && mount -o noatime,compress=zstd:1,subvol=@snapshots /dev/vda2 /mnt/.snapshots && mount /dev/vda1 /mnt/boot", "MOUNT")

        # Install base + desktop + guest agent
        pkgs = (
            "base linux btrfs-progs git sudo openssh qemu-guest-agent networkmanager "
            "hyprland kitty rofi-wayland waybar pipewire wireplumber mesa seatd polkit "
            "ttf-dejavu grim"
        )
        send_cmd(fd, f"pacstrap -K /mnt {pkgs}", "PACSTRAP", timeout=900)
        send_cmd(fd, "genfstab -U /mnt >> /mnt/etc/fstab", "FSTAB")

        # Configure system in chroot (base64-encoded to avoid zsh heredoc/completion issues)
        chroot_script = f"""#!/usr/bin/env bash
set -euo pipefail
ln -sf /usr/share/zoneinfo/UTC /etc/localtime
echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf
echo "alonix-lab" > /etc/hostname
printf '%s\\n' 'NAME="Alonix"' 'PRETTY_NAME="Alonix"' 'ID=alonix' 'ID_LIKE=arch' 'BUILD_ID=rolling' > /etc/os-release.alonix
mv -Tf /etc/os-release.alonix /etc/os-release

bootctl install
PARTUUID=$(blkid -s PARTUUID -o value /dev/vda2)
printf "default arch.conf\\ntimeout 1\\neditor no\\n" > /boot/loader/loader.conf
printf "title   Alonix\\nlinux   /vmlinuz-linux\\ninitrd  /initramfs-linux.img\\noptions root=PARTUUID=%s rootflags=subvol=@ rw quiet\\n" "$PARTUUID" > /boot/loader/entries/arch.conf

useradd -m -G wheel,seat -s /bin/bash tester
echo "tester ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/99-lab-tester
chmod 440 /etc/sudoers.d/99-lab-tester
mkdir -p /home/tester/.ssh
echo "{ssh_pub}" > /home/tester/.ssh/authorized_keys
chmod 700 /home/tester/.ssh
chmod 600 /home/tester/.ssh/authorized_keys
chown -R tester:tester /home/tester/.ssh

systemctl enable NetworkManager sshd qemu-guest-agent seatd
"""
        b64 = base64.b64encode(chroot_script.encode()).decode()
        send_cmd(
            fd,
            f"echo '{b64}' | base64 -d > /mnt/root/setup.sh && chmod +x /mnt/root/setup.sh && arch-chroot /mnt /root/setup.sh && rm -f /mnt/root/setup.sh",
            "CHROOT",
            timeout=300,
        )
        send_cmd(fd, "umount -R /mnt && poweroff", "POWEROFF", timeout=60)
        return 0
    finally:
        os.close(fd)


if __name__ == "__main__":
    sys.exit(main())
