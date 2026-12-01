#!/usr/bin/env bash
set -euo pipefail

# Build signed Alonix packages into a local lab pacman repository.
# Uses a disposable lab GPG key (never production signing keys).
ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
REPO_DIR="${ALONIX_LAB_REPO_DIR:-/var/lib/libvirt/images/alonix-lab/repo}"
GPG_DIR="${ALONIX_LAB_GPG_DIR:-/var/lib/libvirt/images/alonix-lab/gnupg}"
PKGVER="${1:-0.1.0}"
PKGREL="${2:-1}"

mkdir -p "$REPO_DIR" "$GPG_DIR"
chmod 700 "$GPG_DIR"

export GNUPGHOME="$GPG_DIR"
if ! gpg --list-secret-keys "alonix-lab@alonix.local" >/dev/null 2>&1; then
  gpg --batch --passphrase '' --quick-generate-key "Alonix Lab Signing Key <alonix-lab@alonix.local>" ed25519 sign 1y
fi

KEY_FPR="$(gpg --list-secret-keys --with-colons "alonix-lab@alonix.local" | awk -F: '/^fpr:/ {print $10; exit}')"
gpg --armor --export "$KEY_FPR" > "${REPO_DIR}/alonix-lab.asc"

BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT

cp "${ROOT_DIR}/packages/alonix-core/PKGBUILD" "${BUILD_TMP}/PKGBUILD"
sed -i "s/^pkgver=.*/pkgver=${PKGVER}/; s/^pkgrel=.*/pkgrel=${PKGREL}/" "${BUILD_TMP}/PKGBUILD"

(
  cd "$BUILD_TMP"
  PKGDEST="$BUILD_TMP" ALONIX_SRC_DIR="$ROOT_DIR" makepkg -f -d --noconfirm
)

# Upload/copy package files FIRST, sign them, and update the signed repo database LAST
rm -f "${REPO_DIR}"/*.pkg.tar.zst "${REPO_DIR}"/*.pkg.tar.zst.sig "${REPO_DIR}"/alonix-lab.db* "${REPO_DIR}"/alonix-lab.files*
for pkg in "${BUILD_TMP}"/*.pkg.tar.zst; do
  gpg --batch --yes --detach-sign --local-user "$KEY_FPR" --output "${pkg}.sig" "$pkg"
  cp -f "$pkg" "${pkg}.sig" "${REPO_DIR}/"
done

repo-add --sign --key "$KEY_FPR" "${REPO_DIR}/alonix-lab.db.tar.zst" "${REPO_DIR}"/*.pkg.tar.zst
echo "Published signed alonix-lab repo (${PKGVER}-${PKGREL}) at ${REPO_DIR} (key ${KEY_FPR})"
