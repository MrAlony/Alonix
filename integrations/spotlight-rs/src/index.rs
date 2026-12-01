use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet},
    env, fs,
    path::{Path, PathBuf},
    time::UNIX_EPOCH,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ItemKind {
    Action,
    App,
    Dusky,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MenuItem {
    pub id: String,
    pub title: String,
    pub icon: String,
    pub category: String,
    pub keywords: String,
    pub kind: ItemKind,
    pub argv: Vec<String>,
    pub workdir: Option<String>,
    #[serde(skip)]
    pub title_lower: String,
    #[serde(skip)]
    pub title_words: Vec<String>,
    #[serde(skip)]
    pub category_lower: String,
    #[serde(skip)]
    pub keywords_lower: String,
}

impl MenuItem {
    pub fn prepare(&mut self) {
        self.title_lower = self.title.to_ascii_lowercase();
        self.title_words = self
            .title_lower
            .split(|c: char| !c.is_alphanumeric())
            .filter(|w| !w.is_empty())
            .map(str::to_string)
            .collect();
        self.category_lower = self.category.to_ascii_lowercase();
        self.keywords_lower = self.keywords.to_ascii_lowercase();
    }
}

#[derive(Serialize, Deserialize)]
struct CachedIndex {
    stamps: Vec<(String, u64)>,
    items: Vec<MenuItem>,
}

fn home_dir() -> PathBuf {
    PathBuf::from(env::var_os("HOME").unwrap_or_default())
}

fn config_dir() -> PathBuf {
    env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home_dir().join(".config"))
}

fn data_dir() -> PathBuf {
    env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home_dir().join(".local/share"))
}

fn cache_path() -> PathBuf {
    env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home_dir().join(".cache"))
        .join("dusky-spotlight/index.json")
}

fn expand_path(s: &str) -> String {
    let home = home_dir().to_string_lossy().into_owned();
    let replaced = s.replace("$HOME", &home);
    if let Some(rest) = replaced.strip_prefix("~/") {
        format!("{home}/{rest}")
    } else if replaced == "~" {
        home
    } else {
        replaced
    }
}

fn which_exists(cmd: &str) -> bool {
    let expanded = expand_path(cmd);
    let p = Path::new(&expanded);
    if expanded.contains('/') {
        return p.is_file();
    }
    let Some(paths) = env::var_os("PATH") else {
        return false;
    };
    env::split_paths(&paths).any(|dir| dir.join(p).is_file())
}

fn mtime_secs(path: &Path) -> u64 {
    fs::metadata(path)
        .and_then(|m| m.modified())
        .and_then(|t| t.duration_since(UNIX_EPOCH).map_err(std::io::Error::other))
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn watched_paths() -> Vec<PathBuf> {
    let cfg = config_dir();
    let data = data_dir();
    vec![
        data.join("dusky-desktop/actions.toml"),
        cfg.join("dusky-desktop/actions.toml"),
        cfg.join("dusky/dusky_config.toml"),
        PathBuf::from("/usr/share/dusky_center/dusky_config.toml"),
        data.join("applications"),
        PathBuf::from("/usr/share/applications"),
        PathBuf::from("/usr/local/share/applications"),
        PathBuf::from("/var/lib/flatpak/exports/share/applications"),
    ]
}

fn current_stamps() -> Vec<(String, u64)> {
    watched_paths()
        .into_iter()
        .map(|p| (p.to_string_lossy().into_owned(), mtime_secs(&p)))
        .collect()
}

pub fn load_or_build(force_rebuild: bool) -> Vec<MenuItem> {
    let stamps = current_stamps();
    let cache_file = cache_path();

    if !force_rebuild
        && let Ok(raw) = fs::read_to_string(&cache_file)
        && let Ok(mut cached) = serde_json::from_str::<CachedIndex>(&raw)
        && cached.stamps == stamps
    {
        for item in &mut cached.items {
            item.prepare();
        }
        return cached.items;
    }

    let mut items = Vec::new();
    let mut seen_titles: HashSet<String> = HashSet::new();

    for mut item in load_custom_actions() {
        let key = item.title.to_ascii_lowercase();
        if seen_titles.insert(key) {
            item.prepare();
            items.push(item);
        }
    }

    for mut item in load_desktop_apps() {
        let key = item.title.to_ascii_lowercase();
        if seen_titles.insert(key) {
            item.prepare();
            items.push(item);
        }
    }

    for mut item in load_dusky_center_actions() {
        let key = item.title.to_ascii_lowercase();
        if seen_titles.insert(key) {
            item.prepare();
            items.push(item);
        }
    }

    items.sort_by(|a, b| a.title_lower.cmp(&b.title_lower));

    if let Some(parent) = cache_file.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let payload = CachedIndex {
        stamps,
        items: items.clone(),
    };
    if let Ok(json) = serde_json::to_string(&payload) {
        let tmp = cache_file.with_extension("json.tmp");
        if fs::write(&tmp, json).is_ok() {
            let _ = fs::rename(tmp, &cache_file);
        }
    }

    items
}

fn load_custom_actions() -> Vec<MenuItem> {
    let mut merged: HashMap<String, toml::Value> = HashMap::new();
    let sources = [
        data_dir().join("dusky-desktop/actions.toml"),
        config_dir().join("dusky-desktop/actions.toml"),
    ];
    for source in sources {
        let Ok(raw) = fs::read_to_string(&source) else {
            continue;
        };
        let Ok(doc) = toml::from_str::<toml::Value>(&raw) else {
            continue;
        };
        if let Some(table) = doc.get("actions").and_then(|v| v.as_table()) {
            for (k, v) in table {
                merged.insert(k.clone(), v.clone());
            }
        }
    }

    let mut out = Vec::new();
    for (key, entry) in merged {
        let Some(table) = entry.as_table() else {
            continue;
        };
        let Some(label) = table.get("label").and_then(|v| v.as_str()).map(str::trim) else {
            continue;
        };
        if label.is_empty() {
            continue;
        }
        let Some(raw_argv) = table.get("argv").and_then(|v| v.as_array()) else {
            continue;
        };
        let argv: Vec<String> = raw_argv
            .iter()
            .filter_map(|v| v.as_str().map(expand_path))
            .collect();
        if argv.is_empty() || !which_exists(&argv[0]) {
            continue;
        }
        if let Some(reqs) = table.get("requires").and_then(|v| v.as_array())
            && !reqs
                .iter()
                .all(|r| r.as_str().is_some_and(which_exists))
        {
            continue;
        }
        let category = table
            .get("group")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|p| p.as_str())
                    .collect::<Vec<_>>()
                    .join(" › ")
            })
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "Tools".to_string());
        let keywords = table
            .get("keywords")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();

        let icon = table
            .get("icon")
            .and_then(|v| v.as_str())
            .unwrap_or("applications-accessories")
            .to_string();

        out.push(MenuItem {
            id: format!("action:{key}"),
            title: label.to_string(),
            icon,
            category,
            keywords,
            kind: ItemKind::Action,
            argv,
            workdir: None,
            title_lower: String::new(),
            title_words: Vec::new(),
            category_lower: String::new(),
            keywords_lower: String::new(),
        });
    }
    out
}

