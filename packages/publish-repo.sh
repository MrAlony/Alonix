#!/usr/bin/env bash
set -euo pipefail

# Atomic multi-channel package publisher for Alonix (dev -> candidate -> stable).
# Stages a complete generation, signs & verifies it, then atomically swaps `current`.
# Retains previous generations and a shared immutable `pool/` so in-flight clients never 404.

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
REPO_ROOT="${ALONIX_REPO_ROOT:-/var/lib/libvirt/images/alonix-lab/channels}"
POOL_DIR="${REPO_ROOT}/pool"
GPG_DIR="${ALONIX_LAB_GPG_DIR:-/var/lib/libvirt/images/alonix-lab/gnupg}"
CARGO_CACHE="${ALONIX_CARGO_CACHE:-/var/lib/libvirt/images/alonix-lab/cargo-target}"

mkdir -p "$POOL_DIR" "$GPG_DIR" "$CARGO_CACHE"
chmod 700 "$GPG_DIR"
export GNUPGHOME="$GPG_DIR"

ensure_gpg_key() {
  if ! gpg --list-secret-keys "alonix-lab@alonix.local" >/dev/null 2>&1; then
    gpg --batch --passphrase '' --quick-generate-key "Alonix Lab Signing Key <alonix-lab@alonix.local>" ed25519 sign 1y
  fi
  gpg --list-secret-keys --with-colons "alonix-lab@alonix.local" | awk -F: '/^fpr:/ {print $10; exit}'
}

stage_and_promote_dir() {
  local channel="$1"
  local pkg_file="$2"
  local sig_file="$3"
  local pkgver="$4"
  local pkgrel="$5"
  local git_rev="$6"
  local key_fpr="$7"

  local chan_dir="${REPO_ROOT}/${channel}"
  local gen_id
  gen_id="$(date -u +%Y%m%dT%H%M%SZ)-${pkgver}-${pkgrel}"
  local stage_dir="${chan_dir}/generations/${gen_id}"
  mkdir -p "$stage_dir"

  # 1. Copy immutable artifacts into pool/ first
  cp -n "$pkg_file" "${POOL_DIR}/" 2>/dev/null || true
  cp -n "$sig_file" "${POOL_DIR}/" 2>/dev/null || true
  gpg --armor --export "$key_fpr" > "${chan_dir}/alonix-lab.asc"
  cp -f "${chan_dir}/alonix-lab.asc" "${stage_dir}/alonix-lab.asc"

  local base_pkg
  base_pkg="$(basename "$pkg_file")"
  ln -f "${POOL_DIR}/${base_pkg}" "${stage_dir}/${base_pkg}" 2>/dev/null || cp -f "${POOL_DIR}/${base_pkg}" "${stage_dir}/${base_pkg}"
  ln -f "${POOL_DIR}/${base_pkg}.sig" "${stage_dir}/${base_pkg}.sig" 2>/dev/null || cp -f "${POOL_DIR}/${base_pkg}.sig" "${stage_dir}/${base_pkg}.sig"

  # 2. Build & sign repo DB inside staging directory
  repo-add --sign --key "$key_fpr" "${stage_dir}/alonix-lab.db.tar.zst" "${stage_dir}/${base_pkg}" >/dev/null

  # Optional failure injection before atomic swap (proves previous generation stays intact)
  if [[ "${ALONIX_SIMULATE_PUBLISH_FAIL:-0}" == "1" ]]; then
    echo "Simulated publication failure in staging (${stage_dir}); aborting before atomic swap!" >&2
    rm -rf "$stage_dir"
    return 1
  fi

  # 3. Verify staged signatures before exposing
  gpg --verify "${stage_dir}/${base_pkg}.sig" "${stage_dir}/${base_pkg}" >/dev/null 2>&1
  gpg --verify "${stage_dir}/alonix-lab.db.tar.zst.sig" "${stage_dir}/alonix-lab.db.tar.zst" >/dev/null 2>&1

  local sha256
  sha256="$(sha256sum "${stage_dir}/${base_pkg}" | awk '{print $1}')"
  cat > "${stage_dir}/manifest.json" <<JSON
{
  "channel": "${channel}",
  "pkgver": "${pkgver}",
  "pkgrel": "${pkgrel}",
  "git_revision": "${git_rev}",
  "package": "${base_pkg}",
  "sha256": "${sha256}",
  "generation": "${gen_id}",
  "published_utc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
JSON

  # 4. Atomic symlink swap (previous generations remain untouched)
  ln -sfn "generations/${gen_id}" "${chan_dir}/current.tmp"
  mv -Tf "${chan_dir}/current.tmp" "${chan_dir}/current"
  echo "Published ${channel} -> ${gen_id} (sha256=${sha256:0:12}...)"
}

cmd="${1:-}"
case "$cmd" in
  publish)
    channel="${2:-dev}"
    pkgver="${3:-0.5.0}"
    pkgrel="${4:-1}"
    key_fpr="$(ensure_gpg_key)"
    git_rev="$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"

    build_tmp="$(mktemp -d)"
    trap 'rm -rf "$build_tmp"' EXIT
    cp "${ROOT_DIR}/packages/alonix-core/PKGBUILD" "${build_tmp}/PKGBUILD"
    sed -i "s/^pkgver=.*/pkgver=${pkgver}/; s/^pkgrel=.*/pkgrel=${pkgrel}/" "${build_tmp}/PKGBUILD"

    (
      cd "$build_tmp"
      PKGDEST="$build_tmp" \
      ALONIX_SRC_DIR="$ROOT_DIR" \
      ALONIX_CHANNEL="$channel" \
      ALONIX_GIT_REV="$git_rev" \
      ALONIX_UI_TARGET_DIR="${CARGO_CACHE}/ui" \
      ALONIX_CLI_TARGET_DIR="${CARGO_CACHE}/cli" \
      makepkg -f -d --noconfirm
    )

    pkg_file="$(ls "${build_tmp}"/alonix-core-*.pkg.tar.zst | head -n1)"
    gpg --batch --yes --detach-sign --local-user "$key_fpr" --output "${pkg_file}.sig" "$pkg_file"
    stage_and_promote_dir "$channel" "$pkg_file" "${pkg_file}.sig" "$pkgver" "$pkgrel" "$git_rev" "$key_fpr"
    ;;

  promote)
    from_chan="${2:?usage: publish-repo.sh promote <from> <to>}"
    to_chan="${3:?usage: publish-repo.sh promote <from> <to>}"
    key_fpr="$(ensure_gpg_key)"
    manifest="${REPO_ROOT}/${from_chan}/current/manifest.json"
    if [[ ! -f "$manifest" ]]; then
      echo "No active generation in channel '${from_chan}'" >&2
      exit 1
    fi
    pkg_name="$(python3 -c "import json; print(json.load(open('$manifest'))['package'])")"
    pkgver="$(python3 -c "import json; print(json.load(open('$manifest'))['pkgver'])")"
    pkgrel="$(python3 -c "import json; print(json.load(open('$manifest'))['pkgrel'])")"
    git_rev="$(python3 -c "import json; print(json.load(open('$manifest'))['git_revision'])")"
    pkg_file="${POOL_DIR}/${pkg_name}"
    sig_file="${POOL_DIR}/${pkg_name}.sig"
    stage_and_promote_dir "$to_chan" "$pkg_file" "$sig_file" "$pkgver" "$pkgrel" "$git_rev" "$key_fpr"
    ;;

  *)
    echo "usage: $0 {publish <dev|candidate|stable> <ver> <rel> | promote <from> <to>}" >&2
    exit 1
    ;;
esac
