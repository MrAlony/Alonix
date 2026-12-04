use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const ALIGN_BYTES: u64 = 1024 * 1024;
const SAFETY_MARGIN_BYTES: u64 = 16 * 1024 * 1024;
const DEFAULT_REPO_URL: &str = "https://mralony.github.io/Alonix/repo/stable/current";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PartitionInfo {
    pub path: String,
    pub name: String,
    pub size: u64,
    pub fstype: String,
    pub label: String,
    pub partlabel: String,
    pub uuid: String,
    pub partuuid: String,
    pub mountpoints: Vec<String>,
    pub btrfs_multi: bool,
    pub role: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiskInfo {
    pub path: String,
    pub name: String,
    pub size: u64,
    pub model: String,
    pub transport: String,
    pub removable: bool,
    pub is_live_media: bool,
    pub partitions: Vec<PartitionInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DetectedAlonix {
    pub disk: String,
    pub root_part: String,
    pub root_partuuid: String,
    pub root_size: u64,
    pub root_label: String,
    pub efi_part: String,
    pub efi_partuuid: String,
    pub efi_uuid: String,
    pub efi_size: u64,
    pub efi_shared: bool,
    pub version: String,
    pub ambiguous: bool,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InspectReport {
    pub live_disk: String,
    pub uefi: bool,
    pub disks: Vec<DiskInfo>,
    pub detected_alonix: Vec<DetectedAlonix>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlanPartition {
    pub path: String,
    pub label: String,
    pub fstype: String,
    pub size: u64,
    pub role: String,
    pub action: String, // "preserve" | "shrink" | "erase" | "create"
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShrinkPlan {
    pub part_path: String,
    pub part_num: u32,
    pub partuuid: String,
    pub devid: u32,
    pub old_part_bytes: u64,
    pub old_btrfs_bytes: u64,
    pub btrfs_target_bytes: u64,
    pub new_part_bytes: u64,
    pub start_bytes: u64,
    pub old_end_bytes: u64,
    pub new_end_bytes: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InstallPlan {
    pub mode: String, // "replace-alonix" | "alongside" | "erase-disk"
    pub disk: String,
    pub disk_size: u64,
    pub target_part: String,
    pub target_partuuid: String,
    pub efi_part: String,
    pub efi_partuuid: String,
    pub efi_fs_uuid: String,
    pub dedicated_efi: bool,
    pub create_from_free: bool,
    pub format_efi: bool,
    pub efi_region: Option<(u64, u64, u64)>,
    pub root_region: Option<(u64, u64, u64)>,
    pub free_region: Option<(u64, u64, u64)>,
    pub shrink: Option<ShrinkPlan>,
    pub before_partitions: Vec<PlanPartition>,
    pub after_partitions: Vec<PlanPartition>,
    pub erase_summary: Vec<String>,
    pub preserve_summary: Vec<String>,
}

#[derive(Debug, Deserialize)]
struct LsblkRoot {
    blockdevices: Vec<LsblkDev>,
}

#[derive(Debug, Deserialize)]
struct LsblkDev {
    name: String,
    path: String,
    #[serde(default)]
    size: Option<u64>,
    #[serde(rename = "type", default)]
    dev_type: Option<String>,
    #[serde(default)]
    fstype: Option<String>,
    #[serde(default)]
    label: Option<String>,
    #[serde(default)]
    partlabel: Option<String>,
    #[serde(default)]
    uuid: Option<String>,
    #[serde(default)]
    partuuid: Option<String>,
    #[serde(default)]
    mountpoints: Option<Vec<Option<String>>>,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    tran: Option<String>,
    #[serde(default)]
    rm: Option<bool>,
    #[serde(default)]
    children: Option<Vec<LsblkDev>>,
}

fn emit_stage(step: usize, total: usize, name: &str, message: &str) {
    let val = serde_json::json!({
        "type": "stage",
        "step": step,
        "total": total,
        "name": name,
        "message": message,
    });
    println!("{val}");
    let _ = io::stdout().flush();
}

fn emit_log(line: &str) {
    let val = serde_json::json!({
        "type": "log",
        "line": line,
    });
    println!("{val}");
    let _ = io::stdout().flush();
}

fn run_logged(cmd: &str, args: &[&str], input: Option<&str>) -> io::Result<()> {
    emit_log(&format!("$ {} {}", cmd, args.join(" ")));
    let mut c = Command::new(cmd);
    c.args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if input.is_some() {
        c.stdin(Stdio::piped());
    }
    let mut child = c.spawn()?;
    if let Some(inp) = input {
        if let Some(mut stdin) = child.stdin.take() {
            stdin.write_all(inp.as_bytes())?;
        }
    }
    if let Some(stdout) = child.stdout.take() {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            emit_log(&line);
        }
    }
    let mut err_buf = String::new();
    if let Some(mut stderr) = child.stderr.take() {
        let _ = stderr.read_to_string(&mut err_buf);
    }
    let status = child.wait()?;
    for l in err_buf.lines() {
        emit_log(l);
    }
    if !status.success() {
        return Err(io::Error::new(
            io::ErrorKind::Other,
            format!("Command `{}` failed (exit {}): {}", cmd, status.code().unwrap_or(1), err_buf.trim()),
        ));
    }
    Ok(())
}

fn capture(cmd: &str, args: &[&str]) -> io::Result<String> {
    let out = Command::new(cmd).args(args).output()?;
    if !out.status.success() {
        return Err(io::Error::new(
            io::ErrorKind::Other,
            format!(
                "{} {} failed: {}",
                cmd,
                args.join(" "),
                String::from_utf8_lossy(&out.stderr).trim()
            ),
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).to_string())
}

pub fn fmt_size(bytes: u64) -> String {
    const GIB: f64 = 1024.0 * 1024.0 * 1024.0;
    const MIB: f64 = 1024.0 * 1024.0;
    if bytes >= 1024 * 1024 * 1024 {
        format!("{:.1} GiB", bytes as f64 / GIB)
    } else {
        format!("{:.0} MiB", bytes as f64 / MIB)
    }
}

pub fn parse_size_bytes(spec: &str) -> io::Result<u64> {
    let s = spec.trim().to_uppercase();
    if s.is_empty() {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "Empty size specification"));
    }
    let (num_str, mult) = if let Some(v) = s.strip_suffix("GIB").or_else(|| s.strip_suffix('G')) {
        (v, 1024u64.pow(3))
    } else if let Some(v) = s.strip_suffix("MIB").or_else(|| s.strip_suffix('M')) {
        (v, 1024u64.pow(2))
    } else if let Some(v) = s.strip_suffix("KIB").or_else(|| s.strip_suffix('K')) {
        (v, 1024u64)
    } else if let Some(v) = s.strip_suffix('B') {
        (v, 1u64)
    } else {
        (s.as_str(), 1u64)
    };
    let val: f64 = num_str
        .trim()
        .parse()
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, format!("Invalid size: {spec}")))?;
    Ok((val * mult as f64) as u64)
}

fn active_live_disk() -> String {
    for target in ["/run/archiso/bootmnt", "/"] {
        if let Ok(src) = capture("findmnt", &["-n", "-o", "SOURCE", target]) {
            let src = src.trim();
            if src.starts_with("/dev/") {
                let base = src.split('[').next().unwrap_or(src);
                if let Ok(pk) = capture("lsblk", &["-no", "PKNAME", base]) {
                    let pk = pk.trim();
                    if !pk.is_empty() {
                        return format!("/dev/{pk}");
                    }
                }
            }
        }
    }
    String::new()
}

fn btrfs_multi_members() -> HashMap<String, Vec<String>> {
    let mut map: HashMap<String, Vec<String>> = HashMap::new();
    let Ok(out) = capture("btrfs", &["filesystem", "show"]) else {
        return map;
    };
    let mut cur_uuid = String::new();
    for line in out.lines() {
        let t = line.trim();
        if let Some(pos) = t.find("uuid:") {
            cur_uuid = t[pos + 5..].trim().to_string();
        } else if t.starts_with("devid ") && !cur_uuid.is_empty() {
            if let Some(pos) = t.find("path ") {
                let dev = t[pos + 5..].trim().to_string();
                map.entry(cur_uuid.clone()).or_default().push(dev);
            }
        }
    }
    map
}

fn classify_role(ch: &LsblkDev, btrfs_multi: bool) -> String {
    let label = ch.label.as_deref().unwrap_or("");
    let plabel = ch.partlabel.as_deref().unwrap_or("");
    let fstype = ch.fstype.as_deref().unwrap_or("");
    if label == "ALONIX_ROOT" || plabel == "ALONIX_ROOT" {
        return "Alonix Root".to_string();
    }
    if label == "ALONIX_EFI" || plabel == "ALONIX_EFI" {
        return "Alonix EFI".to_string();
    }
    if label.contains("DUSKY") || plabel.contains("DUSKY") {
        return if btrfs_multi { "Dusky Btrfs Member" } else { "Dusky Linux" }.to_string();
    }
    if label.contains("ARCH_BOOT") || plabel.contains("ARCH_BOOT") {
        return "Dusky EFI".to_string();
    }
    if fstype == "ntfs" || plabel.contains("Basic data") || plabel.contains("WIN") {
        return "Windows / Data".to_string();
    }
    if fstype == "vfat" {
        return "EFI / FAT32".to_string();
    }
    if fstype == "btrfs" {
        return if btrfs_multi { "Btrfs Member" } else { "Btrfs Volume" }.to_string();
    }
    if plabel.contains("Microsoft reserved") {
        return "Windows MSR".to_string();
    }
    if fstype.is_empty() {
        "Unformatted".to_string()
    } else {
        fstype.to_string()
    }
}

fn probe_alonix_on_partition(disk: &DiskInfo, part: &PartitionInfo) -> Option<DetectedAlonix> {
    if part.fstype != "btrfs" && part.fstype != "ext4" {
        return None;
    }
    if !part.mountpoints.is_empty() || part.btrfs_multi {
        return None;
    }

    let tmp_dir = format!("/tmp/alonix-probe-{}", std::process::id());
    let _ = fs::create_dir_all(&tmp_dir);
    let mounted = if part.fstype == "btrfs" {
        Command::new("mount")
            .args(["-o", "ro,subvol=@", &part.path, &tmp_dir])
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
            || Command::new("mount")
                .args(["-o", "ro", &part.path, &tmp_dir])
                .status()
                .map(|s| s.success())
                .unwrap_or(false)
    } else {
        Command::new("mount")
            .args(["-o", "ro", &part.path, &tmp_dir])
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    };
    if !mounted {
        let _ = fs::remove_dir(&tmp_dir);
        return None;
    }

    let os_rel = fs::read_to_string(format!("{tmp_dir}/etc/os-release")).unwrap_or_default();
    let is_alonix = os_rel.lines().any(|l| l.trim() == "ID=alonix")
        || Path::new(&format!("{tmp_dir}/etc/alonix")).exists()
        || Path::new(&format!("{tmp_dir}/usr/share/alonix/build-info")).exists();

    if !is_alonix {
        let _ = Command::new("umount").arg(&tmp_dir).status();
        let _ = fs::remove_dir(&tmp_dir);
        return None;
    }

    let build_info = fs::read_to_string(format!("{tmp_dir}/usr/share/alonix/build-info")).unwrap_or_default();
    let version = build_info
        .lines()
        .find_map(|l| l.strip_prefix("ALONIX_VERSION="))
        .unwrap_or("unknown")
        .trim()
        .to_string();

    let fstab = fs::read_to_string(format!("{tmp_dir}/etc/fstab")).unwrap_or_default();
    let fstab_efi_uuid = fstab
        .lines()
        .filter(|l| !l.trim().is_empty() && !l.trim().starts_with('#'))
        .find_map(|l| {
            let cols: Vec<&str> = l.split_whitespace().collect();
            if cols.len() >= 2 && cols[1] == "/efi" {
                cols[0].strip_prefix("UUID=").map(|u| u.to_lowercase())
            } else {
                None
            }
        });
    let esp_uuid_file = fs::read_to_string(format!("{tmp_dir}/etc/alonix-esp-uuid"))
        .ok()
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty());

    let _ = Command::new("umount").arg(&tmp_dir).status();
    let _ = fs::remove_dir(&tmp_dir);

    let expected_efi_uuid = fstab_efi_uuid.or(esp_uuid_file);
    let mut efi_part = None;
    if let Some(ref exp) = expected_efi_uuid {
        efi_part = disk
            .partitions
            .iter()
            .find(|p| p.fstype == "vfat" && p.uuid.to_lowercase() == *exp)
            .cloned();
    }
    if efi_part.is_none() {
        efi_part = disk
            .partitions
            .iter()
            .find(|p| p.fstype == "vfat" && (p.label == "ALONIX_EFI" || p.partlabel == "ALONIX_EFI"))
            .cloned();
    }

    let (efi_path, efi_partuuid, efi_uuid, efi_size, efi_shared, ambiguous, reason) = match efi_part {
        Some(ep) => {
            let mut shared = false;
            let efi_tmp = format!("/tmp/alonix-probe-efi-{}", std::process::id());
            let _ = fs::create_dir_all(&efi_tmp);
            if Command::new("mount")
                .args(["-o", "ro", &ep.path, &efi_tmp])
                .status()
                .map(|s| s.success())
                .unwrap_or(false)
            {
                let has_win = Path::new(&format!("{efi_tmp}/EFI/Microsoft")).exists();
                let has_dusky = fs::read_dir(format!("{efi_tmp}/loader/entries"))
                    .ok()
                    .map(|rd| {
                        rd.flatten()
                            .any(|e| e.file_name().to_string_lossy().to_lowercase().contains("dusky"))
                    })
                    .unwrap_or(false);
                shared = has_win || has_dusky;
                let _ = Command::new("umount").arg(&efi_tmp).status();
            }
            let _ = fs::remove_dir(&efi_tmp);

            let uuid_mismatch = expected_efi_uuid
                .as_ref()
                .map(|exp| ep.uuid.to_lowercase() != *exp)
                .unwrap_or(false);

            let amb = shared || uuid_mismatch || expected_efi_uuid.is_none();
            let rsn = if shared {
                format!("EFI {} also contains Windows or Dusky boot files", ep.path)
            } else if uuid_mismatch {
                format!("EFI {} UUID does not match Alonix /etc/fstab /efi UUID", ep.path)
            } else if expected_efi_uuid.is_none() {
                "Alonix /etc/fstab has no /efi UUID to correlate EFI ownership".to_string()
            } else {
                format!("Correlated dedicated EFI {} (UUID={}) via /etc/fstab", ep.path, ep.uuid)
            };
            (ep.path, ep.partuuid, ep.uuid, ep.size, shared, amb, rsn)
        }
        None => (
            String::new(),
            String::new(),
            String::new(),
            0,
            false,
            true,
            "No matching dedicated ALONIX_EFI partition found on disk".to_string(),
        ),
    };

    Some(DetectedAlonix {
        disk: disk.path.clone(),
        root_part: part.path.clone(),
        root_partuuid: part.partuuid.clone(),
        root_size: part.size,
        root_label: part.label.clone(),
        efi_part: efi_path,
        efi_partuuid,
        efi_uuid,
        efi_size,
        efi_shared,
        version,
        ambiguous,
        reason,
    })
}

pub fn inspect_system() -> io::Result<InspectReport> {
    let raw = capture(
        "lsblk",
        &[
            "-J",
            "-b",
            "-o",
            "NAME,PATH,SIZE,TYPE,FSTYPE,LABEL,PARTLABEL,UUID,PARTUUID,MOUNTPOINTS,MODEL,TRAN,RM",
        ],
    )?;
    let root: LsblkRoot = serde_json::from_str(&raw)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("lsblk JSON parse error: {e}")))?;

    let live_disk = active_live_disk();
    let btrfs_members = btrfs_multi_members();
    let mut disks = Vec::new();
    let mut detected_alonix = Vec::new();

    for dev in root.blockdevices {
        if dev.dev_type.as_deref() != Some("disk") {
            continue;
        }
        if dev.name.starts_with("loop") || dev.name.starts_with("zram") || dev.name.starts_with("sr") {
            continue;
        }
        let mut parts = Vec::new();
        for ch in dev.children.unwrap_or_default() {
            let uuid = ch.uuid.clone().unwrap_or_default();
            let multi = !uuid.is_empty()
                && btrfs_members
                    .get(&uuid)
                    .map(|v| v.len() > 1)
                    .unwrap_or(false);
            let mps: Vec<String> = ch
                .mountpoints
                .clone()
                .unwrap_or_default()
                .into_iter()
                .flatten()
                .filter(|s| !s.is_empty())
                .collect();
            let role = classify_role(&ch, multi);
            parts.push(PartitionInfo {
                path: ch.path,
                name: ch.name,
                size: ch.size.unwrap_or(0),
                fstype: ch.fstype.unwrap_or_default(),
                label: ch.label.unwrap_or_default(),
                partlabel: ch.partlabel.unwrap_or_default(),
                uuid,
                partuuid: ch.partuuid.unwrap_or_default(),
                mountpoints: mps,
                btrfs_multi: multi,
                role,
            });
        }
        let is_live = !live_disk.is_empty() && dev.path == live_disk;
        let d = DiskInfo {
            path: dev.path,
            name: dev.name,
            size: dev.size.unwrap_or(0),
            model: dev.model.unwrap_or_else(|| "Disk".to_string()).trim().to_string(),
            transport: dev.tran.unwrap_or_default(),
            removable: dev.rm.unwrap_or(false),
            is_live_media: is_live,
            partitions: parts,
        };
        if !d.is_live_media {
            for p in &d.partitions {
                if let Some(det) = probe_alonix_on_partition(&d, p) {
                    detected_alonix.push(det);
                }
            }
        }
        disks.push(d);
    }

    Ok(InspectReport {
        live_disk,
        uefi: Path::new("/sys/firmware/efi").exists(),
        disks,
        detected_alonix,
    })
}

