#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
LAB_DIR="${ALONIX_LAB_DIR:-/var/lib/libvirt/images/alonix-lab}"
ISO_PATH="${LAB_DIR}/iso/archlinux-2026.11.01-x86_64.iso"
BASE_TAG="${ALONIX_BASE_TAG:-$(date +%Y%m%d-%H%M%S)}"
BASE_DISK="${LAB_DIR}/alonix-lab-base-${BASE_TAG}.qcow2"
NVRAM_PATH="${LAB_DIR}/alonix-lab-base-${BASE_TAG}-VARS.fd"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
DOMAIN="alonix-lab-base-${BASE_TAG}"

if [[ -e "$BASE_DISK" ]]; then
  echo "Refusing to overwrite immutable base image: $BASE_DISK" >&2
  exit 1
fi

if [[ ! -f "$ISO_PATH" ]]; then
  echo "Missing verified Arch ISO at $ISO_PATH" >&2
  exit 1
fi

if [[ ! -f "$SSH_KEY" ]]; then
  ssh-keygen -t ed25519 -N "" -f "$SSH_KEY" -C "alonix-lab"
fi

if virsh dominfo "$DOMAIN" >/dev/null 2>&1; then
  virsh destroy "$DOMAIN" >/dev/null 2>&1 || true
  virsh undefine "$DOMAIN" --nvram >/dev/null 2>&1 || virsh undefine "$DOMAIN" >/dev/null 2>&1 || true
fi

rm -f "$BASE_DISK" "$NVRAM_PATH"
qemu-img create -f qcow2 "$BASE_DISK" 20G
cp /usr/share/edk2/x64/OVMF_VARS.4m.fd "$NVRAM_PATH"

virt-install \
  --name "$DOMAIN" \
  --memory 4096 \
  --vcpus 4 \
  --cpu host-passthrough \
  --machine q35 \
  --boot uefi,loader=/usr/share/edk2/x64/OVMF_CODE.4m.fd,loader.readonly=yes,loader.type=pflash,nvram="$NVRAM_PATH" \
  --disk path="$BASE_DISK",format=qcow2,bus=virtio \
  --cdrom "$ISO_PATH" \
  --network network=default,model=virtio \
  --graphics spice,listen=127.0.0.1 \
  --video virtio \
  --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 \
  --serial pty \
  --console pty,target_type=serial \
  --noautoconsole

python3 "${ROOT_DIR}/tests/lab/install_arch_guest.py" "$DOMAIN" "${SSH_KEY}.pub"

# Wait for clean shutdown
for _ in $(seq 1 30); do
  state="$(virsh domstate "$DOMAIN" 2>/dev/null || echo "")"
  if [[ "$state" == "shut off" ]]; then
    break
  fi
  sleep 2
done

# Lock base image immutable and detach CDROM
virsh change-media "$DOMAIN" sda --eject >/dev/null 2>&1 || true
chmod a-w "$BASE_DISK" "$NVRAM_PATH"
echo "Immutable versioned base VM '$DOMAIN' ready at $BASE_DISK"
