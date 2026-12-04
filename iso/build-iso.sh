#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

# Builds a completely self-contained, offline-capable Alonix bootable ISO
# inside a disposable QEMU/KVM builder VM (keeps the physical host untouched).
# Output: ${ALONIX_ISO_OUT_DIR}/alonix-${VER}-x86_64.iso + .sha256

VER="${1:-0.8.0-1}"
ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
OUT_DIR="${ALONIX_ISO_OUT_DIR:-${LAB_DIR}/iso}"
BASE_DISK="${LAB_DIR}/alonix-lab-base.qcow2"
BASE_NVRAM="${LAB_DIR}/alonix-lab-base-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
CHANNEL="${ALONIX_ISO_CHANNEL:-stable}"
STABLE_REPO="${LAB_DIR}/channels/${CHANNEL}/current"
KEYRING="${LAB_DIR}/alonix-trusted.gpg"
GPG_DIR="${LAB_DIR}/gnupg"

DOM="alonix-iso-builder"
DISK="${LAB_DIR}/${DOM}.qcow2"
NVRAM="${LAB_DIR}/${DOM}-VARS.fd"

mkdir -p "$OUT_DIR"

cleanup() {
  kill "${HTTP_PID:-}" >/dev/null 2>&1 || true
  if virsh dominfo "$DOM" >/dev/null 2>&1; then
    virsh destroy "$DOM" >/dev/null 2>&1 || true
    virsh undefine "$DOM" --nvram >/dev/null 2>&1 || virsh undefine "$DOM" >/dev/null 2>&1 || true
  fi
  rm -f "$DISK" "$NVRAM"
}
trap cleanup EXIT

cleanup
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$DISK"
qemu-img resize "$DISK" 35G
cp "$BASE_NVRAM" "$NVRAM"
chmod 644 "$NVRAM"

nohup /usr/bin/python3 -m http.server 18098 --bind 192.168.122.1 --directory "$STABLE_REPO" >/tmp/alonix-iso-http.log 2>&1 &
HTTP_PID=$!
sleep 1
curl -fsSI http://192.168.122.1:18098/alonix-lab.db >/dev/null

virt-install \
  --name "$DOM" \
  --memory 4096 --vcpus 4 --cpu host-passthrough --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$NVRAM" \
  --disk path="$DISK",format=qcow2,bus=virtio \
  --import --osinfo archlinux --network network=default,model=virtio \
  --graphics none --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 --noautoconsole

for _ in $(seq 1 60); do
  IP="$(virsh domifaddr "$DOM" --source agent 2>/dev/null | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}' || true)"
  [[ -n "${IP:-}" ]] && break
  sleep 2
done
for _ in $(seq 1 40); do
  ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "tester@${IP}" true 2>/dev/null && break
  sleep 2
done

# Locate exact active signed alonix-core package + sig from stable/current/manifest.json
PKG_NAME="$(python3 -c "import json; print(json.load(open('${STABLE_REPO}/manifest.json'))['package'])")"
PKG_PATH="$(ls "${STABLE_REPO}"/*"${PKG_NAME}" "${STABLE_REPO}/${PKG_NAME}" 2>/dev/null | head -n1)"
SIG_PATH="${PKG_PATH}.sig"
scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "${ROOT_DIR}/installer/alonix-install" \
  "${ROOT_DIR}/LICENSE" "${ROOT_DIR}/NOTICE" \
  "$KEYRING" "$PKG_PATH" "$SIG_PATH" "tester@${IP}:/tmp/"

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}" "bash -s" <<EOF
set -euo pipefail
sudo growpart /dev/vda 2 || true
sudo btrfs filesystem resize max / || sudo resize2fs /dev/vda2 || true
sudo pacman -Sy --noconfirm --needed archiso squashfs-tools

WORK=/var/tmp/alonix-iso-work
PROFILE=/var/tmp/alonix-iso-profile
REPO=/var/tmp/alonix-offline-repo
sudo rm -rf "\$WORK" "\$PROFILE" "\$REPO" /var/tmp/alonix-out
sudo mkdir -p "\$REPO" /var/tmp/alonix-out

# Configure temporary repo to download all Arch + alonix-core + transitive deps into \$REPO
sudo pacman-key --add /tmp/alonix-trusted.gpg
FPR=\$(gpg --show-keys --with-colons /tmp/alonix-trusted.gpg | awk -F: '/^fpr:/{print \$10; exit}')
sudo pacman-key --lsign-key "\$FPR"
if ! grep -q '^\[alonix-lab\]' /etc/pacman.conf; then
  printf '\n[alonix-lab]\nSigLevel = Required DatabaseRequired\nServer = http://192.168.122.1:18098\n' | sudo tee -a /etc/pacman.conf >/dev/null
