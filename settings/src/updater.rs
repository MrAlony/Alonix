use crate::adapters::{render_target, SUPPORTED_TARGETS};
use crate::zones::{AlonixPaths, ProfileState};
use serde::Serialize;
use std::io;
use std::process::Command;

#[derive(Debug, Serialize)]
pub struct SourceStatus {
    pub origin: &'static str,
    pub available: bool,
    pub packages: Vec<String>,
    pub detail: String,
}

#[derive(Debug, Serialize)]
pub struct UpdateCheckReport {
    pub sources: Vec<SourceStatus>,
    pub connectivity: String,
    pub db_locked: bool,
    pub repo_pending: bool,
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

pub fn check_updates_report() -> UpdateCheckReport {
    let sources = check_updates();
    let conn_out = Command::new("nmcli")
        .args(["networking", "connectivity", "check"])
        .output();
    let connectivity = match conn_out {
        Ok(o) if o.status.success() => String::from_utf8_lossy(&o.stdout).trim().to_lowercase(),
        _ => "unknown".to_string(),
    };
    let db_locked = std::path::Path::new("/var/lib/pacman/db.lck").exists();
    let repo_pending = std::path::Path::new("/etc/alonix/repo-pending").exists();
    UpdateCheckReport {
        sources,
        connectivity,
        db_locked,
        repo_pending,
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

    let user = std::env::var("USER").ok().filter(|u| !u.is_empty() && u != "root");
    let status = if unsafe { libc::geteuid() } == 0 {
        return apply_updates_privileged(user.as_deref(), Some(paths));
    } else {
        let mut cmd = Command::new("pkexec");
        cmd.arg("/usr/bin/alonix").arg("apply-updates");
        if let Some(ref u) = user {
            cmd.args(["--user", u]);
        }
        cmd.status()?
    };

    if status.code() == Some(126) || status.code() == Some(127) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Authorization was cancelled or dismissed.",
        ));
    }
    if !status.success() {
        return Err(io::Error::new(
            io::ErrorKind::Other,
            format!("Privileged update failed (exit {}). Inspect `/var/log/pacman.log` and retry.", status.code().unwrap_or(1)),
        ));
    }
    Ok("System packages upgraded and Alonix profile synced (preserving My Alonix overrides).".to_string())
}

pub fn apply_updates_privileged(user: Option<&str>, paths: Option<&AlonixPaths>) -> io::Result<String> {
    if unsafe { libc::geteuid() } != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "apply-updates must run as root (via pkexec or sudo).",
        ));
    }
    if alonix_repo_server().is_none() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            "Alonix release source is not configured (/etc/alonix/repo-pending).",
        ));
    }
    if std::path::Path::new("/var/lib/pacman/db.lck").exists() {
        return Err(io::Error::new(
            io::ErrorKind::WouldBlock,
            "Package manager is busy (/var/lib/pacman/db.lck exists).",
        ));
    }

    let status = Command::new("pacman")
        .args(["-Syu", "--noconfirm"])
        .status()?;

    if !status.success() {
        return Err(io::Error::new(
            io::ErrorKind::Other,
            "pacman -Syu failed (signature, network, or conflict). Recovery: inspect `/var/log/pacman.log`, retry, or restore BTRFS snapshot / `My Alonix` checkpoint.",
        ));
    }

    if let Some(u) = user.filter(|u| !u.is_empty() && *u != "root") {
        let sync_status = Command::new("su")
            .args(["-", u, "-c", "/usr/bin/alonix sync-system"])
            .status()?;
        if !sync_status.success() {
            return Err(io::Error::new(
                io::ErrorKind::Other,
                format!("post-upgrade `alonix sync-system` failed for user `{u}`"),
            ));
        }
        return Ok(format!("System packages upgraded and Alonix synced release-owned files for `{u}` (preserving My Alonix overrides)."));
    }

    if let Some(p) = paths {
        let mut state = ProfileState::load(&p.profile_state_file())?;
        let synced = crate::git_profile::sync_system_owned_files(p, &mut state)?;
        for target in SUPPORTED_TARGETS {
            render_target(p, &mut state, target)?;
        }
        state.save(&p.profile_state_file())?;
        return Ok(format!("System packages upgraded via pacman, {synced} release-owned files synced, and Alonix targets re-rendered."));
    }

    Ok("System packages upgraded via pacman.".to_string())
}
