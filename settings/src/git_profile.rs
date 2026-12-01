use crate::adapters::{render_target, SUPPORTED_TARGETS};
use crate::fs_atomic::atomic_write;
use crate::zones::{AlonixPaths, ProfileState};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Command;

fn run_git(dir: &Path, args: &[&str]) -> io::Result<String> {
    let output = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .output()?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(io::Error::new(
            io::ErrorKind::Other,
            format!("git {} failed: {}", args.join(" "), stderr.trim()),
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}

pub fn init_profile(paths: &AlonixPaths) -> io::Result<()> {
    fs::create_dir_all(paths.profile_dir.join("overrides"))?;
    fs::create_dir_all(paths.profile_dir.join("machines").join(&paths.machine_id))?;

    // Seed missing desktop configs, wallpapers, and user_scripts from /usr/share/alonix/skel/
    let skel_root = paths.system_dir.join("skel");
    if skel_root.exists() {
        if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
            seed_missing_dir(&skel_root, &home)?;
            let theme_img = home.join(".config/dusky/settings/dusky_theme/current_image");
            if let Ok(raw) = fs::read_to_string(&theme_img) {
                if raw.contains("$HOME") {
                    let expanded = raw.replace("$HOME", &home.to_string_lossy());
                    let _ = atomic_write(&theme_img, expanded.as_bytes());
                }
            }
        }
    }

    if !paths.profile_dir.join(".git").exists() {
        run_git(&paths.profile_dir, &["init", "-b", "main"])?;
        run_git(&paths.profile_dir, &["config", "user.name", "Alonix User"])?;
        run_git(
            &paths.profile_dir,
            &["config", "user.email", "user@alonix.local"],
        )?;
        atomic_write(
            &paths.profile_dir.join(".gitignore"),
            b"*.lock\n*.tmp.*\n",
        )?;
        let mut state = ProfileState::load(&paths.profile_state_file())?;
        for t in SUPPORTED_TARGETS {
            let _ = render_target(paths, &mut state, t);
        }
        state.save(&paths.profile_state_file())?;
        run_git(&paths.profile_dir, &["add", "-A"])?;
        run_git(
            &paths.profile_dir,
            &["commit", "-m", "Initialize My Alonix profile"],
        )?;
    }
    Ok(())
}

fn seed_missing_dir(src: &Path, dst: &Path) -> io::Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let sp = entry.path();
        let dp = dst.join(entry.file_name());
        let meta = fs::symlink_metadata(&sp)?;
        if meta.file_type().is_symlink() {
            if !dp.exists() && fs::symlink_metadata(&dp).is_err() {
                let target = fs::read_link(&sp)?;
                std::os::unix::fs::symlink(target, &dp)?;
            }
        } else if meta.is_dir() {
            seed_missing_dir(&sp, &dp)?;
        } else if !dp.exists() {
            fs::copy(&sp, &dp)?;
            fs::set_permissions(&dp, meta.permissions())?;
        }
    }
    Ok(())
}

pub fn commit_profile(paths: &AlonixPaths, message: &str) -> io::Result<String> {
    init_profile(paths)?;
    run_git(&paths.profile_dir, &["add", "-A"])?;
    let status = run_git(&paths.profile_dir, &["status", "--porcelain"])?;
    if status.trim().is_empty() {
        return Ok("No changes to commit in My Alonix.".to_string());
    }
    run_git(&paths.profile_dir, &["commit", "-m", message])?;
    let rev = run_git(&paths.profile_dir, &["rev-parse", "--short", "HEAD"])?;
    Ok(format!("Committed My Alonix revision {}", rev.trim()))
}

pub fn profile_history(paths: &AlonixPaths, count: usize) -> io::Result<String> {
    init_profile(paths)?;
    let n = format!("-n{count}");
    run_git(&paths.profile_dir, &["log", "--oneline", &n])
}

pub fn profile_diff(paths: &AlonixPaths) -> io::Result<String> {
    init_profile(paths)?;
    run_git(&paths.profile_dir, &["diff", "HEAD"])
}

pub fn restore_profile(
    paths: &AlonixPaths,
    rev: &str,
    target: Option<&str>,
) -> io::Result<String> {
    init_profile(paths)?;

    let rel_paths: Vec<String> = match target {
        Some(t) => vec![format!("overrides/{t}.toml")],
        None => vec!["overrides".to_string(), "profile.toml".to_string()],
    };

    // Detect uncommitted/later overlapping edits before restoring
    let dirty = run_git(&paths.profile_dir, &["status", "--porcelain"])?;
    let mut warnings = Vec::new();
    if !dirty.trim().is_empty() {
        warnings.push(format!(
            "Uncommitted edits exist in My Alonix:\n{}",
            dirty.trim()
        ));
    }

    let mut args = vec!["checkout", rev, "--"];
    let refs: Vec<&str> = rel_paths.iter().map(|s| s.as_str()).collect();
    args.extend(refs);
    run_git(&paths.profile_dir, &args)?;

    let mut state = ProfileState::load(&paths.profile_state_file())?;
    if let Some(t) = target {
        render_target(paths, &mut state, t)?;
    } else {
        for t in SUPPORTED_TARGETS {
            render_target(paths, &mut state, t)?;
        }
    }
    state.save(&paths.profile_state_file())?;

    let mut msg = format!("Restored My Alonix from {rev}");
    if let Some(t) = target {
        msg.push_str(&format!(" (target: {t})"));
    }
    if !warnings.is_empty() {
        msg.push('\n');
        msg.push_str(&warnings.join("\n"));
    }
    Ok(msg)
}

pub fn sync_profile(
    paths: &AlonixPaths,
    remote: Option<&str>,
    confirm_push: bool,
) -> io::Result<String> {
    init_profile(paths)?;
    if let Some(url) = remote {
        let remotes = run_git(&paths.profile_dir, &["remote"])?;
        if remotes.lines().any(|r| r.trim() == "origin") {
            run_git(&paths.profile_dir, &["remote", "set-url", "origin", url])?;
        } else {
            run_git(&paths.profile_dir, &["remote", "add", "origin", url])?;
        }
    }

    let files = run_git(&paths.profile_dir, &["ls-files"])?;
    if !confirm_push {
        return Ok(format!(
            "Outgoing My Alonix preview (pass --confirm-push to push):\n{}",
            files.trim()
        ));
    }

    run_git(&paths.profile_dir, &["push", "-u", "origin", "main"])?;
    Ok("Pushed My Alonix to origin/main.".to_string())
}
