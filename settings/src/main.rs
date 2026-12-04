mod adapters;
mod fs_atomic;
mod git_profile;
mod installer;
mod packs;
mod updater;
mod zones;

use adapters::{
    load_kv_toml, machine_override_path, personal_override_path, render_target, resolve_target,
    save_kv_toml, validate_target, SUPPORTED_TARGETS,
};
use clap::{Parser, Subcommand};
use fs_atomic::FlockGuard;
use git_profile::{
    commit_profile, init_profile, profile_diff, profile_history, restore_profile, sync_profile,
};
use packs::{apply_pack, disable_pack, export_clean_pack, list_packs};
use std::io::Read;
use std::path::PathBuf;
use updater::{apply_system_updates, apply_updates_privileged, check_updates, check_updates_report};
use zones::{AlonixPaths, ProfileState};

#[derive(Parser)]
#[command(name = "alonix", version, about = "Alonix 3-zone settings, My Alonix Git history, and pack manager")]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Initialize My Alonix profile repository
    Init,
    /// Show effective value, owning zone, and pack conflicts ("Why this value?")
    Why {
        target: String,
        key: Option<String>,
    },
    /// Set a personal or machine override in My Alonix and render target
    Set {
        target: String,
        key: String,
        value: String,
        #[arg(long)]
        machine: bool,
    },
    /// Remove a personal or machine override ("Use default")
    Unset {
        target: String,
        key: String,
        #[arg(long)]
        machine: bool,
    },
    /// Render managed configuration files from 3-zone state
    Render {
        target: Option<String>,
    },
    /// Sync release-owned files from /usr/share/alonix/skel and re-render targets
    SyncSystem,
    /// Commit current My Alonix changes to local Git history
    Commit {
        #[arg(short, long)]
        message: String,
    },
    /// Show My Alonix commit history
    History {
        #[arg(short = 'n', long, default_value_t = 15)]
        count: usize,
    },
    /// Show uncommitted diff in My Alonix
    Diff,
    /// Restore My Alonix from a Git revision
    Restore {
        rev: String,
        #[arg(long)]
        target: Option<String>,
    },
    /// Preview or push My Alonix to a private Git remote
    Sync {
        #[arg(long)]
        remote: Option<String>,
        #[arg(long)]
        confirm_push: bool,
    },
    /// Manage customization packs
    Pack {
        #[command(subcommand)]
        action: PackCommands,
    },
    /// Export a clean, shareable data-only pack with fresh Git history
    Export {
        #[arg(long)]
        pack_id: String,
        #[arg(long)]
        target: String,
        #[arg(long)]
        out: PathBuf,
        #[arg(long, default_value = "Alonix Contributor")]
        author: String,
    },
    /// Check or apply updates from Arch, Alonix, and optional third-party sources
    Update {
        #[arg(long)]
        apply: bool,
        #[arg(long)]
        json: bool,
    },
    /// Privileged update execution backend (invoked via pkexec or root)
    ApplyUpdates {
        #[arg(long)]
        user: Option<String>,
    },
    /// Rust storage discovery, planning, and installation backend
    InstallBackend {
        #[command(subcommand)]
        action: InstallBackendCommands,
    },
    /// Show Alonix version, channel, build revision, and 3-zone profile status
    Status,
    /// Generate a read-only, privacy-redacted support report for bug reproduction
    SupportReport {
        #[arg(long)]
        raw: bool,
    },
}

#[derive(Subcommand)]
enum InstallBackendCommands {
    /// Inspect disks and detect existing Alonix installations
    Inspect {
        #[arg(long)]
        json: bool,
    },
    /// Build a verified byte-level storage plan
    Plan {
        #[arg(long)]
        mode: String,
        #[arg(long)]
        disk: String,
        #[arg(long)]
        root_part: Option<String>,
        #[arg(long)]
        efi_part: Option<String>,
        #[arg(long)]
        shrink_btrfs_part: Option<String>,
        #[arg(long)]
        shrink_by: Option<String>,
        #[arg(long)]
        create_part_size: Option<String>,
        #[arg(long)]
        efi_size: Option<String>,
        #[arg(long)]
        out: Option<PathBuf>,
    },
    /// Execute a verified install plan with JSON progress events
    Execute {
        #[arg(long)]
        plan: PathBuf,
        #[arg(long)]
        username: String,
        #[arg(long)]
        hostname: String,
        #[arg(long)]
        password_stdin: bool,
        #[arg(long)]
        offline_repo: Option<PathBuf>,
        #[arg(long)]
        keyring: PathBuf,
        #[arg(long)]
        repo_url: Option<String>,
    },
}

