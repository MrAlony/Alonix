use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Zone {
    AlonixSystem,
    Pack(String),
    MyAlonixPersonal,
    MyAlonixMachine,
}

impl std::fmt::Display for Zone {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Zone::AlonixSystem => write!(f, "Alonix System"),
            Zone::Pack(id) => write!(f, "Pack ({id})"),
            Zone::MyAlonixPersonal => write!(f, "My Alonix (Personal)"),
            Zone::MyAlonixMachine => write!(f, "My Alonix (Machine)"),
        }
    }
}

#[derive(Debug, Clone)]
pub struct AlonixPaths {
    pub system_dir: PathBuf,
    pub profile_dir: PathBuf,
    pub data_dir: PathBuf,
    pub config_dir: PathBuf,
    pub machine_id: String,
}

impl AlonixPaths {
    pub fn discover() -> io::Result<Self> {
        let home = env::var_os("HOME")
            .map(PathBuf::from)
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "HOME is not set"))?;

        let config_dir = env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".config"));

        let data_dir = env::var_os("XDG_DATA_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".local/share"))
            .join("alonix");

        let system_dir = env::var_os("ALONIX_SYSTEM_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/usr/share/alonix"));

        let profile_dir = env::var_os("ALONIX_PROFILE_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| config_dir.join("alonix/my-alonix"));

        let machine_id = env::var("ALONIX_HOST")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(read_hostname);

        Ok(Self {
            system_dir,
            profile_dir,
            data_dir,
            config_dir,
            machine_id,
        })
    }

    pub fn lock_file(&self) -> PathBuf {
        self.data_dir.join("alonix.lock")
    }

    pub fn state_file(&self) -> PathBuf {
        self.data_dir.join("state.toml")
    }

    pub fn packs_dir(&self) -> PathBuf {
        self.data_dir.join("packs")
    }

    pub fn profile_state_file(&self) -> PathBuf {
        self.profile_dir.join("profile.toml")
    }
}

fn read_hostname() -> String {
    if let Ok(name) = fs::read_to_string("/etc/hostname") {
        let trimmed = name.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    "default-host".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct ProfileState {
    #[serde(default)]
    pub enabled_packs: Vec<String>,
    #[serde(default)]
    pub pack_priorities: BTreeMap<String, u32>,
    #[serde(default)]
    pub conflict_resolutions: BTreeMap<String, String>,
    #[serde(default)]
    pub applied_checksums: BTreeMap<String, String>,
    #[serde(default)]
    pub system_checksums: BTreeMap<String, String>,
}

impl ProfileState {
    pub fn load(path: &Path) -> io::Result<Self> {
        if !path.exists() {
            return Ok(Self::default());
        }
        let raw = fs::read_to_string(path)?;
        toml::from_str(&raw).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
    }

    pub fn save(&self, path: &Path) -> io::Result<()> {
        let raw = toml::to_string_pretty(self)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        crate::fs_atomic::atomic_write(path, raw.as_bytes())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolvedValue {
    pub key: String,
    pub value: String,
    pub owner: Zone,
    pub conflicting_packs: Vec<String>,
}
