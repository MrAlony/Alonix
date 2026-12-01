# Alonix Key Bootstrap, Updates, and Recovery

## Repository Trust & Key Bootstrap

- Release packages and repository databases (`alonix.db.tar.zst`) are signed with the release signing key.
- In the VM lab, a disposable signing key (`alonix-lab.asc`) is used; production signing secrets are never stored in public CI, source history, or VM guests.
- Always verify the key fingerprint independently before adding and locally signing (`pacman-key --lsign-key <FPR>`).

## Update & Rollback Model

- **Alonix System:** Upgraded via `pacman -Syu` (or `alonix update --apply`). If a package signature or network source fails, retry, inspect `/etc/pacman.conf` and `/var/log/pacman.log`, or restore a prior BTRFS `@` snapshot.
- **My Alonix:** User-owned Git repository (`~/.config/alonix/my-alonix`). Use `alonix history`, `alonix diff`, and `alonix restore <rev>` to roll back personal overrides without touching system packages.
- **BTRFS Snapshots:** Root (`@`), Home (`@home`), and Libvirt (`/var/lib/libvirt`) are isolated subvolumes. A root snapshot restores system binaries and `/etc`, not user home files or external Windows partitions.