else
  sudo sed -i 's|Server = .*|Server = http://192.168.122.1:18098|' /etc/pacman.conf
fi
sudo pacman -Syy

# Resolve & download all target packages + alonix-core + transitive deps into \$REPO
TARGET_PKGS=(
  base linux linux-firmware wireless-regdb sof-firmware
  btrfs-progs efibootmgr git sudo openssh
  qemu-guest-agent networkmanager wpa_supplicant bluez bluez-utils
  hyprland kitty rofi waybar pipewire wireplumber mesa seatd polkit gtk3
  hyprpolkitagent xdg-desktop-portal-hyprland mako awww matugen thunar mousepad firefox
  papirus-icon-theme ttf-jetbrains-mono-nerd ttf-atkinson-hyperlegible ttf-dejavu otf-font-awesome noto-fonts noto-fonts-emoji
  brightnessctl pamixer playerctl jq socat grim slurp wl-clipboard cliphist expac fzf
  python-gobject python-rich alonix-core
)
sudo mkdir -p /var/tmp/empty_db
sudo pacman -Syw --noconfirm --cachedir "\$REPO" --dbpath /var/tmp/empty_db "\${TARGET_PKGS[@]}"
sudo cp -f /tmp/*alonix-core-*.pkg.tar.zst "\$REPO/"
sudo cp -f /tmp/*alonix-core-*.pkg.tar.zst.sig "\$REPO/"
sudo repo-add "\${REPO}/alonix-offline.db.tar.zst" "\${REPO}"/*.pkg.tar.zst >/dev/null
(cd "\$REPO" && sudo bash -c 'sha256sum *.pkg.tar.zst alonix-offline.db.tar.zst > SHA256SUMS')
sudo cp "\${REPO}/SHA256SUMS" /tmp/alonix-offline-SHA256SUMS
sudo chown tester:tester /tmp/alonix-offline-SHA256SUMS

# Prepare archiso releng-derived profile with zero secrets/backups
sudo cp -r /usr/share/archiso/configs/releng "\$PROFILE"
sudo tee -a "\${PROFILE}/packages.x86_64" >/dev/null <<PKGS
btrfs-progs
dosfstools
parted
gptfdisk
efibootmgr
arch-install-scripts
python
python-gobject
gtk3
hyprland
kitty
mesa
seatd
polkit
networkmanager
xorg-xwayland
ttf-atkinson-hyperlegible
ttf-jetbrains-mono-nerd
ttf-dejavu
git
ntfs-3g
rsync
sqlite
qemu-guest-agent
PKGS

sudo sed -i 's|^iso_name=.*|iso_name="alonix"|' "\${PROFILE}/profiledef.sh"
sudo sed -i 's|^iso_label=.*|iso_label="ALONIX_LIVE"|' "\${PROFILE}/profiledef.sh"
sudo sed -i 's|^iso_publisher=.*|iso_publisher="Alonix Linux"|' "\${PROFILE}/profiledef.sh"
sudo sed -i 's|^iso_application=.*|iso_application="Alonix Linux Offline Installer"|' "\${PROFILE}/profiledef.sh"
sudo sed -i 's|^iso_version=.*|iso_version="${VER}"|' "\${PROFILE}/profiledef.sh"
sudo sed -i 's|^file_permissions=(|file_permissions=(\n  ["/usr/local/bin/alonix-install"]="0:0:755"\n  ["/usr/bin/alonix"]="0:0:755"\n  ["/usr/bin/alonix-installer-ui"]="0:0:755"|' "\${PROFILE}/profiledef.sh"

# Embed offline repo, Rust backend + graphical installer, public keyring, and licenses into airootfs
sudo mkdir -p "\${PROFILE}/airootfs/opt/alonix/repo" \
  "\${PROFILE}/airootfs/usr/share/alonix/keyrings" \
  "\${PROFILE}/airootfs/usr/share/licenses/alonix" \
  "\${PROFILE}/airootfs/usr/local/bin" \
  "\${PROFILE}/airootfs/usr/bin" \
  "\${PROFILE}/airootfs/root/.config/hypr" \
  "\${PROFILE}/airootfs/etc/systemd/system/getty@tty1.service.d"

sudo cp -a "\${REPO}/." "\${PROFILE}/airootfs/opt/alonix/repo/"
sudo cp /tmp/alonix-install "\${PROFILE}/airootfs/usr/local/bin/alonix-install"
sudo chmod 755 "\${PROFILE}/airootfs/usr/local/bin/alonix-install"
sudo tar --zstd -xf /tmp/*alonix-core-*.pkg.tar.zst -C "\${PROFILE}/airootfs" usr/bin/alonix usr/bin/alonix-installer-ui
sudo chmod 755 "\${PROFILE}/airootfs/usr/bin/alonix" "\${PROFILE}/airootfs/usr/bin/alonix-installer-ui"
sudo cp /tmp/alonix-trusted.gpg "\${PROFILE}/airootfs/usr/share/alonix/keyrings/alonix.gpg"
sudo cp /tmp/LICENSE /tmp/NOTICE "\${PROFILE}/airootfs/usr/share/licenses/alonix/"

sudo tee "\${PROFILE}/airootfs/root/.config/hypr/hyprland.conf" >/dev/null <<'HYPR'
monitor = ,preferred,auto,1
misc {
  disable_hyprland_logo = true
  disable_splash_rendering = true
}
exec-once = /usr/bin/alonix-installer-ui --offline-repo /opt/alonix/repo --keyring /usr/share/alonix/keyrings/alonix.gpg
HYPR

# Auto-start graphical Hyprland installer on TTY1 (with clean text recovery fallback if graphics fail)
sudo tee "\${PROFILE}/airootfs/root/.zlogin" >/dev/null <<'ZLOGIN'
if [[ "\$(tty)" == "/dev/tty1" ]] && [[ -z "\${ALONIX_NO_AUTO:-}" ]]; then
  export WLR_NO_HARDWARE_CURSORS=1
  if command -v start-hyprland >/dev/null 2>&1; then
    dbus-run-session start-hyprland || exec /usr/bin/python3 /usr/local/bin/alonix-install --guided --offline-repo /opt/alonix/repo --keyring /usr/share/alonix/keyrings/alonix.gpg
  elif command -v Hyprland >/dev/null 2>&1; then
    dbus-run-session Hyprland || exec /usr/bin/python3 /usr/local/bin/alonix-install --guided --offline-repo /opt/alonix/repo --keyring /usr/share/alonix/keyrings/alonix.gpg
  else
    exec /usr/bin/python3 /usr/local/bin/alonix-install --guided --offline-repo /opt/alonix/repo --keyring /usr/share/alonix/keyrings/alonix.gpg
  fi
fi
ZLOGIN
EOF

# Sign the full offline repo manifest SHA256SUMS with the trusted Alonix release key
TMP_SIG_DIR="$(mktemp -d)"
scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}:/tmp/alonix-offline-SHA256SUMS" "${TMP_SIG_DIR}/SHA256SUMS"
gpg --homedir "$GPG_DIR" --batch --yes --detach-sign -o "${TMP_SIG_DIR}/SHA256SUMS.sig" "${TMP_SIG_DIR}/SHA256SUMS"
scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "${TMP_SIG_DIR}/SHA256SUMS.sig" "tester@${IP}:/tmp/alonix-offline-SHA256SUMS.sig"
rm -rf "$TMP_SIG_DIR"

ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}" "bash -s" <<EOF
set -euo pipefail
WORK=/var/tmp/alonix-iso-work
PROFILE=/var/tmp/alonix-iso-profile
sudo cp /tmp/alonix-offline-SHA256SUMS.sig "\${PROFILE}/airootfs/opt/alonix/repo/SHA256SUMS.sig"
sudo mkarchiso -v -w "\$WORK" -o /var/tmp/alonix-out "\$PROFILE"
ls -lh /var/tmp/alonix-out/*.iso
EOF

ISO_REMOTE="$(ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}" "ls /var/tmp/alonix-out/*.iso | head -n1")"
ISO_LOCAL="${OUT_DIR}/alonix-${VER}-x86_64.iso"
rm -f "$ISO_LOCAL" "${ISO_LOCAL}.sha256"
scp -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "tester@${IP}:${ISO_REMOTE}" "$ISO_LOCAL"
(cd "$OUT_DIR" && sha256sum "$(basename "$ISO_LOCAL")" > "$(basename "$ISO_LOCAL").sha256")
ls -lh "$ISO_LOCAL" "${ISO_LOCAL}.sha256"
cat "${ISO_LOCAL}.sha256"
