# Alonix

An Arch-based, Hyprland-centric desktop derived from [Dusky](https://github.com/dusklinux/dusky), engineered for zero-resident-daemon performance, explicit 3-zone configuration ownership, clean customization pack sharing, and reproducible signed releases.

## Core Design Principles (Inherited from Dusky & Extended in Alonix)

- **Zero-Resident-Daemon Axiom:** On-demand Rust binaries, transient `systemd-run` app scopes (`alonix-run` / `dusky-run` alias), systemd timers, and udev rules instead of persistent background bloat.
- **Rust-First Native Speed:** Core tooling (`alonix` settings/pack manager, `alonix-spotlight` launcher) built in Rust with release LTO and zero prewarm daemons.
- **Three-Zone Ownership:**
  - **Alonix System:** Signed Arch packages (`/usr/bin`, `/usr/share/alonix`).
  - **My Alonix:** User-owned Git-backed configuration overrides, pack selections, and selective restore (`~/.config/alonix/my-alonix` or `$ALONIX_PROFILE_DIR`).
  - **App-Managed:** Unadopted application state left untouched unless explicitly captured.
- **Precedence:** `system default -> enabled pack -> personal override -> explicit machine override`.

## Repository Layout

- `packages/` — Arch Linux `PKGBUILD` definitions, clean build helpers, and signed lab repository publisher.
- `desktop/` — Alonix desktop defaults, Hyprland Lua + `edit_here` overlay contract, `alonix-run`, and curated default configs.
- `settings/` — Rust `alonix` CLI for 3-zone ownership, `My Alonix` Git history, pack apply/disable/export, and update/recovery orchestration.
- `integrations/` — Portable desktop features (`spotlight-rs`, `store`) and hardware/VM adapters (`cooling`, `gpu-vm`).
- `packs/` — Curated data-only customization packs.
- `tests/` — AI-operated KVM/libvirt VM lab harness, fixtures, and acceptance tests.
- `docs/` — Architecture, attribution (`NOTICE`), recovery guides, and `UPSTREAM_LEDGER.md`.