fn parted_part_geometry(disk_path: &str, part_num: u32) -> io::Result<(u64, u64, u64)> {
    let out = capture("parted", &["-m", "-s", disk_path, "unit", "B", "print"])?;
    for line in out.lines() {
        let cols: Vec<&str> = line.split(':').collect();
        if cols.len() >= 4 && cols[0].trim() == part_num.to_string() {
            let s: u64 = cols[1].trim_end_matches('B').parse().unwrap_or(0);
            let e: u64 = cols[2].trim_end_matches('B').parse().unwrap_or(0);
            let sz: u64 = cols[3].trim_end_matches('B').parse().unwrap_or(0);
            return Ok((s, e, sz));
        }
    }
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        format!("Partition {part_num} geometry not found on {disk_path}"),
    ))
}

fn parted_free_regions(disk_path: &str) -> io::Result<Vec<(u64, u64, u64)>> {
    let out = capture("parted", &["-m", "-s", disk_path, "unit", "B", "print", "free"])?;
    let mut regions = Vec::new();
    for line in out.lines() {
        let cols: Vec<&str> = line.split(':').collect();
        if cols.len() >= 5 && cols[4].trim().trim_end_matches(';') == "free" {
            let s: u64 = cols[1].trim_end_matches('B').parse().unwrap_or(0);
            let e: u64 = cols[2].trim_end_matches('B').parse().unwrap_or(0);
            let aligned_s = s.div_ceil(ALIGN_BYTES) * ALIGN_BYTES;
            if e > aligned_s {
                let aligned_sz = ((e - aligned_s + 1) / ALIGN_BYTES) * ALIGN_BYTES;
                if aligned_sz >= ALIGN_BYTES {
                    regions.push((aligned_s, aligned_s + aligned_sz - 1, aligned_sz));
                }
            }
        }
    }
    Ok(regions)
}

