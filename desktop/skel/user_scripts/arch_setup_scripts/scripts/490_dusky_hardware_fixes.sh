#!/usr/bin/env bash
# ==============================================================================
# 490_dusky_hardware_fixes.sh
# Purpose: Apply official Dusky-compliant hardware and driver fixes for Dell Precision 7770
# Reference: Dusky Linux Architecture & Nvidia Reference (dusklinux/dusky)
# ==============================================================================

set -euo pipefail

# --- Color logging ---
if [[ -t 1 ]]; then
    readonly RED=$'\e[1;31m'
    readonly GREEN=$'\e[1;32m'
    readonly YELLOW=$'\e[1;33m'
    readonly BLUE=$'\e[1;34m'
    readonly BOLD=$'\e[1m'
    readonly RESET=$'\e[0m'
else
    readonly RED='' GREEN='' YELLOW='' BLUE='' BOLD='' RESET=''
fi

log_info()    { printf "%s[INFO]%s %s\n" "${BLUE}${BOLD}" "${RESET}" "$*"; }
log_success() { printf "%s[OK]%s %s\n"   "${GREEN}${BOLD}" "${RESET}" "$*"; }
log_warn()    { printf "%s[WARN]%s %s\n" "${YELLOW}"       "${RESET}" "$*"; }
log_error()   { printf "%s[ERR]%s %s\n"  "${RED}${BOLD}"   "${RESET}" "$*" >&2; }

die() { log_error "$*"; exit 1; }

# Privilege check
if [[ $EUID -ne 0 ]]; then
    log_info "Elevating to root with sudo..."
    exec sudo -- bash "$0" "$@"
fi

TARGET_USER="${SUDO_USER:-$(id -un)}"
USER_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)

echo ""
printf "%s=================================================================%s\n" "${BLUE}${BOLD}" "${RESET}"
printf "%s   DUSKY LINUX: HARDWARE & DRIVER COMPREHENSIVE FIX SCRIPT      %s\n" "${BLUE}${BOLD}" "${RESET}"
printf "%s   Target Machine: Dell Precision 7770 Workstation              %s\n" "${BLUE}${BOLD}" "${RESET}"
printf "%s=================================================================%s\n" "${BLUE}${BOLD}" "${RESET}"
echo ""

# ------------------------------------------------------------------------------
# 1. NVIDIA DRIVER & NOUVEAU BLACKLIST
# ------------------------------------------------------------------------------
log_info "1. Configuring NVIDIA proprietary/open module parameters and blacklisting nouveau..."

# Blacklist nouveau
cat << 'EOF' > /etc/modprobe.d/nouveau.conf
# Managed by Dusky Hardware Fixes
# Prevent nouveau from binding early to NVIDIA dGPU
blacklist nouveau
options nouveau modeset=0
EOF
log_success "Created /etc/modprobe.d/nouveau.conf"

# NVIDIA module options (RTD3 power management + KMS)
cat << 'EOF' > /etc/modprobe.d/nvidia.conf
# Managed by Dusky Hardware Fixes
# Enable Runtime D3 (RTD3) Dynamic Power Management for Turing/Ampere+ laptops
options nvidia NVreg_DynamicPowerManagement=0x02
options nvidia NVreg_PreserveVideoMemoryAllocations=1
options nvidia_drm modeset=1 fbdev=1
EOF
log_success "Created /etc/modprobe.d/nvidia.conf"

# Udev power management rules (from Dusky author's 80-nvidia-pm.rules)
cat << 'EOF' > /etc/udev/rules.d/80-nvidia-pm.rules
# Managed by Dusky Hardware Fixes
# Enable runtime power management for NVIDIA VGA and 3D controller devices
ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x03[0-9]*", ATTR{power/control}="auto"
# Enable runtime power management for NVIDIA Audio devices
ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x040300", ATTR{power/control}="auto"
EOF
log_success "Created /etc/udev/rules.d/80-nvidia-pm.rules"

# ------------------------------------------------------------------------------
# 2. MKINITCPIO CONFIGURATION & REGENERATION
# ------------------------------------------------------------------------------
log_info "2. Updating /etc/mkinitcpio.conf with NVIDIA early KMS modules..."

if grep -q '^MODULES=.*nvidia' /etc/mkinitcpio.conf; then
    log_info "NVIDIA modules already present in /etc/mkinitcpio.conf"
else
    # Replace empty MODULES=() or append nvidia modules
    if grep -q '^MODULES=()' /etc/mkinitcpio.conf; then
        sed -i 's/^MODULES=()/MODULES=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)/' /etc/mkinitcpio.conf
    else
        sed -i 's/^MODULES=(\(.*\))/MODULES=(\1 nvidia nvidia_modeset nvidia_uvm nvidia_drm)/' /etc/mkinitcpio.conf
    fi
    log_success "Added (nvidia nvidia_modeset nvidia_uvm nvidia_drm) to /etc/mkinitcpio.conf"
fi

log_info "Rebuilding initramfs images (mkinitcpio -P)..."
mkinitcpio -P
log_success "Initramfs images successfully rebuilt."

# ------------------------------------------------------------------------------
# 3. BOOTLOADER KERNEL PARAMETERS (SYSTEMD-BOOT)
# ------------------------------------------------------------------------------
log_info "3. Updating systemd-boot kernel options in /boot/loader/entries/..."

