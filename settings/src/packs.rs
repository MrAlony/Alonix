use crate::adapters::{load_kv_toml, render_target, save_kv_toml, validate_target, SUPPORTED_TARGETS};
use crate::fs_atomic::atomic_write;
use crate::zones::{AlonixPaths, ProfileState};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::Path;
use std::process::Command;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PackManifest {
    pub id: String,
    pub version: String,
    pub author: String,
    pub license: String,
    #[serde(default = "default_required_alonix")]
    pub required_alonix: String,
    #[serde(default)]
    pub data_only: bool,
    #[serde(default)]
    pub settings_affected: Vec<String>,
    #[serde(default)]
    pub dependencies: Vec<String>,
    #[serde(default)]
    pub description: String,
}

fn default_required_alonix() -> String {
    ">=0.1.0".to_string()
}

pub fn load_manifest(pack_dir: &Path) -> io::Result<PackManifest> {
    let manifest_path = pack_dir.join("pack.toml");
    let raw = fs::read_to_string(&manifest_path).map_err(|e| {
        io::Error::new(
            e.kind(),
            format!("failed to read {}: {e}", manifest_path.display()),
        )
    })?;
    let manifest: PackManifest =
        toml::from_str(&raw).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;

    if manifest.id.is_empty()
        || !manifest
            .id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "pack id must be non-empty alphanumeric/hyphen/underscore",
        ));
    }
    Ok(manifest)
}

/// Validates that a data-only pack contains only allowed files and safe values
/// (no executable Lua/shell scripts, no symlinks escaping, no home paths).
pub fn validate_data_only_pack(pack_dir: &Path) -> io::Result<PackManifest> {
    let manifest = load_manifest(pack_dir)?;
    if !manifest.data_only {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!(
                "pack '{}' is not marked data_only=true; executable packs require code review",
                manifest.id
            ),
        ));
    }

    let settings_dir = pack_dir.join("settings");
    if settings_dir.exists() {
        for entry in fs::read_dir(&settings_dir)? {
            let entry = entry?;
            let path = entry.path();
            let meta = fs::symlink_metadata(&path)?;
            if meta.file_type().is_symlink() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("symlinks are forbidden in data-only packs: {}", path.display()),
                ));
            }
            let name = path
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or_default();
            if !name.ends_with(".toml") {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("unexpected non-toml file in pack settings: {name}"),
                ));
            }
            let target = name.trim_end_matches(".toml");
            validate_target(target)?;
            let kv = load_kv_toml(&path)?;
            for (k, v) in &kv {
                if v.contains("/home/") || v.contains("exec-once") || v.contains("hl.dsp") {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("disallowed value in {name} key '{k}': {v}"),
                    ));
                }
            }
        }
    }

    Ok(manifest)
}

pub fn apply_pack(paths: &AlonixPaths, pack_source: &Path) -> io::Result<String> {
    let manifest = validate_data_only_pack(pack_source)?;
    let dest = paths.packs_dir().join(&manifest.id);
    if dest.exists() {
        fs::remove_dir_all(&dest)?;
    }
    copy_dir_clean(pack_source, &dest)?;

    let mut state = ProfileState::load(&paths.profile_state_file())?;
    if !state.enabled_packs.contains(&manifest.id) {
        state.enabled_packs.push(manifest.id.clone());
    }
    state.pack_priorities.entry(manifest.id.clone()).or_insert(100);

    for target in SUPPORTED_TARGETS {
        render_target(paths, &mut state, target)?;
    }
    state.save(&paths.profile_state_file())?;

    Ok(format!(
        "Applied pack '{}' v{} ({})",
        manifest.id, manifest.version, manifest.license
    ))
}

pub fn disable_pack(paths: &AlonixPaths, pack_id: &str, remove_files: bool) -> io::Result<String> {
    let mut state = ProfileState::load(&paths.profile_state_file())?;
    state.enabled_packs.retain(|id| id != pack_id);

    if remove_files {
        let dest = paths.packs_dir().join(pack_id);
        if dest.exists() {
            fs::remove_dir_all(&dest)?;
        }
    }

    for target in SUPPORTED_TARGETS {
        render_target(paths, &mut state, target)?;
    }
    state.save(&paths.profile_state_file())?;

    let verb = if remove_files { "Removed" } else { "Disabled" };
    Ok(format!("{verb} pack '{pack_id}' and re-rendered targets."))
}

