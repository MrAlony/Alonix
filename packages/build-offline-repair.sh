#!/usr/bin/env bash
set -euo pipefail

# Builds a signed offline repair bundle for an existing Alonix 0.8.1-1 installation
# that lacks Wi-Fi/Bluetooth/GPU firmware, Atkinson/DejaVu/FontAwesome fonts, and
# the public [alonix-lab] release endpoint.

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
OUT_DIR="${1:-${LAB_DIR}/repair-0.8.2-1}"
STABLE_REPO="${LAB_DIR}/channels/stable/current"
KEYRING="${LAB_DIR}/alonix-trusted.gpg"
GPG_DIR="${LAB_DIR}/gnupg"

mkdir -p "$OUT_DIR"

PKG_NAME="$(python3 -c "import json; print(json.load(open('${STABLE_REPO}/manifest.json'))['package'])")"
PKG_PATH="$(ls "${STABLE_REPO}"/*"${PKG_NAME}" "${STABLE_REPO}/${PKG_NAME}" 2>/dev/null | head -n1)"
cp -f "$PKG_PATH" "${PKG_PATH}.sig" "$KEYRING" "$OUT_DIR/"

REPAIR_PKGS=(
  linux-firmware wireless-regdb sof-firmware
  bluez bluez-utils networkmanager wpa_supplicant gtk3
  ttf-atkinson-hyperlegible ttf-dejavu otf-font-awesome noto-fonts noto-fonts-emoji
)

TMP_DB="$(mktemp -d)"
mkdir -p "${TMP_DB}/sync" "${TMP_DB}/local"
chmod 777 "$TMP_DB" "${TMP_DB}/sync" "${TMP_DB}/local"
trap 'echo 1234 | sudo -S rm -rf "$TMP_DB" 2>/dev/null || true' EXIT
echo 1234 | sudo -S pacman -Syw --noconfirm --cachedir "$OUT_DIR" --dbpath "$TMP_DB" "${REPAIR_PKGS[@]}"
sudo chown -R "$(id -u):$(id -g)" "$OUT_DIR"
repo-add "${OUT_DIR}/alonix-repair.db.tar.zst" "${OUT_DIR}"/*.pkg.tar.zst >/dev/null
(cd "$OUT_DIR" && sha256sum *.pkg.tar.zst alonix-repair.db.tar.zst > SHA256SUMS)
gpg --homedir "$GPG_DIR" --batch --yes --detach-sign -o "${OUT_DIR}/SHA256SUMS.sig" "${OUT_DIR}/SHA256SUMS"
echo "Built signed offline repair bundle at: ${OUT_DIR}"
ls -lh "${OUT_DIR}/SHA256SUMS" "${OUT_DIR}/SHA256SUMS.sig"
