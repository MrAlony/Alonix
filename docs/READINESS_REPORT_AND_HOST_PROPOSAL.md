# Alonix Readiness Report & Physical Host Proposal

**Status:** Lab-verified against all 4 review findings (physical migration remains on hold pending user review)  
**Review VM Preserved:** `alonix-lab-parity` (`running`, untouched)  
**Golden Base Image Locked:** `/var/lib/libvirt/images/alonix-lab/alonix-lab-base.qcow2` (`0444`)

---

## 1. Reproducible Developer & Release Commands

- **Fast local edit-to-test loop:**
  - `./packages/alonix-dev.sh build [ver] [rel]` — incremental build + atomic publish to `dev` (`6s` warm incremental)
  - `./packages/alonix-dev.sh deploy <domain>` — serves `dev/current` and upgrades guest (`3s`)
- **Committed-source build vs. dependency-isolated release build:**
  - `./packages/publish-repo.sh clean-release <channel> <ver> <rel>` builds from `git archive HEAD` with fresh isolated Cargo target directories (`ALONIX_UI_TARGET_DIR`, `ALONIX_CLI_TARGET_DIR`), while still using the host `makepkg -f -d` toolchain (not a clean Arch chroot).
  - A full dependency-isolated release build (`makechrootpkg` in a clean Arch `devtools` chroot) is not yet configured on this host (`makechrootpkg` is not installed).
  - `./packages/publish-repo.sh promote <from> <to>` promotes the exact signed package (`dev -> candidate -> stable`) without rebuilding, while retaining the prior generation's `.pkg.tar.zst` and `.sig` in `current/` so in-flight clients using their unchanged configured URL never 404.
- **Regression suites:**
  - `./tests/lab/test_side_by_side.sh`
  - `./tests/lab/test_migration_vm.sh`
  - `./tests/lab/test_two_clients.sh`
  - `./tests/lab/test_contrib_workflow.sh`

---

## 2. Lab Verification Results (All Assertions Passing)

### 2.1 Zero-Tail Half-Disk Shrink, Durable Boot Ownership & Dual-Boot Kernel Upgrades (`test_side_by_side.sh`)
- **Initial synthetic 7-partition disk (`40.00 GiB` / `83886080s` total, 512B sectors, ZERO free tail):**
  - `vdb1` (`2048s–206847s`, `WIN_EFI`), `vdb2` (`206848s–239615s`, `MSR`), `vdb3` (`239616s–4433919s`, `WIN_OS`), `vdb4` (`4433920s–5482495s`, `ARCH_BOOT`), `vdb5` (`5482496s–22259711s`, `DUSKY_1`), `vdb6` (`22259712s–23308287s`, `WIN_REC`), `vdb7` (`23308288s–83884031s`, `60575744s`, `DUSKY_2`).
  - Synthetic Dusky booted with root-level `/vmlinuz-linux` and `/initramfs-linux.img` on `vdb4` and `512 MiB` allocated test data (`dusky_allocated_512m.bin`).
- **Full recovery backup & restore check:**
  - Captured `sgdisk --backup=gpt.bin`, `esp.tar`, and `btrfs send` of `@` & `@home` (`zstd` compressed), then verified `tar -tf esp.tar` and `btrfs receive` restoring `dusky_allocated_512m.bin` with matching SHA-256.
- **In-place shrink & GPT boundary shortening:**
  - `btrfs filesystem resize 2:-14G` + `parted resizepart 7 54523903s` shortened `vdb7` from `60575744s` to `31215616s` (`23308288s–54523903s`), preserving `vdb7` start sector (`23308288s`) and `PARTUUID` identically, freeing `29360128s` (`14 GiB`) for `vdb8`.
- **Asserted safety refusals (with `sgdisk -p` verified unchanged before/after):**
  - Refused target partition on wrong disk (`/dev/vda1` on `--disk /dev/vdb`), EFI on wrong disk, same partition for root and EFI, multi-device Btrfs member (`/dev/vdb5`), and unrelated mount at `/mnt`.
- **Durable boot ownership & kernel upgrade isolation:**
  - Alonix mounts the shared ESP at `/efi` (keeping `/boot` inside `@`) and installs `alonix-esp-sync` + `95-alonix-esp-sync.hook` (`alpm`), syncing Alonix kernels/initramfs exclusively to `/efi/EFI/alonix/`.
  - Preserved Dusky's `default dusky.conf` in `loader.conf` and Dusky's root-level `/initramfs-linux.img` hash.
  - Cold-booted **Alonix**, rebuilt Alonix initramfs (`mkinitcpio -P` + `alonix-esp-sync`), and launched `Hyprland` (`WLR_BACKENDS=headless`) as `alonixadmin` (`Welcome to Hyprland!`, `ALONIX_VERSION=0.7.1-1`).
  - Cold-booted **Synthetic Dusky**, rebuilt Dusky initramfs (`mkinitcpio -P`), verified `dusky_allocated_512m.bin: OK` and `/boot/EFI/alonix/initramfs-linux.img` SHA-256 unchanged, then cold-booted **Alonix** again.

### 2.2 Laptop-Scale Migration & Truthful Acceptance (`test_migration_vm.sh`)
- **Host read-only inventory (`alonix-migrate preview --home /home/akarsh`):**
  - `350` repo packages, `40` AUR packages, `1` Flatpak, `1` Git repo (`dirty=1`).
  - Estimated transfer size: **`48.86 GiB`** (recommended temp workspace: **`56.69 GiB`**), including `~/.var/app` Flatpak data, `Desktop`, `contained_apps`, browsers, keyrings/SSH/GPG, and explicit `excluded` + `unclassified` top-level home item lists.