fn load_dusky_center_actions() -> Vec<MenuItem> {
    let sources = [
        config_dir().join("dusky/dusky_config.toml"),
        PathBuf::from("/usr/share/dusky_center/dusky_config.toml"),
    ];
    let Some(doc) = sources
        .iter()
        .find_map(|p| fs::read_to_string(p).ok())
        .and_then(|raw| toml::from_str::<toml::Value>(&raw).ok())
    else {
        return Vec::new();
    };
    let Some(pages) = doc.get("pages").and_then(|v| v.as_array()) else {
        return Vec::new();
    };

    let mut out = Vec::new();
    for (p_idx, page) in pages.iter().enumerate() {
        let page_title = page
            .get("title")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if page_title.is_empty() || page_title == "About" {
            continue;
        }
        let page_icon = page
            .get("icon")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("preferences-system");
        let Some(layout) = page.get("layout").and_then(|v| v.as_array()) else {
            continue;
        };
        for (s_idx, section) in layout.iter().enumerate() {
            let sec_title = section
                .get("properties")
                .and_then(|v| v.get("title"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let Some(items) = section.get("items").and_then(|v| v.as_array()) else {
                continue;
            };
            for (i_idx, item) in items.iter().enumerate() {
                let Some(props) = item.get("properties") else {
                    continue;
                };
                let title = props
                    .get("title")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .unwrap_or("");
                if title.is_empty() || title.eq_ignore_ascii_case("reload cc") {
                    continue;
                }
                let Some(on_press) = item.get("on_press") else {
                    continue;
                };
                let op_type = on_press.get("type").and_then(|v| v.as_str()).unwrap_or("");
                let argv = match op_type {
                    "argv" => {
                        let Some(arr) = on_press.get("argv").and_then(|v| v.as_array()) else {
                            continue;
                        };
                        let mut expanded: Vec<String> = arr
                            .iter()
                            .filter_map(|v| v.as_str().map(expand_path))
                            .collect();
                        if expanded.first().is_some_and(|a| a == "dusky-run") {
                            expanded.remove(0);
                        }
                        if expanded.is_empty() || !which_exists(&expanded[0]) {
                            continue;
                        }
                        expanded
                    }
                    "exec" => {
                        let cmd = on_press
                            .get("command")
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .unwrap_or("");
                        if cmd.is_empty() {
                            continue;
                        }
                        vec!["sh".to_string(), "-c".to_string(), cmd.to_string()]
                    }
                    _ => continue,
                };
                let desc = props
                    .get("description")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let icon = props
                    .get("icon")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(page_icon)
                    .to_string();
                let keywords = [page_title, sec_title, desc]
                    .into_iter()
                    .filter(|s| !s.is_empty())
                    .collect::<Vec<_>>()
                    .join(" ");

                let page_id = page
                    .get("id")
                    .and_then(|v| v.as_str())
                    .unwrap_or("page");
                out.push(MenuItem {
                    id: format!("dc:{page_id}_{p_idx}_{s_idx}_{i_idx}"),
                    title: title.to_string(),
                    icon,
                    category: format!("Dusky › {page_title}"),
                    keywords,
                    kind: ItemKind::Dusky,
                    argv,
                    workdir: None,
                    title_lower: String::new(),
                    title_words: Vec::new(),
                    category_lower: String::new(),
                    keywords_lower: String::new(),
                });
            }
        }
    }
    out
}

fn load_desktop_apps() -> Vec<MenuItem> {
    let dirs = [
        data_dir().join("applications"),
        PathBuf::from("/usr/local/share/applications"),
        PathBuf::from("/usr/share/applications"),
        PathBuf::from("/var/lib/flatpak/exports/share/applications"),
    ];
    let mut seen_ids = HashSet::new();
    let mut out = Vec::new();

    for dir in dirs {
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("desktop") {
                continue;
            }
            let Some(file_name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if !seen_ids.insert(file_name.to_string()) {
                continue;
            }
            if let Some(item) = parse_desktop_file(&path, file_name) {
                out.push(item);
            }
        }
    }
    out
}

fn parse_desktop_file(path: &Path, desktop_id: &str) -> Option<MenuItem> {
    let content = fs::read_to_string(path).ok()?;
    let mut in_entry = false;
    let mut entry_type = String::new();
    let mut name = String::new();
    let mut icon = String::new();
    let mut generic = String::new();
    let mut keywords = String::new();
    let mut exec = String::new();
    let mut try_exec = String::new();
    let mut workdir = None;
    let mut no_display = false;
    let mut hidden = false;
    let mut terminal = false;

    for raw_line in content.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            if in_entry {
                break;
            }
            in_entry = line == "[Desktop Entry]";
            continue;
        }
        if !in_entry {
            continue;
        }
        let Some((k, v)) = line.split_once('=') else {
            continue;
        };
        let key = k.trim();
        let val = v.trim();
        match key {
            "Type" => entry_type = val.to_string(),
            "Name" => name = val.to_string(),
            "Icon" => icon = val.to_string(),
            "GenericName" => generic = val.to_string(),
            "Keywords" => keywords = val.replace(';', " "),
            "Exec" => exec = val.to_string(),
            "TryExec" => try_exec = val.to_string(),
            "Path" if !val.is_empty() => workdir = Some(val.to_string()),
            "NoDisplay" => no_display = val.eq_ignore_ascii_case("true"),
            "Hidden" => hidden = val.eq_ignore_ascii_case("true"),
            "Terminal" => terminal = val.eq_ignore_ascii_case("true"),
            _ => {}
        }
    }

    if entry_type != "Application" || no_display || hidden || name.is_empty() || exec.is_empty() {
        return None;
    }
    if !try_exec.is_empty() && !which_exists(&try_exec) {
        return None;
    }

    let mut argv = split_desktop_exec(&exec, &name, path);
    if argv.is_empty() || !which_exists(&argv[0]) {
        return None;
    }
    if terminal {
        let mut wrapped = vec!["kitty".to_string(), "-e".to_string()];
        wrapped.append(&mut argv);
        argv = wrapped;
    }

    let combined_keywords = [generic, keywords, desktop_id.trim_end_matches(".desktop").to_string()]
        .into_iter()
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ");

    Some(MenuItem {
        id: format!("app:{desktop_id}"),
        title: name,
        icon: if icon.is_empty() { "application-x-executable".to_string() } else { icon },
        category: "Applications".to_string(),
        keywords: combined_keywords,
        kind: ItemKind::App,
        argv,
        workdir,
        title_lower: String::new(),
        title_words: Vec::new(),
        category_lower: String::new(),
        keywords_lower: String::new(),
    })
}

