# Alonix Linux

An independent Arch-based, Hyprland-centric desktop distribution inspired by [Dusky](https://github.com/dusklinux/dusky), built around a **Rust core backend**, **3-zone configuration ownership**, **dedicated UEFI boot isolation**, and **GPG-signed updates**.

## 1. What Alonix Looks Like & First Boot

Alonix boots into a dark, high-contrast Hyprland desktop (Atkinson Hyperlegible & JetBrains Mono Nerd fonts, Waybar, Mako notifications, and a **Welcome to Alonix Linux** launcher):

- **Connect to Wi-Fi** (`alonix-wifi`) — graphical NetworkManager selector for getting online immediately.
- **Open Apps / Spotlight** (`Super+Space` or `alonix-spotlight`) — unified app launcher and system action search.
- **Settings (Alonix Center)** (`alonix-center`) — Rust Iced control center for display, audio, appearance, power, and system settings.
- **Update Alonix** (`alonix-updater-ui`) — graphical updater backed by `/usr/bin/alonix` and `polkit` (`pkexec` + `hyprpolkitagent`).
- **Windows VM (`Super+Shift+W`)** (`windows-in-dusky`) — integrates `windows-in-dusky-operation@.service`, `windows-in-dusky-viewer@.service`, and `50_win.py` for Looking Glass / VM orchestration when a local VM is configured.

## 2. Hardware & Known Limitations

- **Verified in QEMU/KVM UEFI VMs:** Graphical live ISO boot (Hyprland + GTK3), offline installation, **Replace an existing Alonix installation**, **Install alongside existing OS**, **Erase disk**, reboot with ISO attached, first-login Welcome/Spotlight/Updater, polkit authorization, and `My Alonix` override preservation across updates.
- **Target Physical Hardware:** Dell laptop (Intel `i915` + Wi-Fi + Bluetooth + multi-OS NVMe alongside Windows and Dusky). Physical Wi-Fi/Bluetooth/power behavior requires on-device verification after installation.
- **Known Limitations:**
  - UEFI firmware is required (legacy BIOS is not supported).
  - Windows VM (`Super+Shift+W`) requires a configured libvirt domain (default `win11-baremetal`) and Looking Glass host setup on hardware with GPU passthrough.
  - Third-party AUR helpers (`paru`) are optional and not pre-installed.

## 3. Download, Verify & Install

### Signed Release Repository
- **Stable Endpoint:** `https://mralony.github.io/Alonix/repo/stable/current`
- **Public Keyring:** [alonix-trusted.gpg](file:///home/akarsh/Projects/Alonix/packages/alonix-core/alonix-trusted.gpg)

### Verify an ISO
```bash
sha256sum -c alonix-<version>-x86_64.iso.sha256
```

### Flash to USB (Linux)
Identify your USB device with `lsblk -d -o NAME,SIZE,MODEL,TRAN` and write the verified ISO:
```bash
sudo dd if=alonix-<version>-x86_64.iso of=/dev/disk/by-id/<your-usb-id> bs=4M status=progress conv=fsync
```

### Installation Modes (Graphical Installer & Text Recovery Fallback)
Boot the USB via UEFI (`F12` on Dell). The live ISO automatically launches the **Alonix Graphical Installer** inside Hyprland (falling back to the interactive `alonix-install` text wizard if graphics cannot start):
1. **Replace an existing Alonix installation** — Dynamically discovers `ALONIX_ROOT` and correlates its dedicated `ALONIX_EFI` via `/etc/fstab` `/efi` UUID (and `/etc/alonix-esp-uuid`). Shows a Before/After partition plan, explicitly lists what will be erased (old Alonix root & `@home`) and what will be preserved (Windows, Dusky, their EFI partitions, and NTFS data), and aborts if ownership is ambiguous.
2. **Install alongside existing OS** — Safely shrinks a Btrfs partition (or uses free GPT space) to create dedicated `ALONIX_EFI` (1 GiB) and `ALONIX_ROOT` partitions without touching Windows or other OS EFIs.
3. **Erase entire disk** — Creates a clean GPT layout (`1 GiB ALONIX_EFI` + `ALONIX_ROOT`).

## 4. Offline Help & Recovery

- **No Wi-Fi / Network at first login:** Click **Connect to Wi-Fi** in the Welcome window (or run `nmcli device wifi connect "<SSID>" password "<PASS>"` in Kitty via `Super+Return`).
- **Text installer fallback:** Press `Ctrl+Alt+F2` on the live ISO or set `ALONIX_NO_AUTO=1` and run `alonix-install --guided --offline-repo /opt/alonix/repo --keyring /usr/share/alonix/keyrings/alonix.gpg`.
- **Restore settings:** Every `alonix set` / `alonix pack` change is recorded in `~/.config/alonix/my-alonix`. Run `alonix history` and `alonix restore <rev>`.

## 5. Architecture & Honest Component Inventory

Alonix separates **Rust-owned system/product logic** from **UI frontends**:

| Component | Entry Point | Implementation | Role |
| :--- | :--- | :--- | :--- |
| Settings, 3-Zone Engine & Git History | `/usr/bin/alonix` | **Rust** (`settings/`) | `init`, `set`, `unset`, `render`, `sync-system`, `commit`, `history`, `restore`, `pack`, `export` |
| Installer Storage & Execution Backend | `/usr/bin/alonix install-backend` | **Rust** (`settings/src/installer.rs`) | Disk inspection, Alonix/EFI correlation, byte-level plans, formatting, `pacstrap`, `bootctl`, user setup |
| Update & Polkit Backend | `/usr/bin/alonix update`, `apply-updates` | **Rust** (`settings/src/updater.rs`) | Source checks (`--json`), `pkexec` privileged `pacman -Syu` + per-user `sync-system` |
| Alonix Center (Settings UI) | `/usr/bin/alonix-center` (`dusky_center`) | **Rust** (Iced) | Graphical settings & system control |
| Wallpaper Manager | `/usr/bin/alonix-papers` (`dusky_papers`) | **Rust** (Iced) | Wallpaper selection & Matugen trigger |
| System Tray | `/usr/bin/alonix-tray` (`dusky_tray`) | **Rust** | Waybar/status tray integration |
| Graphical Installer UI | `/usr/bin/alonix-installer-ui` | **Python + GTK3** (Frontend) | Presentation, before/after bar, input; delegates all logic to `alonix install-backend` |
| Graphical Updater UI | `/usr/bin/alonix-updater-ui` | **Python + GTK3** (Frontend) | Presentation & `pkexec` trigger; delegates checks & installs to Rust + `polkit` |
| Welcome & Wi-Fi UIs | `/usr/bin/alonix-welcome`, `/usr/bin/alonix-wifi` | **Python + GTK3** (Frontend) | First-hour onboarding & NetworkManager UI |
| Spotlight & Store | `/usr/bin/alonix-spotlight`, `/usr/bin/alonix-store` | **Python + Rofi/GTK3** | Launcher & desktop catalog (`integrations/desktop/`) |
| Cooling & GPU/VM Orchestration | `/usr/bin/alonix-cooling`, `/usr/bin/alonix-windows` | **Python + systemd user units** | Hardware cooling & Windows VM / Looking Glass integration |

## 6. Maintainer & Contributor Guide

- **Build & Test Rust Core:**
  ```bash
  cd settings && cargo test --offline
  ```
- **Build & Publish Signed Candidate/Stable Package:**
  ```bash
  ./packages/publish-repo.sh clean-release candidate <ver> <rel>
  ./packages/publish-repo.sh promote candidate stable
  ./packages/publish-repo.sh publish-public stable
  ```
- **Build Candidate Offline ISO:**
  ```bash
  ALONIX_ISO_CHANNEL=candidate ./iso/build-iso.sh <ver>-<rel>
  ```
- **VM Acceptance Tests:** See [tests/lab/](file:///home/akarsh/Projects/Alonix/tests/lab/) for automated KVM/libvirt UEFI tests.
- **Share Personal Customizations:**
  ```bash
  alonix export --pack-id my-theme --target kitty --out ./my-theme-pack
  ```
