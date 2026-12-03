use crate::adapters::{render_target, SUPPORTED_TARGETS};
use crate::zones::{AlonixPaths, ProfileState};
use std::io;
use std::process::Command;

#[derive(Debug)]
pub struct SourceStatus {
    pub origin: &'static str,
    pub available: bool,
    pub packages: Vec<String>,
    pub detail: String,
}

pub fn check_updates() -> Vec<SourceStatus> {
    let mut results = Vec::new();

    // 1. Alonix Release Source (independent of Arch core/extra)
    results.push(check_alonix_release_source());

    // 2. Arch repository packages (via checkupdates / pacman -Qu)
    results.push(check_arch_updates());

    // 3. Third-party / AUR (only if paru is installed; optional)
    if Command::new("which").arg("paru").output().map(|o| o.status.success()).unwrap_or(false) {
        results.push(SourceStatus {
            origin: "Third-Party / AUR (paru)",
            available: true,
            packages: Vec::new(),
            detail: "Opt-in AUR source available via `paru -Qua`.".to_string(),
        });
    } else {
        results.push(SourceStatus {
            origin: "Third-Party / AUR",
            available: false,
            packages: Vec::new(),
            detail: "No third-party AUR helper configured.".to_string(),
        });
    }

    results
}

fn alonix_repo_server() -> Option<String> {
    if std::path::Path::new("/etc/alonix/repo-pending").exists() {
        return None;
    }
    let conf = std::fs::read_to_string("/etc/pacman.conf").ok()?;
    let mut in_alonix = false;
    for line in conf.lines() {
        let t = line.trim();
        if t.starts_with('[') && t.ends_with(']') {
            in_alonix = t == "[alonix-lab]" || t == "[alonix]";
            continue;
        }
        if in_alonix && !t.starts_with('#') {
            if let Some(rest) = t.strip_prefix("Server") {
                if let Some(url) = rest.trim_start().strip_prefix('=') {
                    return Some(url.trim().to_string());
                }
            }
        }
    }
    None
}

fn check_alonix_release_source() -> SourceStatus {
    let Some(server) = alonix_repo_server() else {
        return SourceStatus {
            origin: "Alonix Release Source",
            available: false,
            packages: Vec::new(),
            detail: "Alonix update source is not configured (/etc/alonix/repo-pending). Configure [alonix-lab] in /etc/pacman.conf or apply the offline repair bundle.".to_string(),
        };
    };

    if server.starts_with("http://") || server.starts_with("https://") {
        let probe_url = format!("{}/alonix-lab.db", server.trim_end_matches('/'));
        let probe = Command::new("curl")
            .args(["-fsSI", "--max-time", "8", &probe_url])
            .output();
        match probe {
            Ok(o) if o.status.success() => {}
            Ok(o) => {
                let err = String::from_utf8_lossy(&o.stderr).trim().to_string();
                return SourceStatus {
                    origin: "Alonix Release Source",
                    available: false,
                    packages: Vec::new(),
                    detail: format!("Alonix endpoint unreachable ({server}): {err}. Connect to Wi-Fi or retry."),
                };
            }
            Err(e) => {
                return SourceStatus {
                    origin: "Alonix Release Source",
                    available: false,
                    packages: Vec::new(),
                    detail: format!("Failed to reach Alonix endpoint ({server}): {e}"),
                };
            }
        }
    }

    let out = Command::new("checkupdates").output().or_else(|_| Command::new("pacman").arg("-Qu").output());
    let alonix_pkgs: Vec<String> = match out {
        Ok(o) if o.status.success() || o.status.code() == Some(2) => String::from_utf8_lossy(&o.stdout)
            .lines()
            .map(|l| l.trim().to_string())
            .filter(|l| l.starts_with("alonix-"))
            .collect(),
        _ => Vec::new(),
    };

    SourceStatus {
        origin: "Alonix Release Source",
        available: true,
        packages: alonix_pkgs,
        detail: format!("Signed Alonix endpoint reachable: {server}"),
    }
}

fn check_arch_updates() -> SourceStatus {
    // Prefer `checkupdates` (non-invasive); fall back to `pacman -Qu`
    let out = Command::new("checkupdates").output().or_else(|_| {
        Command::new("pacman").arg("-Qu").output()
    });

    match out {
        Ok(o) if o.status.success() || o.status.code() == Some(2) => {
            let stdout = String::from_utf8_lossy(&o.stdout);
            let pkgs: Vec<String> = stdout
                .lines()
                .map(|l| l.trim().to_string())
                .filter(|l| !l.is_empty() && !l.starts_with("alonix-"))
                .collect();
            SourceStatus {
                origin: "Arch Repositories (core/extra)",
                available: true,
                packages: pkgs,
                detail: "Arch repository check succeeded.".to_string(),
            }
        }
        Ok(o) => {
            let stderr = String::from_utf8_lossy(&o.stderr).trim().to_string();
            SourceStatus {
                origin: "Arch Repositories (core/extra)",
                available: false,
                packages: Vec::new(),
                detail: if stderr.is_empty() {
                    "Arch update check failed. Recovery: retry `sudo pacman -Sy`, inspect `/etc/pacman.conf`, or check Wi-Fi.".to_string()
                } else {
                    format!("{stderr} | Recovery: retry, inspect repo signature/network, or restore prior checkpoint.")
                },
            }
        }
        Err(e) => SourceStatus {
            origin: "Arch Repositories (core/extra)",
            available: false,
            packages: Vec::new(),
            detail: format!("Failed to invoke pacman/checkupdates: {e}"),
        },
    }
}

pub fn apply_system_updates(paths: &AlonixPaths) -> io::Result<String> {
    if alonix_repo_server().is_none() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            "Alonix release source is not configured (/etc/alonix/repo-pending). Configure [alonix-lab] or apply offline repair first.",
        ));
    }
    if std::path::Path::new("/var/lib/pacman/db.lck").exists() {
        return Err(io::Error::new(
            io::ErrorKind::WouldBlock,
            "Package manager is busy (/var/lib/pacman/db.lck exists). Wait for the other operation to finish or remove a stale lock.",
        ));
    }
    let status = Command::new("sudo")
        .args(["pacman", "-Syu", "--noconfirm"])
        .status()?;

    if !status.success() {
        return Err(io::Error::new(
            io::ErrorKind::Other,
            "pacman -Syu failed (signature, network, or conflict). Recovery: inspect `/var/log/pacman.log`, retry, or restore BTRFS snapshot / `My Alonix` checkpoint.",
        ));
    }

    // Invoke the newly upgraded /usr/bin/alonix binary if present so new sync/render logic runs.
    if std::path::Path::new("/usr/bin/alonix").exists() {
        let sync_status = Command::new("/usr/bin/alonix").arg("sync-system").status()?;
        if !sync_status.success() {
            return Err(io::Error::new(
                io::ErrorKind::Other,
                "post-upgrade `alonix sync-system` failed",
            ));
        }
        return Ok("System packages upgraded via pacman and newly installed Alonix synced release-owned files & re-rendered targets (preserving My Alonix overrides).".to_string());
    }

    // Fallback: in-process sync and render
    let mut state = ProfileState::load(&paths.profile_state_file())?;
    let synced = crate::git_profile::sync_system_owned_files(paths, &mut state)?;
    for target in SUPPORTED_TARGETS {
        render_target(paths, &mut state, target)?;
    }
    state.save(&paths.profile_state_file())?;

    Ok(format!("System packages upgraded via pacman, {synced} release-owned files synced, and Alonix targets re-rendered (preserving My Alonix overrides)."))
}
