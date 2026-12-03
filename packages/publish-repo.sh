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
  gen_id="$(date -u +%Y%m%dT%H%M%SZ)-${pkgver}-${pkgrel}-$$"
  local stage_dir="${chan_dir}/generations/${gen_id}"
  mkdir -p "$stage_dir"

  local base_pkg sha256 pool_pkg pool_sig
  base_pkg="$(basename "$pkg_file")"
  sha256="$(sha256sum "$pkg_file" | awk '{print $1}')"
  pool_pkg="${POOL_DIR}/${sha256:0:12}-${base_pkg}"
  pool_sig="${pool_pkg}.sig"

  exec 9>"${REPO_ROOT}/.publish.lock"
  flock -x 9

  # 1. Copy immutable content-addressed artifacts into pool/ first
  cp -n "$pkg_file" "$pool_pkg" 2>/dev/null || true
  cp -n "$sig_file" "$pool_sig" 2>/dev/null || true
  gpg --armor --export "$key_fpr" > "${chan_dir}/alonix-lab.asc"
  cp -f "${chan_dir}/alonix-lab.asc" "${stage_dir}/alonix-lab.asc"

  ln -f "$pool_pkg" "${stage_dir}/${base_pkg}" 2>/dev/null || cp -f "$pool_pkg" "${stage_dir}/${base_pkg}"
  ln -f "$pool_sig" "${stage_dir}/${base_pkg}.sig" 2>/dev/null || cp -f "$pool_sig" "${stage_dir}/${base_pkg}.sig"

  # Retain previous generation's package+sig inside stage_dir (outside the new DB)
  # so in-flight clients that cached the prior DB still fetch from .../current/ without 404.
  if [[ -L "${chan_dir}/current" ]] && [[ -d "${chan_dir}/current" ]]; then
    for prev_pkg in "${chan_dir}/current"/*.pkg.tar.zst; do
      [[ -f "$prev_pkg" ]] || continue
      local prev_base
      prev_base="$(basename "$prev_pkg")"
      if [[ "$prev_base" != "$base_pkg" ]]; then
        ln -f "$prev_pkg" "${stage_dir}/${prev_base}" 2>/dev/null || cp -f "$prev_pkg" "${stage_dir}/${prev_base}"
        if [[ -f "${prev_pkg}.sig" ]]; then
          ln -f "${prev_pkg}.sig" "${stage_dir}/${prev_base}.sig" 2>/dev/null || cp -f "${prev_pkg}.sig" "${stage_dir}/${prev_base}.sig"
        fi
      fi
    done
  fi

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
    pkg_sha="$(python3 -c "import json; print(json.load(open('$manifest'))['sha256'])")"
    pkgver="$(python3 -c "import json; print(json.load(open('$manifest'))['pkgver'])")"
    pkgrel="$(python3 -c "import json; print(json.load(open('$manifest'))['pkgrel'])")"
    git_rev="$(python3 -c "import json; print(json.load(open('$manifest'))['git_revision'])")"
    pkg_file="${POOL_DIR}/${pkg_sha:0:12}-${pkg_name}"
    if [[ ! -f "$pkg_file" ]]; then
      pkg_file="${POOL_DIR}/${pkg_name}"
    fi
    sig_file="${pkg_file}.sig"
    stage_and_promote_dir "$to_chan" "$pkg_file" "$sig_file" "$pkgver" "$pkgrel" "$git_rev" "$key_fpr"
    ;;

  clean-release)
    channel="${2:-candidate}"
    pkgver="${3:-0.6.0}"
    pkgrel="${4:-1}"
    key_fpr="$(ensure_gpg_key)"
    git_rev="$(git -C "$ROOT_DIR" rev-parse --short HEAD)"
    build_tmp="$(mktemp -d)"
    trap 'rm -rf "$build_tmp"' EXIT
    mkdir -p "${build_tmp}/src" "${build_tmp}/target-ui" "${build_tmp}/target-cli"
    git -C "$ROOT_DIR" archive HEAD | tar -x -C "${build_tmp}/src"
    cp "${build_tmp}/src/packages/alonix-core/PKGBUILD" "${build_tmp}/PKGBUILD"
    sed -i "s/^pkgver=.*/pkgver=${pkgver}/; s/^pkgrel=.*/pkgrel=${pkgrel}/" "${build_tmp}/PKGBUILD"
    (
      cd "$build_tmp"
      PKGDEST="$build_tmp" \
      ALONIX_SRC_DIR="${build_tmp}/src" \
      ALONIX_CHANNEL="$channel" \
      ALONIX_GIT_REV="$git_rev" \
      ALONIX_UI_TARGET_DIR="${build_tmp}/target-ui" \
      ALONIX_CLI_TARGET_DIR="${build_tmp}/target-cli" \
      makepkg -f -d --noconfirm
    )
    pkg_file="$(ls "${build_tmp}"/alonix-core-*.pkg.tar.zst | head -n1)"
    gpg --batch --yes --detach-sign --local-user "$key_fpr" --output "${pkg_file}.sig" "$pkg_file"
    stage_and_promote_dir "$channel" "$pkg_file" "${pkg_file}.sig" "$pkgver" "$pkgrel" "$git_rev" "$key_fpr"
    ;;

  publish-public)
    chan="${2:-stable}"
    src_dir="${REPO_ROOT}/${chan}/current"
    if [[ ! -d "$src_dir" ]] || [[ ! -f "${src_dir}/manifest.json" ]]; then
      echo "No active generation in channel '${chan}'" >&2
      exit 1
    fi
    pub_tmp="$(mktemp -d)"
    trap 'rm -rf "$pub_tmp"' EXIT
    remote_url="$(git -C "$ROOT_DIR" remote get-url origin)"
    git clone --depth 1 --branch gh-pages "$remote_url" "$pub_tmp/pages" 2>/dev/null || {
      git init "$pub_tmp/pages"
      git -C "$pub_tmp/pages" checkout -b gh-pages
      git -C "$pub_tmp/pages" remote add origin "$remote_url"
    }
    mkdir -p "$pub_tmp/pages/repo/${chan}/current"
    rm -rf "$pub_tmp/pages/repo/${chan}/current/"*
    cp -aL "${src_dir}/." "$pub_tmp/pages/repo/${chan}/current/"
    touch "$pub_tmp/pages/.nojekyll"
    cat > "$pub_tmp/pages/index.html" <<HTML