pub fn list_packs(paths: &AlonixPaths) -> io::Result<Vec<(PackManifest, bool)>> {
    let state = ProfileState::load(&paths.profile_state_file())?;
    let mut out = Vec::new();
    let dir = paths.packs_dir();
    if !dir.exists() {
        return Ok(out);
    }
    for entry in fs::read_dir(&dir)? {
        let entry = entry?;
        let p = entry.path();
        if p.is_dir() && p.join("pack.toml").exists() {
            if let Ok(m) = load_manifest(&p) {
                let enabled = state.enabled_packs.contains(&m.id);
                out.push((m, enabled));
            }
        }
    }
    Ok(out)
}

/// Clean Share Export: builds an exportable data-only pack from an allowlist
/// into a fresh directory with fresh Git history, scanning for private values.
pub fn export_clean_pack(
    paths: &AlonixPaths,
    pack_id: &str,
    target: &str,
    out_dir: &Path,
    author: &str,
) -> io::Result<String> {
    validate_target(target)?;
    let override_file = crate::adapters::personal_override_path(paths, target);
    let kv = load_kv_toml(&override_file)?;
    if kv.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            format!("no personal overrides found for target '{target}'"),
        ));
    }

    // Scan for home paths, private markers, or device identifiers
    let home = std::env::var("HOME").unwrap_or_default();
    let mut clean_kv = BTreeMap::new();
    for (k, v) in kv {
        if (!home.is_empty() && v.contains(&home))
            || v.contains("/home/")
            || v.contains("PRIVATE")
            || v.contains("SECRET")
            || v.contains("0000:")
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("export blocked: key '{k}' contains private/host-specific value"),
            ));
        }
        clean_kv.insert(k, v);
    }

    if out_dir.exists() {
        fs::remove_dir_all(out_dir)?;
    }
    fs::create_dir_all(out_dir.join("settings"))?;

    let manifest = PackManifest {
        id: pack_id.to_string(),
        version: "0.1.0".to_string(),
        author: author.to_string(),
        license: "MIT".to_string(),
        required_alonix: ">=0.1.0".to_string(),
        data_only: true,
        settings_affected: vec![target.to_string()],
        dependencies: Vec::new(),
        description: format!("Exported Alonix {target} customization pack"),
    };
    let manifest_raw = toml::to_string_pretty(&manifest)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    atomic_write(&out_dir.join("pack.toml"), manifest_raw.as_bytes())?;
    save_kv_toml(
        &out_dir.join("settings").join(format!("{target}.toml")),
        &clean_kv,
    )?;

    // Initialize fresh Git history in the export directory
    run_git_cmd(out_dir, &["init", "-b", "main"])?;
    run_git_cmd(out_dir, &["config", "user.name", author])?;
    run_git_cmd(out_dir, &["config", "user.email", "share@alonix.local"])?;
    run_git_cmd(out_dir, &["add", "-A"])?;
    run_git_cmd(
        out_dir,
        &["commit", "-m", &format!("Export clean pack {pack_id}")],
    )?;

    let diff_preview = run_git_cmd(out_dir, &["show", "--stat", "--patch", "HEAD"])?;
    Ok(diff_preview)
}

fn copy_dir_clean(src: &Path, dst: &Path) -> io::Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let name = entry.file_name();
        if name == ".git" {
            continue;
        }
        let sp = entry.path();
        let dp = dst.join(&name);
        let meta = fs::symlink_metadata(&sp)?;
        if meta.file_type().is_symlink() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("symlink not permitted in pack: {}", sp.display()),
            ));
        } else if meta.is_dir() {
            copy_dir_clean(&sp, &dp)?;
        } else {
            fs::copy(&sp, &dp)?;
        }
    }
    Ok(())
}

fn run_git_cmd(dir: &Path, args: &[&str]) -> io::Result<String> {
    let output = Command::new("git").arg("-C").arg(dir).args(args).output()?;
    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr);
        return Err(io::Error::new(
            io::ErrorKind::Other,
            format!("git {} failed: {}", args.join(" "), err.trim()),
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}
