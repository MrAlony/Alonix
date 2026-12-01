#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:${PATH}"

ROOT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
SSH_KEY="${ROOT_DIR}/tests/lab/.lab_id_ed25519"
SHOT_DIR="${ROOT_DIR}/tests/lab/screenshots"
DOMAIN="alonix-lab-parity"

GUEST_IP="$(virsh domifaddr "$DOMAIN" --source agent | awk '/ipv4/ && $4 !~ /^127\./ {split($4,a,"/"); print a[1]; exit}')"
echo "Testing $DOMAIN at $GUEST_IP"

ssh_user() {
  ssh -i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "alonixuser@${GUEST_IP}" "$@"
}

# 1. Verify OS identity, package version, and zero Hyprland bind collisions
ssh_user "bash -s" <<'EOF'
set -euo pipefail
pacman -Q alonix-core
grep -E "^(NAME|PRETTY_NAME|ID|ID_LIKE)=" /etc/os-release
alonix why kitty background

export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export HYPRLAND_INSTANCE_SIGNATURE="$(ls "$XDG_RUNTIME_DIR/hypr" | head -n1)"
hyprctl configerrors || true
hyprctl binds -j | /usr/bin/python3 -c '
import sys, json
b = json.load(sys.stdin)
for mod, key in [(64, "Q"), (64, "space"), (72, "space"), (64, "D"), (64, "W"), (64, "E"), (64, "R"), (65, "W"), (64, "A")]:
    matches = [x["description"] for x in b if x["modmask"] == mod and x["key"].lower() == key.lower()]
    print(f"mod={mod} key={key}: {matches}")
    assert len(matches) == 1, f"Expected 1 bind for mod={mod} key={key}, got {matches}"
'
EOF

# 2. Real keyboard test 1: Super+Space -> Spotlight opens once
virsh send-key "$DOMAIN" KEY_LEFTMETA KEY_SPACE
sleep 2
ssh_user "pgrep -a -x rofi"
virsh screenshot "$DOMAIN" "${SHOT_DIR}/06_kbd_spotlight.png"

# 3. Real keyboard test 2: Type mousepad + Enter -> Mousepad opens
for k in KEY_M KEY_O KEY_U KEY_S KEY_E KEY_P KEY_A KEY_D KEY_ENTER; do
  virsh send-key "$DOMAIN" "$k"
  sleep 0.1
done
sleep 2
ssh_user "pgrep -a -x mousepad"
virsh screenshot "$DOMAIN" "${SHOT_DIR}/07_kbd_mousepad.png"

# 4. Real keyboard test 3: Close mousepad, Super+Q -> exactly 1 Kitty window
ssh_user "pkill -x mousepad || true"
sleep 0.5
virsh send-key "$DOMAIN" KEY_LEFTMETA KEY_Q
sleep 2
ssh_user 'COUNT=$(pgrep -c -x kitty); echo "kitty count: $COUNT"; test "$COUNT" -eq 1'
virsh screenshot "$DOMAIN" "${SHOT_DIR}/08_kbd_kitty.png"

# 5. Clean up kitty so VM is left at clean idle desktop
ssh_user "pkill -x kitty || true"
echo "ALL REAL KEYBOARD & BIND GATES PASSED"
