#!/usr/bin/env bash
set -euo pipefail

# Applies a signed offline repair bundle to an offline Alonix installation
# without reinstalling, repartitioning, or touching user accounts/data.
# Trust is anchored in an independent --trusted-keyring (never from inside the bundle).

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
ROOT_PART="${1:?usage: $0 <root_part> <esp_part> <bundle_dir> [trusted_keyring] [online_url]}"
ESP_PART="${2:?usage: $0 <root_part> <esp_part> <bundle_dir> [trusted_keyring] [online_url]}"
BUNDLE_DIR="${3:?usage: $0 <root_part> <esp_part> <bundle_dir> [trusted_keyring] [online_url]}"
TRUSTED_KEYRING="${4:-${ROOT_DIR}/packages/alonix-core/alonix-trusted.gpg}"
ONLINE_URL="${5:-https://mralony.github.io/Alonix/repo/stable/current}"

if [[ ! -f "$TRUSTED_KEYRING" ]]; then
  echo "SAFETY STOP: independent trusted keyring not found at $TRUSTED_KEYRING" >&2
  exit 1
fi
if [[ ! -b "$ROOT_PART" ]] || [[ ! -b "$ESP_PART" ]]; then
  echo "SAFETY STOP: root ($ROOT_PART) and ESP ($ESP_PART) must be valid block devices." >&2
  exit 1
fi
if [[ -n "$(findmnt -n -S "$ROOT_PART" 2>/dev/null || true)" ]] || [[ -n "$(findmnt -n -S "$ESP_PART" 2>/dev/null || true)" ]]; then
  echo "SAFETY STOP: refusing to repair a currently mounted/running partition ($ROOT_PART or $ESP_PART)." >&2
  exit 1
fi

MNT="/mnt/alonix_repair"
if mountpoint -q "$MNT" 2>/dev/null; then
  echo "SAFETY STOP: $MNT is already mounted!" >&2
  exit 1
fi

TMP_GPG="$(mktemp -d)"
OFF_CONF=""
cleanup() {
  rm -rf "$TMP_GPG" "$OFF_CONF"
  umount -R "$MNT" 2>/dev/null || true
  rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

# 1. Authenticate bundle strictly against independent trusted keyring BEFORE any mount/write
chmod 700 "$TMP_GPG"
GNUPGHOME="$TMP_GPG" gpg --batch --import "$TRUSTED_KEYRING" >/dev/null 2>&1
GNUPGHOME="$TMP_GPG" gpg --batch --verify "${BUNDLE_DIR}/SHA256SUMS.sig" "${BUNDLE_DIR}/SHA256SUMS" >/dev/null 2>&1
(cd "$BUNDLE_DIR" && sha256sum -c --strict SHA256SUMS >/dev/null)
for pkg in "${BUNDLE_DIR}"/*alonix-core-*.pkg.tar.zst; do
  GNUPGHOME="$TMP_GPG" gpg --batch --verify "${pkg}.sig" "$pkg" >/dev/null 2>&1
done
echo "Verified signed offline repair bundle against independent keyring: $TRUSTED_KEYRING"

# 2. Read-only inspection: verify Alonix root & match /efi UUID in fstab to supplied ESP
mkdir -p "$MNT"
mount -o ro,subvol=@ "$ROOT_PART" "$MNT"
if ! pacman --root "$MNT" -Q alonix-core >/dev/null 2>&1; then
  echo "SAFETY STOP: $ROOT_PART does not contain an installed alonix-core system." >&2
  exit 1
fi
ACTUAL_ESP_UUID="$(blkid -s UUID -o value "$ESP_PART" | tr '[:upper:]' '[:lower:]')"
FSTAB_EFI_SPEC="$(awk '$2 == "/efi" && $1 !~ /^#/ {print $1; exit}' "${MNT}/etc/fstab")"
EXPECTED_ESP_UUID=""
if [[ "$FSTAB_EFI_SPEC" == UUID=* ]]; then
  EXPECTED_ESP_UUID="$(echo "${FSTAB_EFI_SPEC#UUID=}" | tr '[:upper:]' '[:lower:]')"
elif [[ -f "${MNT}/etc/alonix-esp-uuid" ]]; then
  EXPECTED_ESP_UUID="$(tr -d '[:space:]' < "${MNT}/etc/alonix-esp-uuid" | tr '[:upper:]' '[:lower:]')"
fi
if [[ -z "$EXPECTED_ESP_UUID" ]] || [[ "$ACTUAL_ESP_UUID" != "$EXPECTED_ESP_UUID" ]]; then
  echo "SAFETY STOP: ESP mismatch! $ESP_PART UUID=$ACTUAL_ESP_UUID != target /efi UUID=$EXPECTED_ESP_UUID" >&2
  exit 1
fi
umount "$MNT"
echo "Verified target Alonix root ($ROOT_PART) matches ESP ($ESP_PART, UUID=$ACTUAL_ESP_UUID)."

# 3. Mount root (@), @home, verified ESP, and chroot API filesystems read-write
mount -o noatime,compress=zstd:1,subvol=@ "$ROOT_PART" "$MNT"
mkdir -p "${MNT}/home" "${MNT}/efi" "${MNT}/var/cache/pacman/pkg" "${MNT}/proc" "${MNT}/sys" "${MNT}/dev" "${MNT}/run"
mount -o noatime,compress=zstd:1,subvol=@home "$ROOT_PART" "${MNT}/home"
mount "$ESP_PART" "${MNT}/efi"
mount -t proc proc "${MNT}/proc"
mount -t sysfs sysfs "${MNT}/sys"
mount --rbind /dev "${MNT}/dev"
mount --make-rslave "${MNT}/dev"
mount -t tmpfs tmpfs "${MNT}/run"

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

# 4. Configure public signed [alonix-lab] endpoint and remove repo-pending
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

# 5. Sync existing @home user accounts while preserving My Alonix personal overrides
while IFS=: read -r uname _ uid _ _ uhome _; do
  if [[ "$uid" -ge 1000 ]] && [[ "$uid" -lt 65000 ]] && [[ -d "${MNT}${uhome}/.config/alonix/my-alonix" ]]; then
    arch-chroot "$MNT" su - "$uname" -c "alonix sync-system" || true
  fi
done < "${MNT}/etc/passwd"

echo "REPAIR_APPLIED_SUCCESSFULLY"