fn btrfs_dev_info(part_path: &str) -> io::Result<(u32, u64)> {
    let out = capture("btrfs", &["filesystem", "show", "--raw", part_path])?;
    for line in out.lines() {
        let t = line.trim();
        if t.starts_with("devid ") && t.contains(part_path) {
            let parts: Vec<&str> = t.split_whitespace().collect();
            let devid: u32 = parts.get(1).and_then(|v| v.parse().ok()).unwrap_or(1);
            let size_idx = parts.iter().position(|&x| x == "size").unwrap_or(0);
            let bbytes: u64 = parts
                .get(size_idx + 1)
                .and_then(|v| v.parse().ok())
                .unwrap_or(0);
            return Ok((devid, bbytes));
        }
    }
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        format!("btrfs devid info not found for {part_path}"),
    ))
}

pub fn build_plan(
    mode: &str,
    disk_path: &str,
    root_part_arg: Option<&str>,
    efi_part_arg: Option<&str>,
    shrink_part_arg: Option<&str>,
    shrink_by_arg: Option<&str>,
    create_size_arg: Option<&str>,
    efi_size_arg: Option<&str>,
) -> io::Result<InstallPlan> {
    let report = inspect_system()?;
    if !report.uefi {
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "UEFI firmware is required to install Alonix.",
        ));
    }
    let disk = report
        .disks
        .iter()
        .find(|d| d.path == disk_path)
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, format!("Disk {disk_path} not found")))?;
    if disk.is_live_media {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("SAFETY STOP: {disk_path} is the currently booted live USB/ISO media."),
        ));
    }

    let before_partitions: Vec<PlanPartition> = disk
        .partitions
        .iter()
        .map(|p| PlanPartition {
            path: p.path.clone(),
            label: if !p.label.is_empty() { p.label.clone() } else { p.partlabel.clone() },
            fstype: if p.fstype.is_empty() { "unformatted".to_string() } else { p.fstype.clone() },
            size: p.size,
            role: p.role.clone(),
            action: "preserve".to_string(),
        })
        .collect();

    match mode {
        "replace-alonix" => {
            let candidates: Vec<&DetectedAlonix> = report
                .detected_alonix
                .iter()
                .filter(|d| d.disk == disk.path)
                .collect();
            let chosen = if let Some(rp) = root_part_arg {
                candidates
                    .into_iter()
                    .find(|d| d.root_part == rp || d.root_partuuid == rp)
                    .ok_or_else(|| {
                        io::Error::new(
                            io::ErrorKind::NotFound,
                            format!("No existing Alonix installation found at {rp} on {disk_path}"),
                        )
                    })?
            } else if candidates.len() == 1 {
                candidates[0]
            } else if candidates.is_empty() {
                return Err(io::Error::new(
                    io::ErrorKind::NotFound,
                    format!("No existing Alonix installation detected on {disk_path}."),
                ));
            } else {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    format!("Multiple Alonix installations detected on {disk_path}; specify --root-part."),
                ));
            };

            if chosen.ambiguous || chosen.efi_shared || chosen.efi_part.is_empty() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("SAFETY STOP: ambiguous Alonix ownership — {}.", chosen.reason),
                ));
            }
            if let Some(ep) = efi_part_arg {
                if ep != chosen.efi_part && ep != chosen.efi_partuuid {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidInput,
                        format!(
                            "SAFETY STOP: specified EFI {ep} does not match correlated Alonix EFI {} ({}).",
                            chosen.efi_part, chosen.reason
                        ),
                    ));
                }
            }

            let root_p = disk
                .partitions
                .iter()
                .find(|p| p.path == chosen.root_part)
                .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "Root partition disappeared"))?;
            let efi_p = disk
                .partitions
                .iter()
                .find(|p| p.path == chosen.efi_part)
                .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "EFI partition disappeared"))?;
            if !root_p.mountpoints.is_empty() || !efi_p.mountpoints.is_empty() {
                return Err(io::Error::new(
                    io::ErrorKind::ResourceBusy,
                    "SAFETY STOP: target Alonix root or EFI partition is currently mounted.",
                ));
            }

            let mut after_partitions = Vec::new();
            let mut preserve_summary = Vec::new();
            for bp in &before_partitions {
                if bp.path == chosen.root_part {
                    after_partitions.push(PlanPartition {
                        path: bp.path.clone(),
                        label: "ALONIX_ROOT".to_string(),
                        fstype: "btrfs".to_string(),
                        size: bp.size,
                        role: "New Alonix Root (@ & @home)".to_string(),
                        action: "erase".to_string(),
                    });
                } else if bp.path == chosen.efi_part {
                    after_partitions.push(PlanPartition {
                        path: bp.path.clone(),
                        label: "ALONIX_EFI".to_string(),
                        fstype: "vfat".to_string(),
                        size: bp.size,
                        role: "Reformatted Alonix EFI".to_string(),
                        action: "erase".to_string(),
                    });
                } else {
                    preserve_summary.push(format!(
                        "{} ({}, {}, {})",
                        bp.path,
                        fmt_size(bp.size),
                        bp.role,
                        bp.fstype
                    ));
                    after_partitions.push(bp.clone());
                }
            }

            let erase_summary = vec![
                format!(
                    "{} ({}) — old Alonix root & @home subvolume will be erased and reformatted as Btrfs (ALONIX_ROOT)",
                    chosen.root_part,
                    fmt_size(chosen.root_size)
                ),
                format!(
                    "{} ({}) — dedicated Alonix EFI will be reformatted as FAT32 (ALONIX_EFI)",
                    chosen.efi_part,
                    fmt_size(chosen.efi_size)
                ),
            ];

            Ok(InstallPlan {
                mode: "replace-alonix".to_string(),
                disk: disk.path.clone(),
                disk_size: disk.size,
                target_part: chosen.root_part.clone(),
                target_partuuid: chosen.root_partuuid.clone(),
                efi_part: chosen.efi_part.clone(),
                efi_partuuid: chosen.efi_partuuid.clone(),
                efi_fs_uuid: chosen.efi_uuid.clone(),
                dedicated_efi: true,
                create_from_free: false,
                format_efi: true,
                efi_region: None,
                root_region: None,
                free_region: None,
                shrink: None,
                before_partitions,
                after_partitions,
                erase_summary,
                preserve_summary,
            })
        }
        "erase-disk" => {
            if disk.partitions.iter().any(|p| !p.mountpoints.is_empty()) {
                return Err(io::Error::new(
                    io::ErrorKind::ResourceBusy,
                    format!("SAFETY STOP: {} has mounted partitions.", disk.path),
                ));
            }
            let efi_bytes = (parse_size_bytes(efi_size_arg.unwrap_or("1G"))? / ALIGN_BYTES) * ALIGN_BYTES;
            if disk.size < efi_bytes + 12 * 1024 * 1024 * 1024 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    format!("Disk {} is too small for Alonix (< 13 GiB).", disk.path),
                ));
            }
            let root_bytes = disk.size - efi_bytes - 2 * ALIGN_BYTES;
            let after_partitions = vec![
                PlanPartition {
                    path: format!("{}1", disk.path),
                    label: "ALONIX_EFI".to_string(),
                    fstype: "vfat".to_string(),
                    size: efi_bytes,
                    role: "Alonix EFI".to_string(),
                    action: "create".to_string(),
                },
                PlanPartition {
                    path: format!("{}2", disk.path),
                    label: "ALONIX_ROOT".to_string(),
                    fstype: "btrfs".to_string(),
                    size: root_bytes,
                    role: "Alonix Root (@ & @home)".to_string(),
                    action: "create".to_string(),
                },
            ];
            Ok(InstallPlan {
                mode: "erase-disk".to_string(),
                disk: disk.path.clone(),
                disk_size: disk.size,
                target_part: String::new(),
                target_partuuid: String::new(),
                efi_part: String::new(),
                efi_partuuid: String::new(),
                efi_fs_uuid: String::new(),
                dedicated_efi: true,
                create_from_free: true,
                format_efi: true,
                efi_region: None,
                root_region: None,
                free_region: None,
                shrink: None,
                before_partitions,
                after_partitions,
                erase_summary: vec![format!("Entire disk {} ({}) will be erased and repartitioned (GPT)", disk.path, fmt_size(disk.size))],
                preserve_summary: vec![],
            })
        }
        "alongside" => {
            let efi_bytes = (parse_size_bytes(efi_size_arg.unwrap_or("1G"))? / ALIGN_BYTES) * ALIGN_BYTES;
            let mut shrink = None;
            let free_region: (u64, u64, u64);

            if let (Some(sp_arg), Some(sb_arg)) = (shrink_part_arg, shrink_by_arg) {
                let sp = disk
                    .partitions
                    .iter()
                    .find(|p| p.path == sp_arg || p.partuuid == sp_arg)
                    .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, format!("Shrink partition {sp_arg} not found")))?;
                if sp.fstype != "btrfs" {
                    return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("{} is not btrfs", sp.path)));
                }
                if !sp.mountpoints.is_empty() {
                    return Err(io::Error::new(io::ErrorKind::ResourceBusy, format!("SAFETY STOP: {} is mounted", sp.path)));
                }
                let pnum: u32 = sp
                    .path
                    .trim_end_matches(|c: char| !c.is_ascii_digit())
                    .chars()
                    .rev()
                    .take_while(|c| c.is_ascii_digit())
                    .collect::<String>()
                    .chars()
                    .rev()
                    .collect::<String>()
                    .parse()
                    .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "Cannot parse partition number"))?;
                let (p_start, p_end, p_size) = parted_part_geometry(&disk.path, pnum)?;
                let (devid, btrfs_bytes) = btrfs_dev_info(&sp.path)?;
                let shrink_bytes = parse_size_bytes(sb_arg)?;
                let new_part_bytes = ((p_size.saturating_sub(shrink_bytes)) / ALIGN_BYTES) * ALIGN_BYTES;
                if new_part_bytes < 16 * 1024 * 1024 * 1024 {
                    return Err(io::Error::new(io::ErrorKind::InvalidInput, "Resulting shrunk partition < 16 GiB"));
                }
                let btrfs_target_bytes = new_part_bytes - SAFETY_MARGIN_BYTES;
                let new_p_end = p_start + new_part_bytes - 1;
                let new_start = new_p_end + 1;
                let new_bytes = p_end - new_start + 1;
                shrink = Some(ShrinkPlan {
                    part_path: sp.path.clone(),
                    part_num: pnum,
                    partuuid: sp.partuuid.clone(),
                    devid,
                    old_part_bytes: p_size,
                    old_btrfs_bytes: btrfs_bytes,
                    btrfs_target_bytes,
                    new_part_bytes,
                    start_bytes: p_start,
                    old_end_bytes: p_end,
                    new_end_bytes: new_p_end,
                });
                free_region = (new_start, p_end, new_bytes);
            } else if let Some(cs_arg) = create_size_arg {
                let req_bytes = parse_size_bytes(cs_arg)?;
                let regions = parted_free_regions(&disk.path)?;
                free_region = regions
                    .into_iter()
                    .find(|(_, _, sz)| *sz >= req_bytes && *sz >= efi_bytes + 8 * 1024 * 1024 * 1024)
                    .map(|(s, _, _)| (s, s + req_bytes - 1, req_bytes))
                    .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "No contiguous free GPT space large enough"))?;
            } else {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Alongside mode requires --shrink-btrfs-part/--shrink-by or --create-part-size",
                ));
            }

            if free_region.2 < efi_bytes + 8 * 1024 * 1024 * 1024 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Freed space too small for ALONIX_EFI + >= 8 GiB ALONIX_ROOT",
                ));
            }
            let efi_region = (free_region.0, free_region.0 + efi_bytes - 1, efi_bytes);
            let root_region = (free_region.0 + efi_bytes, free_region.1, free_region.2 - efi_bytes);

            let mut after_partitions = Vec::new();
            let mut preserve_summary = Vec::new();
            for bp in &before_partitions {
                if let Some(ref sh) = shrink {
                    if bp.path == sh.part_path {
                        after_partitions.push(PlanPartition {
                            path: bp.path.clone(),
                            label: bp.label.clone(),
                            fstype: bp.fstype.clone(),
                            size: sh.new_part_bytes,
                            role: format!("{} (Shrunk)", bp.role),
                            action: "shrink".to_string(),
                        });
                        preserve_summary.push(format!("{} shrunk cleanly to {}", bp.path, fmt_size(sh.new_part_bytes)));
                        continue;
                    }
                }
                preserve_summary.push(format!("{} ({}, {})", bp.path, fmt_size(bp.size), bp.role));
                after_partitions.push(bp.clone());
            }
            after_partitions.push(PlanPartition {
                path: "new EFI".to_string(),
                label: "ALONIX_EFI".to_string(),
                fstype: "vfat".to_string(),
                size: efi_region.2,
                role: "New Alonix EFI".to_string(),
                action: "create".to_string(),
            });
            after_partitions.push(PlanPartition {
                path: "new Root".to_string(),
                label: "ALONIX_ROOT".to_string(),
                fstype: "btrfs".to_string(),
                size: root_region.2,
                role: "New Alonix Root (@ & @home)".to_string(),
                action: "create".to_string(),
            });

            Ok(InstallPlan {
                mode: "alongside".to_string(),
                disk: disk.path.clone(),
                disk_size: disk.size,
                target_part: String::new(),
                target_partuuid: String::new(),
                efi_part: String::new(),
                efi_partuuid: String::new(),
                efi_fs_uuid: String::new(),
                dedicated_efi: true,
                create_from_free: true,
                format_efi: true,
                efi_region: Some(efi_region),
                root_region: Some(root_region),
                free_region: Some(free_region),
                shrink,
                before_partitions,
                after_partitions,
                erase_summary: vec![format!(
                    "Create {} ALONIX_EFI + {} ALONIX_ROOT in freed/unallocated GPT space",
                    fmt_size(efi_region.2),
                    fmt_size(root_region.2)
                )],
                preserve_summary,
            })
        }
        _ => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("Unknown install mode: {mode}"),
        )),
    }
}

