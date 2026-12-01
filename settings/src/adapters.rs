use crate::fs_atomic::atomic_write;
use crate::zones::{AlonixPaths, ProfileState, ResolvedValue, Zone};
use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

pub const SUPPORTED_TARGETS: &[&str] = &["kitty", "hyprland"];

pub fn validate_target(target: &str) -> io::Result<()> {
    if SUPPORTED_TARGETS.contains(&target) {
        Ok(())
    } else {
        Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!(
                "unsupported target '{target}'; supported: {}",
                SUPPORTED_TARGETS.join(", ")
            ),
        ))
    }
}

pub fn load_kv_toml(path: &Path) -> io::Result<BTreeMap<String, String>> {
    if !path.exists() {
        return Ok(BTreeMap::new());
    }
    let raw = fs::read_to_string(path)?;
    let val: toml::Value =
        toml::from_str(&raw).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    let mut map = BTreeMap::new();
    if let Some(table) = val.as_table() {
        for (k, v) in table {
            let s = match v {
                toml::Value::String(s) => s.clone(),
                toml::Value::Integer(i) => i.to_string(),
                toml::Value::Float(f) => f.to_string(),
                toml::Value::Boolean(b) => b.to_string(),
                other => other.to_string(),
            };
            map.insert(k.clone(), s);
        }
    }
    Ok(map)
}

pub fn save_kv_toml(path: &Path, map: &BTreeMap<String, String>) -> io::Result<()> {
    let mut table = toml::map::Map::new();
    for (k, v) in map {
        table.insert(k.clone(), toml::Value::String(v.clone()));
    }
    let raw = toml::to_string_pretty(&toml::Value::Table(table))
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    atomic_write(path, raw.as_bytes())
}

pub fn personal_override_path(paths: &AlonixPaths, target: &str) -> PathBuf {
    paths.profile_dir.join("overrides").join(format!("{target}.toml"))
}

pub fn machine_override_path(paths: &AlonixPaths, target: &str) -> PathBuf {
    paths
        .profile_dir
        .join("machines")
        .join(&paths.machine_id)
        .join(format!("{target}.toml"))
}

pub fn system_default_path(paths: &AlonixPaths, target: &str) -> PathBuf {
    paths.system_dir.join("defaults").join(format!("{target}.toml"))
}

pub fn pack_settings_path(paths: &AlonixPaths, pack_id: &str, target: &str) -> PathBuf {
    paths
        .packs_dir()
        .join(pack_id)
        .join("settings")
        .join(format!("{target}.toml"))
}

/// Resolves all effective key-value settings for `target` across the 3 zones.
pub fn resolve_target(
    paths: &AlonixPaths,
    state: &ProfileState,
    target: &str,
) -> io::Result<BTreeMap<String, ResolvedValue>> {
    validate_target(target)?;
    let mut resolved: BTreeMap<String, ResolvedValue> = BTreeMap::new();

    // 1. Alonix System defaults
    let sys_map = load_kv_toml(&system_default_path(paths, target))?;
    for (k, v) in sys_map {
        resolved.insert(
            k.clone(),
            ResolvedValue {
                key: k,
                value: v,
                owner: Zone::AlonixSystem,
                conflicting_packs: Vec::new(),
            },
        );
    }

    // 2. Enabled customization packs (ordered by priority, then enable order)
    let mut packs_sorted = state.enabled_packs.clone();
    packs_sorted.sort_by_key(|id| state.pack_priorities.get(id).copied().unwrap_or(100));

    let mut pack_winners: BTreeMap<String, (u32, String, Vec<String>)> = BTreeMap::new();
    for pack_id in &packs_sorted {
        let prio = state.pack_priorities.get(pack_id).copied().unwrap_or(100);
        let pmap = load_kv_toml(&pack_settings_path(paths, pack_id, target))?;
        for (k, v) in pmap {
            let entry = pack_winners
                .entry(k.clone())
                .or_insert_with(|| (prio, v.clone(), Vec::new()));
            if entry.0 == prio {
                entry.2.push(pack_id.clone());
                // Check explicit conflict resolution
                let res_key = format!("{target}.{k}");
                if let Some(chosen) = state.conflict_resolutions.get(&res_key) {
                    if chosen == pack_id {
                        entry.1 = v.clone();
                    }
                } else {
                    entry.1 = v.clone();
                }
            } else if prio > entry.0 {
                *entry = (prio, v.clone(), vec![pack_id.clone()]);
            }
        }
    }

    for (k, (_prio, val, contributors)) in pack_winners {
        let res_key = format!("{target}.{k}");
        let owner_pack = state
            .conflict_resolutions
            .get(&res_key)
            .filter(|c| contributors.contains(c))
            .cloned()
            .unwrap_or_else(|| contributors.last().cloned().unwrap_or_default());
        let conflicts = if contributors.len() > 1
            && !state.conflict_resolutions.contains_key(&res_key)
        {
            contributors
        } else {
            Vec::new()
        };
        resolved.insert(
            k.clone(),
            ResolvedValue {
                key: k,
                value: val,
                owner: Zone::Pack(owner_pack),
                conflicting_packs: conflicts,
            },
        );
    }

    // 3. My Alonix personal overrides
    let personal_map = load_kv_toml(&personal_override_path(paths, target))?;
    for (k, v) in personal_map {
        resolved.insert(
            k.clone(),
            ResolvedValue {
                key: k,
                value: v,
                owner: Zone::MyAlonixPersonal,
                conflicting_packs: Vec::new(),
            },
        );
    }

    // 4. My Alonix machine overrides
    let machine_map = load_kv_toml(&machine_override_path(paths, target))?;
    for (k, v) in machine_map {
        resolved.insert(
            k.clone(),
            ResolvedValue {
                key: k,
                value: v,
                owner: Zone::MyAlonixMachine,
                conflicting_packs: Vec::new(),
            },
        );
    }

    Ok(resolved)
}