- **VM cross-UID backup/restore rehearsal (`legacyuser` UID `1500` -> `migrateduser` UID `1600`):**
  - Live SQLite `.backup` directly from source (`live_sqlite_snapshots=1`), streaming 1 MiB SHA-256 checksums, `chown -R 1600:1600`, strict `alonix init` & `alonix sync-system` checks.
  - Verified `~/.var/app/com.example.App/config/prefs.conf`, `places.sqlite` (`PRAGMA integrity_check = True`), uncommitted Git work (`M main.txt`), `~/.ssh/id_ed25519` (`0600`, UID `1600`), sparse file (`10485760` bytes, `0` blocks), symlinks, and `kitty.font_size = 15`.

| Category | Acceptance Status | Notes |
| --- | --- | --- |
| Browsers (profile/bookmarks/SQLite) | `user_sign_in_required` | Local SQLite DBs integrity-checked; interactive OAuth/passkey sign-in required |
| Flatpak app data (`~/.var/app`) | `data_restored` | App data restored; Flatpak app installation tracked in manifest |
| Keyrings / SSH / GPG | `data_restored` | Keys/permissions restored; unlock keyring with login password |
| Projects & uncommitted Git work | `data_restored` | Repos + dirty working trees restored |
| `my-alonix` overrides & desktop | `launch_verified` | `alonix status` verified; personal overrides win |

### 2.3 Two-Client Signed Delivery & In-Flight URL Availability (`test_two_clients.sh`)
- Built `alonix-core 0.7.1-1` via `clean-release candidate 0.7.1 1` (from `33e55a3`, `sha256=120761d2c43b...`).
- Cached `alonix-lab.db` from `.../stable/current/` (at `0.7.0-1`), promoted `0.7.1-1` to `stable`, and verified `alonix-core-0.7.0-1-x86_64.pkg.tar.zst` and `.sig` returned **`200 OK`** from the **unchanged** `.../stable/current/` URL.
- Asserted `pacman -Q alonix-core` == `alonix-core 0.7.1-1` on both online `alonix-test-c1` (`pacman -Syu`) and offline-then-resumed `alonix-test-c2` (`alonix update --apply`), with matching `CAND_SHA = STABLE_SHA`.

### 2.4 Developer & Selective Contribution Workflow (`test_contrib_workflow.sh`)
- Verified `alonix commit`, `diff`, `restore`, private remote `sync --confirm-push`, and clean `export` excluding `private-token.txt` and private Git history; shipped `font_size = "13"` (`0.6.1-1`) where `user_default` received `13 [owner: Alonix System]` and `user_override` kept `16 [owner: My Alonix (Personal)]`.

---

## 3. Corrected Physical Host Proposal (`/dev/nvme0n1`)

**Disk:** Samsung PM9A1 `1024.21 GB` (`953.87 GiB`)  
**Current `DUSKY_ROOT` (`fb2b9c2e-cb1f-436a-9c10-b66e1f0a9359`):** `510.68 GB` (`475.61 GiB`) across `nvme0n1p5` (`119.60 GiB`, `90.01 GiB` allocated) + `nvme0n1p7` (`356.01 GiB`, `15.06 GiB` allocated); `106.51 GB` (`99.19 GiB`) used; `nvme0n1p4` (`/boot`, `1.00 GiB`, `620 MB` free).

| Partition | Role | Before | Proposed After | Action |
| --- | --- | --- | --- | --- |
| `nvme0n1p1–p3` | Windows EFI, MSR, Windows OS | `511.22 GB` (`476.11 GiB`) | `511.22 GB` (`476.11 GiB`) | **Untouched** |
| `nvme0n1p4` | Linux ESP (`ARCH_BOOT`) | `1.07 GB` (`1.00 GiB`) | `1.07 GB` (`1.00 GiB`) | **Shared ESP** (`620 MB` free >= `150 MiB`; Alonix mounts at `/efi` -> `/EFI/alonix/`, Dusky `/vmlinuz-linux` & `default` preserved) |
| `nvme0n1p5` | `DUSKY_ROOT` member 1 | `128.42 GB` (`119.60 GiB`) | `128.42 GB` (`119.60 GiB`) | **Untouched** |
| `nvme0n1p6` | Windows Recovery (`ntfs`) | `1.23 GB` (`1.14 GiB`) | `1.23 GB` (`1.14 GiB`) | **Untouched** |
| `nvme0n1p7` | `DUSKY_ROOT` member 2 | `382.26 GB` (`356.01 GiB`) | `126.97 GB` (`118.25 GiB`) | **Shrunk in-place** (`btrfs resize 2:-237.76G` + `parted resizepart 7`) |
| `nvme0n1p8` | **New `ALONIX_ROOT` (`btrfs`)** | *(unallocated)* | **`255.29 GB` (`237.76 GiB`)** | **Created** in newly freed extent (`@`, `@home`, `@snapshots`) |

### What Was Tested vs. What Still Requires Physical Hardware
- **Tested in disposable VMs:** Zero-tail 2-member Btrfs + GPT shrink, all 5 installer safety refusals, durable `/efi/EFI/alonix/` kernel hook across kernel rebuilds on both OSes, headless Hyprland launch, cross-UID migration with live SQLite `.backup` + Flatpak `~/.var/app` + streaming SHA-256, and two-client signed upgrades + in-flight URL availability.
- **Still requires physical hardware:** Real Windows 11 bare-metal boot alongside Alonix/Dusky, Dell Precision 7770 Intel/NVIDIA GPU offload (`nvidia-smi`), `hwmon` thermal/fan control, Wi-Fi/Bluetooth, external display hotplug, sleep/resume, and an external-SSD backup + test-restore of the real `~100 GiB` `DUSKY_ROOT` + `48.86 GiB` home data before scheduling cutover.