fn split_desktop_exec(exec: &str, app_name: &str, desktop_path: &Path) -> Vec<String> {
    let mut args = Vec::new();
    let mut cur = String::new();
    let mut in_single = false;
    let mut in_double = false;
    let mut chars = exec.chars().peekable();

    while let Some(c) = chars.next() {
        match c {
            '\\' if !in_single => {
                if let Some(next) = chars.next() {
                    cur.push(next);
                }
            }
            '\'' if !in_double => in_single = !in_single,
            '"' if !in_single => in_double = !in_double,
            c if c.is_whitespace() && !in_single && !in_double => {
                if !cur.is_empty() {
                    args.push(std::mem::take(&mut cur));
                }
            }
            _ => cur.push(c),
        }
    }
    if !cur.is_empty() {
        args.push(cur);
    }

    let mut cleaned = Vec::with_capacity(args.len());
    for arg in args {
        match arg.as_str() {
            "%f" | "%F" | "%u" | "%U" | "%i" | "%d" | "%D" | "%n" | "%N" | "%v" | "%m" => {}
            "%c" => cleaned.push(app_name.to_string()),
            "%k" => cleaned.push(desktop_path.to_string_lossy().into_owned()),
            _ => cleaned.push(arg.replace("%%", "%")),
        }
    }
    cleaned
}