pub fn rendered_output_path(paths: &AlonixPaths, target: &str) -> io::Result<PathBuf> {
    match target {
        "kitty" => Ok(paths.config_dir.join("kitty/alonix-theme.conf")),
        "hyprland" => {
            if paths.config_dir.join("hypr/hyprland.lua").exists() {
                Ok(paths.config_dir.join("hypr/edit_here/source/alonix_keybinds.lua"))
            } else {
                Ok(paths.config_dir.join("hypr/edit_here/alonix_keybinds.conf"))
            }
        }
        _ => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("no renderer for target {target}"),
        )),
    }
}

pub fn render_target(
    paths: &AlonixPaths,
    state: &mut ProfileState,
    target: &str,
) -> io::Result<PathBuf> {
    let resolved = resolve_target(paths, state, target)?;
    let out_path = rendered_output_path(paths, target)?;

    let body = match target {
        "kitty" => render_kitty(&resolved),
        "hyprland" => {
            if out_path.extension().and_then(|e| e.to_str()) == Some("lua") {
                render_hyprland_lua(&resolved)
            } else {
                render_hyprland_conf(&resolved)
            }
        }
        _ => unreachable!(),
    };

    atomic_write(&out_path, body.as_bytes())?;
    if target == "kitty" {
        ensure_kitty_include(&paths.config_dir.join("kitty/kitty.conf"))?;
    }

    let hash = fnv1a_hex(body.as_bytes());
    state.applied_checksums.insert(target.to_string(), hash);
    Ok(out_path)
}

fn render_kitty(resolved: &BTreeMap<String, ResolvedValue>) -> String {
    let mut out = String::from("# Generated by Alonix overrides (preserves Matugen kitty-colors.conf)\n");
    for (k, rv) in resolved {
        if rv.owner != Zone::AlonixSystem {
            out.push_str(&format!("{k} {}\n", rv.value));
        }
    }
    out
}

fn render_hyprland_conf(resolved: &BTreeMap<String, ResolvedValue>) -> String {
    let mut out = String::from("# Generated by Alonix (loaded via edit_here; use `alonix set hyprland ...`)\n");
    for (k, rv) in resolved {
        if let Some(combo) = k.strip_prefix("bind.") {
            // Convert "SUPER+T" -> "SUPER, T"
            let parts: Vec<&str> = combo.split('+').map(|s| s.trim()).collect();
            if parts.len() >= 2 {
                let key = parts.last().unwrap();
                let mods = parts[..parts.len() - 1].join(" ");
                out.push_str(&format!("bind = {mods}, {key}, exec, alonix-run {}\n", rv.value));
            }
        } else {
            out.push_str(&format!("# {k} = {}\n", rv.value));
        }
    }
    out
}

fn render_hyprland_lua(resolved: &BTreeMap<String, ResolvedValue>) -> String {
    let mut out = String::from("-- Generated by Alonix (loaded via edit_here; use `alonix set hyprland ...`)\n");
    for (k, rv) in resolved {
        if rv.owner == Zone::AlonixSystem {
            continue; // The maintained session already registers distribution defaults.
        }
        // Key format: bind.<mod_and_key> -> "<dispatcher> <args>" or raw command
        if let Some(combo) = k.strip_prefix("bind.") {
            let safe_combo = combo.replace('"', "\\\"");
            let safe_val = rv.value.replace('"', "\\\"");
            out.push_str(&format!(
                "if hl and hl.bind then\n  hl.unbind(\"{safe_combo}\")\n  hl.bind(\"{safe_combo}\", hl.dsp.exec_cmd(\"{safe_val}\"), {{ description = \"Alonix: {safe_combo}\" }})\nend\n"
            ));
        } else {
            out.push_str(&format!("-- {k} = {}\n", rv.value));
        }
    }
    out
}

fn ensure_kitty_include(kitty_conf: &Path) -> io::Result<()> {
    let include_line = "include alonix-theme.conf";
    let existing = if kitty_conf.exists() {
        fs::read_to_string(kitty_conf)?
    } else {
        String::new()
    };
    if existing.lines().any(|l| l.trim() == include_line) {
        return Ok(());
    }
    let mut updated = existing;
    if !updated.is_empty() && !updated.ends_with('\n') {
        updated.push('\n');
    }
    updated.push_str(include_line);
    updated.push('\n');
    atomic_write(kitty_conf, updated.as_bytes())
}

pub fn fnv1a_hex(data: &[u8]) -> String {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &b in data {
        hash ^= b as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    format!("{hash:016x}")
}
