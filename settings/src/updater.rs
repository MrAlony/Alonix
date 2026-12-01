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

    // 1. Alonix repository packages (via pacman -Qu on alonix-* or checkupdates)
    results.push(check_pacman_updates());

    // 2. Third-party / AUR (only if paru is installed; optional)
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

fn check_pacman_updates() -> SourceStatus {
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
                .filter(|l| !l.is_empty())
                .collect();
            SourceStatus {
                origin: "Arch & Alonix Repositories (pacman)",
                available: true,
                packages: pkgs,
                detail: "Repository check succeeded.".to_string(),
            }
        }
        Ok(o) => {
            let stderr = String::from_utf8_lossy(&o.stderr).trim().to_string();
            SourceStatus {
                origin: "Arch & Alonix Repositories (pacman)",
                available: false,
                packages: Vec::new(),
                detail: if stderr.is_empty() {
                    "Update check failed. Recovery: retry `sudo pacman -Sy`, inspect `/etc/pacman.conf`, or restore previous package cache.".to_string()
                } else {
                    format!("{stderr} | Recovery: retry, inspect repo signature/network, or restore prior checkpoint.")
                },
            }
        }
        Err(e) => SourceStatus {
            origin: "Arch & Alonix Repositories (pacman)",
            available: false,
            packages: Vec::new(),
            detail: format!("Failed to invoke pacman/checkupdates: {e}"),
        },
    }
}

pub fn apply_system_updates(paths: &AlonixPaths) -> io::Result<String> {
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
