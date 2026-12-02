# Alonix Readiness Report & Physical Host Proposal

**Status:** Lab-verified (ready for user review before any physical disk action)  
**Review VM Preserved:** `alonix-lab-parity` (`running`, untouched)  
**Golden Base Image Locked:** `/var/lib/libvirt/images/alonix-lab/alonix-lab-base.qcow2` (`0444`)

---

## 1. Reproducible Developer & Release Commands

- **Fast local edit-to-test loop:**
  - Build & atomic publish to `dev`: `./packages/alonix-dev.sh build [ver] [rel]` (measured: **6s** warm incremental)
  - Deploy to disposable VM: `./packages/alonix-dev.sh deploy <domain>` (measured: **3s**)
- **Clean release from committed source (`HEAD`):**
  - `./packages/publish-repo.sh clean-release <channel> <ver> <rel>` (uses `git archive HEAD` + isolated Cargo target dirs)
  - Promote without rebuilding: `./packages/publish-repo.sh promote <from> <to>` (`dev -> candidate -> stable`)
- **Lab regression suites:**
  - Side-by-side synthetic 7-partition Btrfs + Windows/EFI test: `./tests/lab/test_side_by_side.sh`
  - Migration & independent backup/restore test: `./tests/lab/test_migration_vm.sh`
  - Two-client signed delivery & offline catch-up test: `./tests/lab/test_two_clients.sh`
  - Developer, personal sync & selective contribution test: `./tests/lab/test_contrib_workflow.sh`

---

## 2. Lab Verification Results

### 2.1 Side-by-Side Installer & Safe Resume (`test_side_by_side.sh`)
- **Synthetic 7-partition GPT topology (`42.95 GB / 40.00 GiB` shared disk `/dev/vdb`):**
  - `vdb1` (`100 MiB` `WIN_EFI`), `vdb2` (`16 MiB` `MSR`), `vdb3` (`2.00 GiB` `WIN_OS`), `vdb4` (`512 MiB` `ARCH_BOOT` ESP), `vdb5` (`8.00 GiB`) + `vdb7` (`18.00 GiB` shrunk by `1.00 GiB` to `17.00 GiB`) forming 2-member Btrfs `DUSKY_ROOT`, `vdb6` (`512 MiB` `WIN_REC` between `vdb5` and `vdb7`).
- **Safety stops verified:**
  - Refused `--target-part /dev/vdb5` (multi-device Btrfs member protection).
  - Refused installation when `/mnt` was mounted by an unrelated filesystem.
  - `--dry-run` wrote only `sxs-state.dry-run.json`, leaving executable state untouched.
  - Production account `alonixadmin` configured with password-required `wheel` sudo (`sudo -n true` exited `1`).
- **Resilience & Dual-Boot verified:**
  - Deliberate failure at `alonix_pkg` (unreachable port `18099`) -> resumed via `--resume` with changed `--repo-url` (`18091`): skipped `discover`, `storage`, and `pacstrap` (`postcondition verified`), re-running `alonix_pkg` (`43.69s`), `boot` (`0.03s`), `first_login` (`1.03s`).
  - Detached live installer disk (`vda`) and booted **Alonix Linux** standalone (`alonix status`, `Hyprland 0.57.2`).
  - Switched `loader.conf` to `dusky.conf`, rebooted, and verified **Synthetic Dusky** booted from its 2-member Btrfs (`@`/`@home`) with all Windows/Recovery/Dusky sentinels intact.

### 2.2 Migration Coverage & Acceptance (`test_migration_vm.sh`)
- **Host read-only inventory (`alonix-migrate preview --home /home/akarsh`):**
  - `350` explicit repo packages, `40` AUR/foreign packages, `1` Flatpak, `1` Git repo (`dirty=1`).
- **VM backup/restore rehearsal (`legacyuser` -> independent `.tar.zst` backup -> `migrateduser`):**
  - Excluded legacy Dusky items (`~/dusky`, `fix_dusky_hardware.sh`, `install-arch.sh`, `deploy_dotfiles.sh`, `machine-id`).
  - Consistent SQLite snapshot (`places.sqlite` row preserved, `sqlite_consistent=1`).
  - Preserved uncommitted Git work (`M main.txt`), `~/.ssh/id_ed25519` (`0600`), sparse file (`10485760` bytes, `0` blocks), symlinks, and `my-alonix` override (`kitty.font_size = 15`).

| Category | Acceptance Status | Notes |
| --- | --- | --- |
| Browsers (profile/bookmarks/SQLite) | `data_restored` | Fresh OAuth/passkey sign-in may be needed for hardware-bound sessions |
| Keyrings / SSH / GPG | `data_restored` | Permissions & keys preserved; unlock keyring with login password |
| Projects & uncommitted Git work | `session_verified` | Repo state + dirty working tree preserved |
| `my-alonix` overrides & desktop | `launch_verified` | Alonix defaults preserved; personal overrides win |

### 2.3 Two-Client Signed Delivery & Trust Anchoring (`test_two_clients.sh`)
- **Trust model:** `alonix-install` anchors trust in a local release keyring (`--keyring`, never fetched from `--repo-url`) with `SigLevel = Required DatabaseRequired`. Untrusted GPG keys are rejected (`exit 1`).
- **Concurrency & Atomic Promotion:** Concurrent `publish` calls serialized via `flock`; `clean-release candidate 0.6.0 3` (built from committed `79cf84b`) promoted to `stable` without rebuilding. Old `stable` generation (`0.5.1-1`) remained reachable (`HTTP/1.0 200 OK`) after promotion.
- **Two clients:** Online `alonix-test-c1` (`pacman -Syu`) and offline-then-resumed `alonix-test-c2` (`alonix update --apply`) both converged to `alonix-core 0.6.0-3`, `ALONIX_CHANNEL=candidate`, `ALONIX_REVISION=79cf84b`.