#[derive(Subcommand)]
enum PackCommands {
    Apply { path: PathBuf },
    Disable { id: String },
    Remove { id: String },
    List,
}

fn main() {
    if let Err(e) = run() {
        eprintln!("alonix error: {e}");
        std::process::exit(1);
    }
}

fn run() -> std::io::Result<()> {
    let cli = Cli::parse();
    let paths = AlonixPaths::discover()?;

    match cli.command {
        Commands::Init => {
            let _lock = FlockGuard::acquire(&paths.lock_file())?;
            init_profile(&paths)?;
            println!("Initialized My Alonix at {}", paths.profile_dir.display());
        }
        Commands::Why { target, key } => {
            let state = ProfileState::load(&paths.profile_state_file())?;
            let resolved = resolve_target(&paths, &state, &target)?;
            if let Some(k) = key {
                if let Some(rv) = resolved.get(&k) {
                    println!("{} = {}  [owner: {}]", rv.key, rv.value, rv.owner);
                    if !rv.conflicting_packs.is_empty() {
                        println!("  conflicting packs: {}", rv.conflicting_packs.join(", "));
                    }
                } else {
                    println!("{k}: <unset> (App-managed or default)");
                }
            } else {
                for rv in resolved.values() {
                    println!("{} = {}  [owner: {}]", rv.key, rv.value, rv.owner);
                }
            }
        }
        Commands::Set {
            target,
            key,
            value,
            machine,
        } => {
            validate_target(&target)?;
            let _lock = FlockGuard::acquire(&paths.lock_file())?;
            init_profile(&paths)?;

            let file = if machine {
                machine_override_path(&paths, &target)
            } else {
                personal_override_path(&paths, &target)
            };
            let mut map = load_kv_toml(&file)?;
            map.insert(key.clone(), value.clone());
            save_kv_toml(&file, &map)?;

            let mut state = ProfileState::load(&paths.profile_state_file())?;
            let out = render_target(&paths, &mut state, &target)?;
            state.save(&paths.profile_state_file())?;
            println!("Set {target}.{key} = {value} -> rendered {}", out.display());
        }
        Commands::Unset {
            target,
            key,
            machine,
        } => {
            validate_target(&target)?;
            let _lock = FlockGuard::acquire(&paths.lock_file())?;
            init_profile(&paths)?;

            let file = if machine {
                machine_override_path(&paths, &target)
            } else {
                personal_override_path(&paths, &target)
            };
            let mut map = load_kv_toml(&file)?;
            map.remove(&key);
            save_kv_toml(&file, &map)?;

            let mut state = ProfileState::load(&paths.profile_state_file())?;
            let out = render_target(&paths, &mut state, &target)?;
            state.save(&paths.profile_state_file())?;
            println!("Unset {target}.{key} -> rendered {}", out.display());
        }
        Commands::Render { target } => {
            let _lock = FlockGuard::acquire(&paths.lock_file())?;
            let mut state = ProfileState::load(&paths.profile_state_file())?;
            if let Some(t) = target {
                let out = render_target(&paths, &mut state, &t)?;
                println!("Rendered {}", out.display());
            } else {
                for t in SUPPORTED_TARGETS {
                    let out = render_target(&paths, &mut state, t)?;
                    println!("Rendered {}", out.display());
                }
            }
            state.save(&paths.profile_state_file())?;
        }
        Commands::SyncSystem => {
            let _lock = FlockGuard::acquire(&paths.lock_file())?;
            let mut state = ProfileState::load(&paths.profile_state_file())?;
            let synced = git_profile::sync_system_owned_files(&paths, &mut state)?;
            for t in SUPPORTED_TARGETS {
                render_target(&paths, &mut state, t)?;
            }
            state.save(&paths.profile_state_file())?;
            println!("Synced {synced} release-owned files and re-rendered targets.");
        }
        Commands::Commit { message } => {
            let _lock = FlockGuard::acquire(&paths.lock_file())?;
            println!("{}", commit_profile(&paths, &message)?);
        }
        Commands::History { count } => {
            print!("{}", profile_history(&paths, count)?);
        }
        Commands::Diff => {
            print!("{}", profile_diff(&paths)?);
        }
        Commands::Restore { rev, target } => {
            let _lock = FlockGuard::acquire(&paths.lock_file())?;
            println!("{}", restore_profile(&paths, &rev, target.as_deref())?);
        }
        Commands::Sync {
            remote,
            confirm_push,
        } => {
            let _lock = FlockGuard::acquire(&paths.lock_file())?;
            println!("{}", sync_profile(&paths, remote.as_deref(), confirm_push)?);
        }
        Commands::Pack { action } => {
            let _lock = FlockGuard::acquire(&paths.lock_file())?;
            init_profile(&paths)?;
            match action {
                PackCommands::Apply { path } => println!("{}", apply_pack(&paths, &path)?),
                PackCommands::Disable { id } => println!("{}", disable_pack(&paths, &id, false)?),
                PackCommands::Remove { id } => println!("{}", disable_pack(&paths, &id, true)?),
                PackCommands::List => {
                    for (m, enabled) in list_packs(&paths)? {
                        let status = if enabled { "enabled" } else { "disabled" };
                        println!("{} v{} [{}] - {}", m.id, m.version, status, m.description);
                    }
                }
            }
        }
        Commands::Export {
            pack_id,
            target,
            out,
            author,
        } => {
            let diff = export_clean_pack(&paths, &pack_id, &target, &out, &author)?;
            println!("Exported clean pack '{pack_id}' to {}", out.display());
            println!("{diff}");
        }
        Commands::Update { apply, json } => {
            if apply {
                println!("{}", apply_system_updates(&paths)?);
            } else if json {
                let report = check_updates_report();
                println!(
                    "{}",
                    serde_json::to_string_pretty(&report)
                        .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?
                );
            } else {
                for src in check_updates() {
                    println!(
                        "[{}] available={} | {}",
                        src.origin, src.available, src.detail
                    );
                    for pkg in src.packages {
                        println!("  - {pkg}");
                    }
                }
            }
        }
        Commands::ApplyUpdates { user } => {
            println!("{}", apply_updates_privileged(user.as_deref(), Some(&paths))?);
        }
        Commands::InstallBackend { action } => match action {
            InstallBackendCommands::Inspect { json } => {
                let report = installer::inspect_system()?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&report)
                            .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?
                    );
                } else {
                    println!("UEFI={} live_disk={}", report.uefi, report.live_disk);
                    for d in &report.disks {
                        println!("Disk {} ({}, {})", d.path, d.model, installer::fmt_size(d.size));
                    }
                    for a in &report.detected_alonix {
                        println!(
                            "Detected Alonix {} on {} (EFI={}, ambiguous={}): {}",
                            a.version, a.root_part, a.efi_part, a.ambiguous, a.reason
                        );
                    }
                }
            }
            InstallBackendCommands::Plan {
                mode,
                disk,
                root_part,
                efi_part,
                shrink_btrfs_part,
                shrink_by,
                create_part_size,
                efi_size,
                out,
            } => {
                let plan = installer::build_plan(
                    &mode,
                    &disk,
                    root_part.as_deref(),
                    efi_part.as_deref(),
                    shrink_btrfs_part.as_deref(),
                    shrink_by.as_deref(),
                    create_part_size.as_deref(),
                    efi_size.as_deref(),
                )?;
                let txt = serde_json::to_string_pretty(&plan)
                    .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?;
                if let Some(out_path) = out {
                    std::fs::write(&out_path, &txt)?;
                }
                println!("{txt}");
            }
            InstallBackendCommands::Execute {
                plan,
                username,
                hostname,
                password_stdin,
                offline_repo,
                keyring,
                repo_url,
            } => {
                let mut pw = String::new();
                if password_stdin {
                    std::io::stdin().read_to_string(&mut pw)?;
                    pw = pw.trim_end_matches(&['\r', '\n'][..]).to_string();
                }
                if pw.is_empty() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidInput,
                        "Non-empty password via --password-stdin is required",
                    ));
                }
                installer::execute_plan(
                    &plan,
                    &username,
                    &hostname,
                    &pw,
                    offline_repo.as_deref(),
                    &keyring,
                    repo_url.as_deref(),
                )?;
            }
        },
        Commands::Status => {
            let build_info = std::fs::read_to_string(paths.system_dir.join("build-info"))
                .unwrap_or_else(|_| "ALONIX_VERSION=dev\nALONIX_CHANNEL=local\nALONIX_REVISION=unknown\n".to_string());
            println!("=== Alonix Build Identity ===");
            print!("{build_info}");
            println!("Profile: {}", paths.profile_dir.display());
            println!("Host ID: {}", paths.machine_id);
        }
        Commands::SupportReport { raw } => {
            let mut report = String::new();
            report.push_str("=== Alonix Support Report (Read-Only) ===\n");
            let build_info = std::fs::read_to_string(paths.system_dir.join("build-info"))
                .unwrap_or_else(|_| "ALONIX_VERSION=dev\nALONIX_CHANNEL=local\n".to_string());
            report.push_str(&build_info);
            let boot_mode = if std::path::Path::new("/sys/firmware/efi").exists() { "UEFI" } else { "BIOS" };
            report.push_str(&format!("Boot Mode: {boot_mode}\n"));
            if let Ok(os_rel) = std::fs::read_to_string("/etc/os-release") {
                for line in os_rel.lines().filter(|l| l.starts_with("PRETTY_NAME=") || l.starts_with("ID=")) {
                    report.push_str(&format!("{line}\n"));
                }
            }
            for (label, bin) in [("GPU/VM", "/usr/bin/windows-in-dusky"), ("Cooling", "/usr/bin/dusky-cooling")] {
                if std::path::Path::new(bin).exists() {
                    if let Ok(out) = std::process::Command::new(bin).arg("status").output() {
                        report.push_str(&format!("--- {label} ---\n"));
                        report.push_str(&String::from_utf8_lossy(&out.stdout));
                    }
                }
            }
            if !raw {
                if let Ok(home) = std::env::var("HOME") {
                    report = report.replace(&home, "$HOME");
                }
                if let Ok(user) = std::env::var("USER") {
                    if !user.is_empty() {
                        report = report.replace(&user, "<user>");
                    }
                }
            }
            print!("{report}");
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_test_dir(name: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!("alonix_test_{name}_{nanos}"))
    }

    #[test]
    fn test_precedence_and_clean_export() {
        let root = temp_test_dir("precedence");
        let paths = AlonixPaths {
            system_dir: root.join("sys"),
            profile_dir: root.join("profile"),
            data_dir: root.join("data"),
            config_dir: root.join("config"),
            machine_id: "testbox".to_string(),
        };

        // System default
        let mut sys_kitty = std::collections::BTreeMap::new();
        sys_kitty.insert("background".to_string(), "#11111b".to_string());
        sys_kitty.insert("foreground".to_string(), "#cdd6f4".to_string());
        save_kv_toml(&adapters::system_default_path(&paths, "kitty"), &sys_kitty).unwrap();

        // Init profile & set personal override
        init_profile(&paths).unwrap();
        let mut personal_kitty = std::collections::BTreeMap::new();
        personal_kitty.insert("background".to_string(), "#1e1e2e".to_string());
        save_kv_toml(&personal_override_path(&paths, "kitty"), &personal_kitty).unwrap();

        // Plant a private marker in hyprland personal overrides to prove clean export split
        let mut personal_hypr = std::collections::BTreeMap::new();
        personal_hypr.insert("bind.SUPER+T".to_string(), "/home/secret/private_script".to_string());
        save_kv_toml(&personal_override_path(&paths, "hyprland"), &personal_hypr).unwrap();
        commit_profile(&paths, "Personal kitty + private hyprland").unwrap();

        let state = ProfileState::load(&paths.profile_state_file()).unwrap();
        let resolved = resolve_target(&paths, &state, "kitty").unwrap();
        assert_eq!(resolved["background"].value, "#1e1e2e");
        assert_eq!(resolved["background"].owner, zones::Zone::MyAlonixPersonal);
        assert_eq!(resolved["foreground"].value, "#cdd6f4");
        assert_eq!(resolved["foreground"].owner, zones::Zone::AlonixSystem);

        // Export just kitty theme
        let export_dir = root.join("exported-pack");
        let diff = export_clean_pack(&paths, "ember-kitty", "kitty", &export_dir, "TestUser").unwrap();
        assert!(diff.contains("#1e1e2e"));
        assert!(!diff.contains("/home/secret/private_script"));

        let _ = fs::remove_dir_all(&root);
    }
}
