# Alonix Cutover Decision & Backup Runbook

**Cutover Verdict:** **PROCEED TO PHASE 1 (INDEPENDENT BACKUP & RESTORE VERIFICATION)** — do **not** resize or repartition `/dev/nvme0n1` until the external backup + test-restore completes and you explicitly approve the recalculated sector plan.

---

## 1. Readiness Decision Table

| Status | Area | Verified Evidence / Remaining Gap |
| --- | --- | --- |
| **VERIFIED** | Side-by-side 2-member Btrfs shrink & GPT split | `test_side_by_side.sh`: zero-tail 7-partition disk shrank `vdb7` (`60575744s -> 31215616s`), preserved start sector (`23308288s`) & `PARTUUID`, cold-booted both Alonix & Dusky. |
| **VERIFIED** | Durable boot ownership & unaided kernel hook | `test_desktop_and_recovery.sh`: hardened `alonix-esp-sync` rejected unmounted & out-of-space ESPs; `pacman -S linux` ran `90-mkinitcpio-install` + `95-alonix-esp-sync` unaided (`ESP initrd before=67b330a2... after=a985e395...`); `efibootmgr -v` & Dusky `loader.conf` preserved. |
| **VERIFIED** | Installed graphical desktop & Spotlight | `test_desktop_and_recovery.sh`: cold-booted TTY1 login into `Hyprland 0.57.2`, opened Spotlight via `Super+Space` (`virsh send-key`), captured `tests/lab/screenshots/installed_desktop_spotlight.png` (`1280x800` PNG). |
| **VERIFIED** | Blank-disk Dusky recovery | `test_desktop_and_recovery.sh`: restored `gpt.bin`, `esp.tar`, `@`, `@home` onto blank `40 GiB` disk, detached original disks, cold-booted `dusky-recovered` (`dusky_allocated_512m.bin: OK`). |
| **VERIFIED** | Persistent cross-network release delivery | `test_persistent_release.sh`: restarted `alonix-repo-server.sh` after `clean-release 0.7.5-1` exited; QEMU SLIRP client (`alonix-test-slirp` outside `192.168.122.0/24`) & offline returning client (`alonix-test-ret`) upgraded with password-required `alonixadmin` while preserving `kitty.font_size=17`. |
| **VERIFIED** | Laptop-scale migration inventory | `alonix-migrate preview --home /home/akarsh`: `350` repo, `40` AUR, `1` Flatpak, `5` Windows VM bindings, nested `.config`/`.local/share` (Zen, Brave, Helium, Vesktop, Steam, Waydroid, `.var/app`), `56.98 GiB` transfer (`66.02 GiB` workspace). |
| **REQUIRES PHYSICAL HARDWARE** | Bare-metal Windows 11, GPU, cooling & Wi-Fi | Real Windows 11 boot (`nvme0n1p1–p3`, `p6`), Dell Precision 7770 Intel/NVIDIA GPU offload (`nvidia-smi`), `hwmon` fan control, Wi-Fi/BT, external display hotplug, sleep/resume. |
| **BLOCKED (PENDING USER DECISION)** | Second physical laptop hosting endpoint | Lab uses local `0.0.0.0:18080` (`alonix-repo-server.sh`). Delivering to a separate physical laptop requires choosing: **(A)** Tailscale/WireGuard private mesh URL, **(B)** LAN HTTPS reverse proxy, or **(C)** static HTTPS bucket (GitHub Pages/R2/S3). |
| **BLOCKED (PENDING APPROVAL)** | Physical NVMe backup & repartitioning | Awaiting your external SSD destination (`>= 180 GiB` free) and explicit approval before running backup or resizing `nvme0n1p7`. |

---

## 2. Read-Only Backup Plan for Main Laptop (`/dev/nvme0n1`)

- **Current `DUSKY_ROOT` usage:** `106.51 GB` (`99.19 GiB`) filesystem used across `nvme0n1p5` + `nvme0n1p7`; ESP `nvme0n1p4` is `449 MB` used (`620 MB` free).
- **User home transfer (`alonix-migrate`):** `56.98 GiB` data + `~9 GiB` staging headroom = **`66.02 GiB`** working space.
- **Full Dusky + ESP + GPT + Windows-metadata backup:**
  - `sgdisk --backup=gpt.bin /dev/nvme0n1` (`< 1 MiB`)
  - `nvme0n1p4` ESP tarball (`~450 MiB`)
  - `btrfs send` of `@` + `@home` (`zstd` compressed): `~65–85 GiB`
  - **Recommended independent external SSD free space:** **`>= 180 GiB`** (holds both `btrfs send` recovery archives and `alonix-migrate` home archive + staging).
- **Windows partitions (`nvme0n1p1` `100 MiB` EFI, `nvme0n1p2` `16 MiB` MSR, `nvme0n1p3` `476 GiB` Windows OS, `nvme0n1p6` `1.14 GiB` Recovery):** Untouched by the Linux split; for full-disk bare-metal disaster recovery, additionally image `p1`–`p3` and `p6` (or retain Windows Recovery media).

---

## 3. Approved Cutover Runbook (Two Explicit Approval Gates)

1. **Gate 1 — Independent Backup & Restore Verification (No Disk Changes):**
   - Attach external SSD (`>= 180 GiB` free).
   - Capture `gpt.bin`, `esp.tar`, `btrfs send` (`@`, `@home`), and `alonix-migrate backup`.
   - Verify checksums and test-restore a sample subvolume + SQLite DB onto the external SSD.
2. **Gate 2 — Recalculate Sectors & Approve Physical Split:**
   - Re-run `parted -s /dev/nvme0n1 unit s print` and `btrfs filesystem usage /` to confirm exact sector boundaries (~`238 GiB` freed from `nvme0n1p7` for `nvme0n1p8` `ALONIX_ROOT`, keeping `DUSKY_ROOT` at ~`238 GiB` and Windows `p1–p3`, `p6` untouched).
   - Boot live USB (`ARCH_202611`), shrink `p7`, run `alonix-install --mode side-by-side --disk /dev/nvme0n1 --create-part-size 237G --efi-part /dev/nvme0n1p4`.
   - Cold-boot Alonix, run `alonix-migrate restore --install-packages`, recreate `win11-baremetal` XML/hooks/NVRAM, and sign in to browser/mail OAuth sessions from the `user_checklist`.
