#!/usr/bin/env bash
set -euo pipefail

# Applies a signed offline repair bundle to an existing Alonix installation
# without reinstalling, repartitioning, or touching user accounts/data.

ROOT_PART="${1:?usage: $0 <root_part> <esp_part> <bundle_dir>}"
ESP_PART="${2:?usage: $0 <root_part> <esp_part> <bundle_dir>}"
BUNDLE_DIR="${3:?usage: $0 <root_part> <esp_part> <bundle_dir>}"
ONLINE_URL="${4:-https://mralony.github.io/Alonix/repo/stable/current}"

MNT="/mnt/alonix_repair"
if mountpoint -q "$MNT" 2>/dev/null; then
  echo "SAFETY STOP: $MNT is already mounted!" >&2
  exit 1
fi

TMP_GPG="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_GPG"
  umount -R "$MNT" 2>/dev/null || true
  rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

chmod 700 "$TMP_GPG"
GNUPGHOME="$TMP_GPG" gpg --batch --import "${BUNDLE_DIR}/alonix-trusted.gpg" >/dev/null 2>&1
GNUPGHOME="$TMP_GPG" gpg --batch --verify "${BUNDLE_DIR}/SHA256SUMS.sig" "${BUNDLE_DIR}/SHA256SUMS" >/dev/null 2>&1
(cd "$BUNDLE_DIR" && sha256sum -c --strict SHA256SUMS >/dev/null)
for pkg in "${BUNDLE_DIR}"/*alonix-core-*.pkg.tar.zst; do
  GNUPGHOME="$TMP_GPG" gpg --batch --verify "${pkg}.sig" "$pkg" >/dev/null 2>&1
done
echo "Verified signed offline repair bundle."

mkdir -p "$MNT"
mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_PART" "$MNT"
mount "$ESP_PART" "${MNT}/efi"

mkdir -p "${MNT}/var/cache/pacman/pkg"
OFF_CONF="$(mktemp)"
cat > "$OFF_CONF" <<CONF
[options]
Architecture = auto
SigLevel = Never
[alonix-repair]
SigLevel = Never
Server = file://${BUNDLE_DIR}
CONF

pacman --root "$MNT" --cachedir "${MNT}/var/cache/pacman/pkg" --config "$OFF_CONF" -Syyu --noconfirm \
  alonix-core linux-firmware wireless-regdb sof-firmware bluez bluez-utils \
  ttf-atkinson-hyperlegible ttf-dejavu otf-font-awesome noto-fonts noto-fonts-emoji gtk3
rm -f "$OFF_CONF"

# Configure public signed [alonix-lab] endpoint and remove repo-pending
rm -f "${MNT}/etc/alonix/repo-pending"
python3 - "${MNT}/etc/pacman.conf" "$ONLINE_URL" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1])
url = sys.argv[2]
txt = re.sub(r"\n?\[alonix-lab\]\n(?:[^\[]*\n)*", "\n", p.read_text(encoding="utf-8"))
txt += f"\n[alonix-lab]\nSigLevel = Required DatabaseRequired\nServer = {url}\n"
p.write_text(txt, encoding="utf-8")
PY

arch-chroot "$MNT" systemctl enable bluetooth
arch-chroot "$MNT" alonix-esp-sync
echo "REPAIR_APPLIED_SUCCESSFULLY"
