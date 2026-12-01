#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

# Fast Alonix developer loop:
#   alonix-dev.sh build [ver] [rel]        -> incremental build + atomic publish to dev channel
#   alonix-dev.sh deploy <domain>          -> upgrade guest from dev channel & reload session
#   alonix-dev.sh clean-build [ver] [rel]  -> clean isolated build (no host target cache)

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
DEV_REPO="/var/lib/libvirt/images/alonix-lab/channels/dev/current"

cmd="${1:-}"
case "$cmd" in
  build)
    t0="$(date +%s)"
    ver="${2:-0.5.1}"
    rel="${3:-1}"
    "${ROOT_DIR}/packages/publish-repo.sh" publish dev "$ver" "$rel"
    t1="$(date +%s)"
    echo "Fast dev build+publish completed in $((t1 - t0))s"
    ;;
  clean-build)
    t0="$(date +%s)"
    ver="${2:-0.5.1}"
    rel="${3:-1}"
    tmp_cache="$(mktemp -d)"
    trap 'rm -rf "$tmp_cache"' EXIT
    ALONIX_CARGO_CACHE="$tmp_cache" "${ROOT_DIR}/packages/publish-repo.sh" publish dev "$ver" "$rel"
    t1="$(date +%s)"
    echo "Clean isolated build+publish completed in $((t1 - t0))s"
    ;;
  deploy)
    domain="${2:?usage: alonix-dev.sh deploy <vm-domain>}"
    t0="$(date +%s)"
    guest_ip="$(virsh domifaddr "$domain" --source agent | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}')"
    if [[ -z "$guest_ip" ]]; then
      echo "Could not resolve IP for $domain" >&2
      exit 1
    fi
    /usr/bin/python3 -m http.server 18081 --bind 192.168.122.1 --directory "$DEV_REPO" >/dev/null 2>&1 &
    http_pid=$!
    trap 'kill $http_pid 2>/dev/null || true' EXIT
    sleep 1

    ssh -i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixuser@${guest_ip}" "bash -s" <<EOF
set -euo pipefail
sudo sed -i 's|Server = http://192.168.122.1:[0-9]*.*|Server = http://192.168.122.1:18081|' /etc/pacman.conf
alonix update --apply
export XDG_RUNTIME_DIR="/run/user/\$(id -u)"
if [[ -d "\$XDG_RUNTIME_DIR/hypr" ]]; then
  export HYPRLAND_INSTANCE_SIGNATURE="\$(ls "\$XDG_RUNTIME_DIR/hypr" | head -n1)"
  hyprctl reload >/dev/null 2>&1 || true
fi
EOF
    t1="$(date +%s)"
    echo "Deployed dev channel to $domain ($guest_ip) in $((t1 - t0))s"
    ;;
  *)
    echo "usage: $0 {build [ver] [rel] | clean-build [ver] [rel] | deploy <domain>}" >&2
    exit 1
    ;;
esac