fn find_part_by_region(disk: &str, start_bytes: u64, end_bytes: u64) -> io::Result<String> {
    let out = capture("parted", &["-m", "-s", disk, "unit", "B", "print"])?;
    for line in out.lines() {
        let cols: Vec<&str> = line.split(':').collect();
        if cols.len() >= 4 && cols[0].trim().chars().all(|c| c.is_ascii_digit()) {
            let s: u64 = cols[1].trim_end_matches('B').parse().unwrap_or(0);
            let e: u64 = cols[2].trim_end_matches('B').parse().unwrap_or(0);
            if s.abs_diff(start_bytes) <= ALIGN_BYTES && e.abs_diff(end_bytes) <= ALIGN_BYTES {
                let pnum = cols[0].trim();
                let sep = if disk.chars().last().map(|c| c.is_ascii_digit()).unwrap_or(false) {
                    "p"
                } else {
                    ""
                };
                return Ok(format!("{disk}{sep}{pnum}"));
            }
        }
    }
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        format!("Created partition [{start_bytes}..{end_bytes}] not found on {disk}"),
    ))
}

pub fn execute_plan(
    plan_path: &Path,
    username: &str,
    hostname: &str,
    password: &str,
    offline_repo: Option<&Path>,
    keyring: &Path,
    repo_url: Option<&str>,
) -> io::Result<()> {
    let mut plan: InstallPlan = serde_json::from_str(&fs::read_to_string(plan_path)?)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("Invalid plan JSON: {e}")))?;

    if !keyring.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            format!("Release keyring {} not found", keyring.display()),
        ));
    }

    // 0a. Pre-write offline repository authenticity & SHA-256 verification
    if let Some(off_dir) = offline_repo {
        let sha_file = off_dir.join("SHA256SUMS");
        let sig_file = off_dir.join("SHA256SUMS.sig");
        if !sha_file.is_file() || !sig_file.is_file() {
            return Err(io::Error::new(
                io::ErrorKind::NotFound,
                format!(
                    "SAFETY STOP: offline repository {} is missing SHA256SUMS or SHA256SUMS.sig",
                    off_dir.display()
                ),
            ));
        }
        let gpg_home = PathBuf::from(format!("/tmp/alonix-inst-gpg-{}", std::process::id()));
        let _ = fs::remove_dir_all(&gpg_home);
        fs::create_dir_all(&gpg_home)?;
        let gpg_res = (|| -> io::Result<()> {
            run_logged("gpg", &["--homedir", gpg_home.to_str().unwrap(), "--import", keyring.to_str().unwrap()], None)?;
            run_logged("gpg", &["--homedir", gpg_home.to_str().unwrap(), "--verify", sig_file.to_str().unwrap(), sha_file.to_str().unwrap()], None)?;
            Ok(())
        })();
        let _ = fs::remove_dir_all(&gpg_home);
        gpg_res?;

        let sha_out = Command::new("sha256sum")
            .args(["-c", "SHA256SUMS"])
            .current_dir(off_dir)
            .output()?;
        if !sha_out.status.success() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "SAFETY STOP: offline package/database checksum verification failed in {}: {}",
                    off_dir.display(),
                    String::from_utf8_lossy(&sha_out.stderr).trim()
                ),
            ));
        }
        emit_log("Verified signed offline manifest (SHA256SUMS.sig) and all package/DB SHA-256 checksums.");
    }

    // 0b. Pre-write identity & ownership revalidation for replace-alonix
    if plan.mode == "replace-alonix" {
        let live = inspect_system()?;
        let disk = live
            .disks
            .iter()
            .find(|d| d.path == plan.disk && !d.is_live_media)
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::NotFound,
                    format!("SAFETY STOP: approved disk {} is missing or is live media", plan.disk),
                )
            })?;
        let root_p = disk
            .partitions
            .iter()
            .find(|p| p.path == plan.target_part)
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::NotFound,
                    format!("SAFETY STOP: approved root partition {} disappeared", plan.target_part),
                )
            })?;
        let efi_p = disk
            .partitions
            .iter()
            .find(|p| p.path == plan.efi_part)
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::NotFound,
                    format!("SAFETY STOP: approved EFI partition {} disappeared", plan.efi_part),
                )
            })?;
        if !root_p.mountpoints.is_empty() || !efi_p.mountpoints.is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::ResourceBusy,
                "SAFETY STOP: approved root or EFI partition is currently mounted",
            ));
        }
        if root_p.partuuid != plan.target_partuuid {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "SAFETY STOP: root {} PARTUUID changed (expected {}, found {})",
                    plan.target_part, plan.target_partuuid, root_p.partuuid
                ),
            ));
        }
        if efi_p.partuuid != plan.efi_partuuid || (!plan.efi_fs_uuid.is_empty() && efi_p.uuid != plan.efi_fs_uuid) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "SAFETY STOP: EFI {} identity changed (expected PARTUUID={} UUID={}, found PARTUUID={} UUID={})",
                    plan.efi_part, plan.efi_partuuid, plan.efi_fs_uuid, efi_p.partuuid, efi_p.uuid
                ),
            ));
        }
        let det = live
            .detected_alonix
            .iter()
            .find(|a| a.root_part == plan.target_part && a.efi_part == plan.efi_part)
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    "SAFETY STOP: Alonix ownership correlation no longer matches approved root/EFI",
                )
            })?;
        if det.ambiguous || det.efi_shared {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("SAFETY STOP: ambiguous Alonix ownership at execution time: {}", det.reason),
            ));
        }
        emit_log("Revalidated approved disk, Alonix root, and dedicated EFI identities.");
    }

    // 1. Partitioning
    emit_stage(1, 7, "partition", "Preparing disk partitions...");
    if plan.mode == "erase-disk" {
        run_logged("wipefs", &["-af", &plan.disk], None)?;
        run_logged(
            "parted",
            &[
                "-s",
                &plan.disk,
                "mklabel",
                "gpt",
                "mkpart",
                "ALONIX_EFI",
                "fat32",
                "1MiB",
                "1025MiB",
                "set",
                "1",
                "esp",
                "on",
                "mkpart",
                "ALONIX_ROOT",
                "btrfs",
                "1025MiB",
                "100%",
            ],
            None,
        )?;
        run_logged("udevadm", &["settle"], None)?;
        let sep = if plan.disk.chars().last().map(|c| c.is_ascii_digit()).unwrap_or(false) {
            "p"
        } else {
            ""
        };
        plan.efi_part = format!("{}{sep}1", plan.disk);
        plan.target_part = format!("{}{sep}2", plan.disk);
    } else if plan.mode == "alongside" {
        if let Some(ref sh) = plan.shrink {
            let tmp_btrfs = "/tmp/alonix-shrink-mnt";
            let _ = fs::create_dir_all(tmp_btrfs);
            run_logged("mount", &[&sh.part_path, tmp_btrfs], None)?;
            let resize_spec = format!("{}:{}", sh.devid, sh.btrfs_target_bytes);
            let res = run_logged("btrfs", &["filesystem", "resize", &resize_spec, tmp_btrfs], None);
            let _ = run_logged("umount", &[tmp_btrfs], None);
            let _ = fs::remove_dir(tmp_btrfs);
            res?;
            let (_, actual_btrfs_bytes) = btrfs_dev_info(&sh.part_path)?;
            if actual_btrfs_bytes > sh.new_part_bytes {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!(
                        "SAFETY STOP: shrunk Btrfs member {} ({} B) exceeds target partition size ({} B); aborting before GPT resize",
                        sh.part_path, actual_btrfs_bytes, sh.new_part_bytes
                    ),
                ));
            }
            emit_log(&format!(
                "Verified post-shrink Btrfs member {} size ({} B) fits inside {} B partition.",
                sh.part_path, actual_btrfs_bytes, sh.new_part_bytes
            ));
            let new_end_arg = format!("{}B", sh.new_end_bytes);
            let pnum_str = sh.part_num.to_string();
            run_logged(
                "parted",
                &["---pretend-input-tty", &plan.disk, "unit", "B", "resizepart", &pnum_str, &new_end_arg],
                Some("Yes\n"),
            )?;
            run_logged("udevadm", &["settle"], None)?;
        }
        let er = plan.efi_region.ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "Missing efi_region"))?;
        let rr = plan.root_region.ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "Missing root_region"))?;
        let es = format!("{}B", er.0);
        let ee = format!("{}B", er.1);
        let rs = format!("{}B", rr.0);
        let re = format!("{}B", rr.1);
        run_logged(
            "parted",
            &["-s", &plan.disk, "unit", "B", "mkpart", "ALONIX_EFI", "fat32", &es, &ee],
            None,
        )?;
        run_logged(
            "parted",
            &["-s", &plan.disk, "unit", "B", "mkpart", "ALONIX_ROOT", "btrfs", &rs, &re],
            None,
        )?;
        run_logged("udevadm", &["settle"], None)?;
        plan.efi_part = find_part_by_region(&plan.disk, er.0, er.1)?;
        plan.target_part = find_part_by_region(&plan.disk, rr.0, rr.1)?;
        if let Some(num) = plan.efi_part.chars().rev().take_while(|c| c.is_ascii_digit()).collect::<String>().chars().rev().collect::<String>().parse::<u32>().ok() {
            let nstr = num.to_string();
            run_logged("parted", &["-s", &plan.disk, "set", &nstr, "esp", "on"], None)?;
        }
        run_logged("udevadm", &["settle"], None)?;
    }
    if plan.mode != "replace-alonix" {
        plan.target_partuuid = capture("blkid", &["-s", "PARTUUID", "-o", "value", &plan.target_part])?.trim().to_string();
        plan.efi_partuuid = capture("blkid", &["-s", "PARTUUID", "-o", "value", &plan.efi_part])?.trim().to_string();
    }

    // 2. Format
    emit_stage(2, 7, "format", "Formatting Alonix EFI & Btrfs root partitions...");
    if plan.format_efi {
        run_logged("mkfs.fat", &["-F32", "-n", "ALONIX_EFI", &plan.efi_part], None)?;
    }
    run_logged("mkfs.btrfs", &["-f", "-L", "ALONIX_ROOT", &plan.target_part], None)?;
    run_logged("udevadm", &["settle"], None)?;
    plan.efi_fs_uuid = capture("blkid", &["-s", "UUID", "-o", "value", &plan.efi_part])?.trim().to_string();

    let _ = fs::create_dir_all("/mnt");
    run_logged("mount", &[&plan.target_part, "/mnt"], None)?;
    run_logged("btrfs", &["subvolume", "create", "/mnt/@"], None)?;
    run_logged("btrfs", &["subvolume", "create", "/mnt/@home"], None)?;
    run_logged("umount", &["/mnt"], None)?;

    // 3. Mount
    emit_stage(3, 7, "mount", "Mounting @, @home, and dedicated /efi...");
    run_logged("mount", &["-o", "noatime,compress=zstd:1,subvol=@", &plan.target_part, "/mnt"], None)?;
    fs::create_dir_all("/mnt/home")?;
    fs::create_dir_all("/mnt/efi")?;
    run_logged("mount", &["-o", "noatime,compress=zstd:1,subvol=@home", &plan.target_part, "/mnt/home"], None)?;
    run_logged("mount", &[&plan.efi_part, "/mnt/efi"], None)?;

    // 4. Install packages (offline repo verified against keyring, or online)
    emit_stage(4, 7, "pacstrap", "Installing Alonix Linux base system, desktop & firmware...");
    if let Some(off_dir) = offline_repo {
        let sha_file = off_dir.join("SHA256SUMS");
        let sig_file = off_dir.join("SHA256SUMS.sig");
        if sha_file.is_file() && sig_file.is_file() {
            let gpg_home = PathBuf::from("/tmp/alonix-inst-gpg");
            let _ = fs::remove_dir_all(&gpg_home);
            fs::create_dir_all(&gpg_home)?;
            run_logged("gpg", &["--homedir", gpg_home.to_str().unwrap(), "--import", keyring.to_str().unwrap()], None)?;
            run_logged("gpg", &["--homedir", gpg_home.to_str().unwrap(), "--verify", sig_file.to_str().unwrap(), sha_file.to_str().unwrap()], None)?;
            let _ = fs::remove_dir_all(&gpg_home);
        }
        let off_conf = PathBuf::from("/tmp/alonix-inst-pacman.conf");
        fs::write(
            &off_conf,
            format!(
                "[options]\nArchitecture = auto\nSigLevel = Required DatabaseOptional\n[alonix-offline]\nSigLevel = Never\nServer = file://{}\n",
                off_dir.display()
            ),
        )?;
        run_logged(
            "pacstrap",
            &[
                "-C",
                off_conf.to_str().unwrap(),
                "-K",
                "/mnt",
                "base",
                "linux",
                "linux-firmware",
                "wireless-regdb",
                "sof-firmware",
                "btrfs-progs",
                "efibootmgr",
                "git",
                "sudo",
                "openssh",
                "qemu-guest-agent",
                "networkmanager",
                "wpa_supplicant",
                "bluez",
                "bluez-utils",
                "hyprland",
                "kitty",
                "rofi",
                "waybar",
                "pipewire",
                "wireplumber",
                "mesa",
                "seatd",
                "polkit",
                "gtk3",
                "hyprpolkitagent",
                "xdg-desktop-portal-hyprland",
                "mako",
                "awww",
                "matugen",
                "thunar",
                "mousepad",
                "firefox",
                "papirus-icon-theme",
                "ttf-jetbrains-mono-nerd",
                "ttf-atkinson-hyperlegible",
                "ttf-dejavu",
                "otf-font-awesome",
                "noto-fonts",
                "noto-fonts-emoji",
                "brightnessctl",
                "pamixer",
                "playerctl",
                "jq",
                "socat",
                "grim",
                "slurp",
                "wl-clipboard",
                "cliphist",
                "expac",
                "fzf",
                "python-gobject",
                "python-rich",
                "alonix-core",
            ],
            None,
        )?;
    } else {
        run_logged("pacstrap", &["-K", "/mnt", "base", "linux", "btrfs-progs", "networkmanager", "sudo", "git", "efibootmgr"], None)?;
    }

    // 5. Configure system
    emit_stage(5, 7, "configure", "Configuring fstab, hostname, keyring & release channel...");
    let fstab = capture("genfstab", &["-U", "/mnt"])?;
    fs::write("/mnt/etc/fstab", fstab)?;
    fs::write("/mnt/etc/hostname", format!("{hostname}\n"))?;
    fs::write("/mnt/etc/locale.conf", "LANG=en_US.UTF-8\n")?;
    if let Ok(lg) = fs::read_to_string("/mnt/etc/locale.gen") {
        let updated = lg.replace("#en_US.UTF-8 UTF-8", "en_US.UTF-8 UTF-8");
        let _ = fs::write("/mnt/etc/locale.gen", updated);
        let _ = run_logged("arch-chroot", &["/mnt", "locale-gen"], None);
    }

    fs::copy(keyring, "/mnt/root/alonix-trusted.gpg")?;
    let fpr_out = capture("gpg", &["--show-keys", "--with-colons", "/mnt/root/alonix-trusted.gpg"])?;
    run_logged("arch-chroot", &["/mnt", "pacman-key", "--add", "/root/alonix-trusted.gpg"], None)?;
    for line in fpr_out.lines() {
        if line.starts_with("fpr:") {
            if let Some(fpr) = line.split(':').nth(9) {
                run_logged("arch-chroot", &["/mnt", "pacman-key", "--lsign-key", fpr], None)?;
            }
        }
    }
    let _ = fs::remove_file("/mnt/root/alonix-trusted.gpg");

    let effective_url = repo_url.unwrap_or(DEFAULT_REPO_URL);
    if let Ok(mut pconf) = fs::read_to_string("/mnt/etc/pacman.conf") {
        if !pconf.contains("[alonix-lab]") {
            pconf.push_str(&format!(
                "\n[alonix-lab]\nSigLevel = Required DatabaseRequired\nServer = {effective_url}\n"
            ));
            fs::write("/mnt/etc/pacman.conf", pconf)?;
        }
    }
    let _ = fs::remove_file("/mnt/etc/alonix/repo-pending");
    fs::write("/mnt/etc/alonix-esp-sync", "enabled=1\n")?;
    if !plan.efi_fs_uuid.is_empty() {
        fs::write("/mnt/etc/alonix-esp-uuid", format!("{}\n", plan.efi_fs_uuid))?;
    }

    // 6. Bootloader
    emit_stage(6, 7, "boot", "Installing UEFI systemd-boot & syncing kernel to /efi...");
    if run_logged("arch-chroot", &["/mnt", "bootctl", "--esp-path=/efi", "install"], None).is_err() {
        run_logged("arch-chroot", &["/mnt", "bootctl", "--esp-path=/efi", "install", "--no-variables"], None)?;
    }
    fs::create_dir_all("/mnt/efi/loader/entries")?;
    fs::write("/mnt/efi/loader/loader.conf", "default alonix.conf\ntimeout 3\n")?;
    run_logged("arch-chroot", &["/mnt", "alonix-esp-sync"], None)?;
    fs::write(
        "/mnt/efi/loader/entries/alonix.conf",
        format!(
            "title   Alonix Linux\nlinux   /EFI/alonix/vmlinuz-linux\ninitrd  /EFI/alonix/initramfs-linux.img\noptions root=PARTUUID={} rootflags=subvol=@ rw quiet\n",
            plan.target_partuuid
        ),
    )?;

    // 7. User & Desktop
    emit_stage(7, 7, "user", "Creating user account, desktop session & finishing...");
    let id_ok = Command::new("arch-chroot")
        .args(["/mnt", "id", username])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    if !id_ok {
        run_logged("arch-chroot", &["/mnt", "useradd", "-m", "-G", "wheel,seat,video", "-s", "/bin/bash", username], None)?;
    } else {
        run_logged("arch-chroot", &["/mnt", "usermod", "-aG", "wheel,seat,video", username], None)?;
    }
    run_logged("arch-chroot", &["/mnt", "chpasswd"], Some(&format!("{username}:{password}\n")))?;
    let sudoers = PathBuf::from("/mnt/etc/sudoers.d/10-wheel-alonix");
    fs::write(&sudoers, "%wheel ALL=(ALL:ALL) ALL\n")?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&sudoers, fs::Permissions::from_mode(0o440))?;
    }

    run_logged("arch-chroot", &["/mnt", "systemctl", "enable", "NetworkManager", "bluetooth", "sshd", "qemu-guest-agent", "seatd"], None)?;
    run_logged("arch-chroot", &["/mnt", "su", "-", username, "-c", "alonix init && alonix sync-system"], None)?;

    let tty1_dir = PathBuf::from("/mnt/etc/systemd/system/getty@tty1.service.d");
    fs::create_dir_all(&tty1_dir)?;
    fs::write(
        tty1_dir.join("autologin.conf"),
        format!("[Service]\nExecStart=\nExecStart=-/sbin/agetty -o '-p -f -- \\u' --noclear --autologin {username} %I $TERM\n"),
    )?;
    let bp = PathBuf::from(format!("/mnt/home/{username}/.bash_profile"));
    fs::write(
        &bp,
        "[[ -f ~/.bashrc ]] && . ~/.bashrc\nif [[ -z \"${DISPLAY:-}\" && -z \"${WAYLAND_DISPLAY:-}\" && \"$(tty)\" == \"/dev/tty1\" ]]; then\n  if command -v start-hyprland >/dev/null 2>&1; then\n    exec dbus-run-session start-hyprland\n  else\n    exec dbus-run-session Hyprland\n  fi\nfi\n",
    )?;
    let owner = format!("{username}:{username}");
    let chroot_bp = format!("/home/{username}/.bash_profile");
    run_logged("arch-chroot", &["/mnt", "chown", &owner, &chroot_bp], None)?;

    let _ = Command::new("pkill").args(["-f", "/mnt"]).status();
    let _ = Command::new("sync").status();
    if Command::new("umount").args(["-R", "/mnt"]).status().map(|s| !s.success()).unwrap_or(true) {
        let _ = Command::new("umount").args(["-l", "-R", "/mnt"]).status();
    }

    emit_stage(7, 7, "complete", "Alonix Linux installation complete.");
    Ok(())
}