### 2.4 Developer & Selective Contribution Workflow (`test_contrib_workflow.sh`)
- Verified `alonix commit`, `alonix diff`, `alonix restore`, private remote push (`alonix sync --confirm-push`), and clean export (`alonix export --pack-id kitty-font13 --target kitty`) excluding `private-token.txt` and private Git history.
- Accepted `font_size = "13"` into `desktop/defaults/kitty.toml` (`0.6.1-1`): `user_default` received `13 [owner: Alonix System]`, while `user_override` retained `16 [owner: My Alonix (Personal)]`.

---

## 3. Read-Only Physical Host Proposal (`/dev/nvme0n1`)

**Total Disk:** `1024.21 GB` (`953.87 GiB`) — Samsung PM9A1 1 TB NVMe  
**Current Linux Btrfs (`DUSKY_ROOT`, `fb2b9c2e-cb1f-436a-9c10-b66e1f0a9359`):** `510.68 GB` (`475.61 GiB`) total across `nvme0n1p5` (`128.42 GB / 119.60 GiB`, `90.01 GiB` allocated) + `nvme0n1p7` (`382.26 GB / 356.01 GiB`, `15.06 GiB` allocated). Total FS used: `106.51 GB` (`99.19 GiB`); Metadata `DUP`, Data `single`.

### Before vs. Proposed After Layout (In-Place `p7` Shrink Route — Preserves Windows & `p6` Recovery)

| Partition | Role | Before Size | Proposed After Size | Action |
| --- | --- | --- | --- | --- |
| `nvme0n1p1` | Windows EFI (`2E85-E7F4`) | `104.86 MB (100 MiB)` | `104.86 MB (100 MiB)` | **Untouched** |
| `nvme0n1p2` | Microsoft Reserved | `16.78 MB (16 MiB)` | `16.78 MB (16 MiB)` | **Untouched** |
| `nvme0n1p3` | Windows OS (`ntfs`) | `511.10 GB (476.00 GiB)` | `511.10 GB (476.00 GiB)` | **Untouched** |
| `nvme0n1p4` | Linux ESP (`ARCH_BOOT`, `/boot`) | `1.07 GB (1.00 GiB)` (`620 MB` free) | `1.07 GB (1.00 GiB)` | **Shared ESP** (`alonix.conf` added; Dusky kernel kept separate) |
| `nvme0n1p5` | `DUSKY_ROOT` member 1 | `128.42 GB (119.60 GiB)` | `128.42 GB (119.60 GiB)` | **Untouched** |
| `nvme0n1p6` | Windows Recovery (`ntfs`) | `1.23 GB (1.14 GiB)` | `1.23 GB (1.14 GiB)` | **Untouched** (no partition move needed) |
| `nvme0n1p7` | `DUSKY_ROOT` member 2 | `382.26 GB (356.01 GiB)` | `126.97 GB (118.25 GiB)` | **Shrunk in-place** (`btrfs resize 2:-237.76G` -> `DUSKY_ROOT` = `255.39 GB / 237.85 GiB`) |
| `nvme0n1p8` | **New `ALONIX_ROOT` (`btrfs`)** | *(unallocated)* | **`255.29 GB (237.76 GiB)`** | **Created** in freed space at end of NVMe (`@`, `@home`, `@snapshots`) |

*Alternative Backup-and-Restore Route:* Back up `DUSKY_ROOT` (`~100 GiB` used) to an external SSD, recreate `p5`/`p7` cleanly without multi-device Btrfs if desired, and restore. In-place `p7` shrink is faster and avoids touching `p5`/`p6`, provided `p7` shrinks cleanly after pruning old `@snapshots` if needed.

### Required Pre-Flight, Sequence, Downtime & Rollback
1. **Mandatory Independent Backup First:** Full `alonix-migrate backup` + Btrfs send/snapshot of `@` and `@home` to an external SSD, **plus** a verified test-restore of a sample directory/SQLite DB before any resize.
2. **Recovery Media:** Bootable Arch/Alonix USB on hand (`sda` `ARCH_202611` is already present).
3. **Sequence & Expected Downtime:**
   - Backup & verify (`~15–25 min`, online)
   - From live USB: `btrfs filesystem resize 2:-237.76G` + `parted resizepart 7` (`~5 min`)
   - Run `alonix-install --mode side-by-side --disk /dev/nvme0n1 --create-part-size 237G --efi-part /dev/nvme0n1p4` (`~5–10 min`)
   - Boot Alonix, run `alonix-migrate restore` (`~10–20 min`)
   - **Total cutover downtime:** `~20–35 min` (excluding online backup).
4. **Rollback Decision Points:**
   - *Before resize:* Abort with zero impact.
   - *If `btrfs resize` refuses due to allocated extents near the end of `p7`:* Stop; run `btrfs balance` or switch to the external backup-and-restore route.
   - *After Alonix install:* Dusky (`p5`+`p7`) and Windows (`p3`) remain independently bootable from `systemd-boot` / UEFI firmware menu at all times.

### Still Requires Physical Hardware Verification
- Real Intel/NVIDIA/AMD GPU offload (`nvidia-smi`), `hwmon` fan/cooling profiles, physical Wi-Fi/Bluetooth, external display hotplug, sleep/resume, and bare-metal UEFI boot on the Dell Precision 7770.