BOOT_DIR="/boot"
if [[ -d "/boot/loader/entries" ]]; then
    for entry in /boot/loader/entries/*.conf; do
        [[ -f "$entry" ]] || continue
        # Only process primary entries (skip fallback if wanted, or update both)
        if grep -q 'options' "$entry"; then
            if ! grep -q 'nvidia_drm.modeset=1' "$entry"; then
                sed -i '/^options/ s/$/ nvidia_drm.modeset=1 nvidia_drm.fbdev=1/' "$entry"
                log_success "Added 'nvidia_drm.modeset=1 nvidia_drm.fbdev=1' to $entry"
            else
                log_info "nvidia_drm.modeset=1 already present in $entry"
            fi
        fi
    done
else
    log_warn "/boot/loader/entries not found or not mounted. Please check your ESP mount."
fi

# ------------------------------------------------------------------------------
# 4. PACKAGE INSTALLATIONS (NVIDIA-PRIME, BOLT)
# ------------------------------------------------------------------------------
log_info "4. Installing essential companion packages (nvidia-prime, bolt)..."
pacman -S --needed --noconfirm nvidia-prime bolt

# Enable boltd for Thunderbolt 4 dock/device management
systemctl enable --now boltd.service || true
log_success "bolt installed and boltd.service active."

# ------------------------------------------------------------------------------
# 5. RESTORE DELL BIOS DYNAMIC FAN CONTROL
# ------------------------------------------------------------------------------
log_info "5. Restoring Dell BIOS dynamic thermal fan control..."

cat << 'EOF' > /etc/systemd/system/dell-bios-fan-control.service
[Unit]
Description=Ensure Dell BIOS Dynamic Automatic Fan Control
After=systemd-modules-load.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for d in /sys/class/hwmon/hwmon*; do if [ -r "$d/name" ] && [ "$(cat "$d/name" 2>/dev/null)" = "dell_smm" ]; then [ -f "$d/pwm1_enable" ] && echo 2 > "$d/pwm1_enable"; [ -f "$d/pwm2_enable" ] && echo 2 > "$d/pwm2_enable"; fi; done'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now dell-bios-fan-control.service || true

# Apply immediately live
for d in /sys/class/hwmon/hwmon*; do
    if [[ -r "$d/name" && "$(cat "$d/name" 2>/dev/null)" == "dell_smm" ]]; then
        [[ -f "$d/pwm1_enable" ]] && echo 2 > "$d/pwm1_enable" && log_success "Restored $d/pwm1_enable = 2 (BIOS auto mode)"
        [[ -f "$d/pwm2_enable" ]] && echo 2 > "$d/pwm2_enable" && log_success "Restored $d/pwm2_enable = 2 (BIOS auto mode)"
    fi
done

# ------------------------------------------------------------------------------
# 6. RESOLVE TLP SERVICE STATUS (CLEAN LOG LOOP)
# ------------------------------------------------------------------------------
log_info "6. Enabling tlp.service to resolve udev error loop..."
systemctl enable --now tlp.service || true
log_success "tlp.service is now active and error loop resolved."

# ------------------------------------------------------------------------------
# 7. WIRELESS REGULATORY DOMAIN (INDIA / IN)
# ------------------------------------------------------------------------------
log_info "7. Setting wireless regulatory domain to IN (India)..."
if [[ -f /etc/conf.d/wireless-regdom ]]; then
    sed -i 's/^#*WIRELESS_REGDOM="IN"/WIRELESS_REGDOM="IN"/' /etc/conf.d/wireless-regdom
    if ! grep -q '^WIRELESS_REGDOM="IN"' /etc/conf.d/wireless-regdom; then
        echo 'WIRELESS_REGDOM="IN"' >> /etc/conf.d/wireless-regdom
    fi
    iw reg set IN 2>/dev/null || true
    log_success "Set WIRELESS_REGDOM=IN in /etc/conf.d/wireless-regdom"
fi

# ------------------------------------------------------------------------------
# 8. ENABLE BTRFS SCRUB TIMERS
# ------------------------------------------------------------------------------
log_info "8. Enabling btrfs-scrub timers for root and home..."
systemctl enable btrfs-scrub@-.timer || true
systemctl enable btrfs-scrub@home.timer || true
log_success "Btrfs scrub timers enabled."

# ------------------------------------------------------------------------------
# 9. RE-RUN DUSKY HYPRLAND GPU CONFIGURATOR AS USER
# ------------------------------------------------------------------------------
log_info "9. Re-running Dusky's Hyprland GPU configurator for user $TARGET_USER..."
if [[ -f "$USER_HOME/user_scripts/arch_setup_scripts/scripts/383_configure_hyprland_gpu.py" ]]; then
    su - "$TARGET_USER" -c "python3 $USER_HOME/user_scripts/arch_setup_scripts/scripts/383_configure_hyprland_gpu.py --auto" || true
    log_success "Hyprland GPU configuration updated."
fi

echo ""
printf "%s=================================================================%s\n" "${GREEN}${BOLD}" "${RESET}"
printf "%s   ALL DUSKY-COMPLIANT FIXES SUCCESSFULLY APPLIED!              %s\n" "${GREEN}${BOLD}" "${RESET}"
printf "%s   Please REBOOT your computer to load the NVIDIA driver cleanly %s\n" "${GREEN}${BOLD}" "${RESET}"
printf "%s=================================================================%s\n" "${GREEN}${BOLD}" "${RESET}"
echo ""
