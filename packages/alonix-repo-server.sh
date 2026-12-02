#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

REPO_ROOT="${ALONIX_REPO_ROOT:-/var/lib/libvirt/images/alonix-lab/channels}"
BIND_ADDR="${ALONIX_REPO_BIND:-0.0.0.0}"
PORT="${ALONIX_REPO_PORT:-18080}"

exec /usr/bin/python3 -m http.server "$PORT" --bind "$BIND_ADDR" --directory "$REPO_ROOT"
