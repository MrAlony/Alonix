# Upstream Dusky Ledger

This ledger tracks reviewed upstream [Dusky](https://github.com/dusklinux/dusky) commits, components, adoption decisions, and verification evidence.

## Baseline

- **Baseline revision:** `a1c03f10d35da2f48f5d3a3d1eccff870213d6ae` (2026-12-01 inventory)
- **Previous host revision noted in plan:** `0bb01a8091c8bc68cb429038f20f4d76919d9e61`

## Reviewed Commits & Decisions

| Upstream Commit | Component | Decision | Notes / Verification |
|---|---|---|---|
| `a1c03f10d35da2f48f5d3a3d1eccff870213d6ae` | Core desktop architecture (`dusky-run`, Hyprland Lua + `edit_here`, BTRFS/ZRAM) | **Adopted** | Preserved in `desktop/` with compatible `dusky-run` alias and `edit_here` overlay contract. |
| `a1c03f10d35da2f48f5d3a3d1eccff870213d6ae` | `update_dusky` bare-repo sync | **Superseded** | Replaced by Alonix signed package updates + 3-zone `My Alonix` Git-backed configuration management (`settings/`). |
| `f8bbe0d` | GPU fixes | **Pending review** | Scheduled for hardware adapter review against `integrations/gpu-vm/`. |