<!doctype html><html><head><meta charset="utf-8"><title>Alonix Signed Package Repository</title></head>
<body><h1>Alonix Signed Package Repository</h1><p>Stable repo: <code>/Alonix/repo/stable/current</code></p></body></html>
HTML
    git -C "$pub_tmp/pages" config user.name "Alonix Release Publisher"
    git -C "$pub_tmp/pages" config user.email "release@alonix.local"
    git -C "$pub_tmp/pages" add -A
    if ! git -C "$pub_tmp/pages" diff --cached --quiet; then
      git -C "$pub_tmp/pages" commit -m "Publish signed Alonix ${chan} repo ($(python3 -c "import json; print(json.load(open('${src_dir}/manifest.json'))['pkgver']+'-'+json.load(open('${src_dir}/manifest.json'))['pkgrel'])"))"
      git -C "$pub_tmp/pages" push -u origin gh-pages --force
    fi
    if command -v gh >/dev/null 2>&1; then
      gh api -X POST repos/MrAlony/Alonix/pages -f source='{"branch":"gh-pages","path":"/"}' >/dev/null 2>&1 || true
    fi
    echo "Published public signed repo to https://mralony.github.io/Alonix/repo/${chan}/current"
    ;;

  *)
    echo "usage: $0 {publish <dev|candidate|stable> <ver> <rel> | clean-release <chan> <ver> <rel> | promote <from> <to> | publish-public [chan]}" >&2
    exit 1
    ;;
esac
