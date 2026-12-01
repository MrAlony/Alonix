mod calc;
mod index;
mod matcher;
mod theme;

use index::{ItemKind, MenuItem};
use matcher::FrecencyStore;
use std::env;
use std::fs;
use std::io::{IsTerminal, Write};
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use theme::{TuiPalette, paint};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Tab {
    All,
    Apps,
    Dusky,
    Actions,
}

impl Tab {
    fn from_key(s: &str) -> Self {
        match s {
            "f2" | "apps" => Self::Apps,
            "f3" | "dusky" => Self::Dusky,
            "f4" | "actions" => Self::Actions,
            _ => Self::All,
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::All => "all",
            Self::Apps => "apps",
            Self::Dusky => "dusky",
            Self::Actions => "actions",
        }
    }

    fn matches(self, kind: ItemKind) -> bool {
        match self {
            Self::All => true,
            Self::Apps => kind == ItemKind::App,
            Self::Dusky => kind == ItemKind::Dusky,
            Self::Actions => kind == ItemKind::Action,
        }
    }
}

fn pidfile_path() -> PathBuf {
    let runtime = env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    runtime.join("dusky-spotlight-tui.pid")
}

fn toggle_existing_instance() -> bool {
    let path = pidfile_path();
    let Ok(raw) = fs::read_to_string(&path) else {
        return false;
    };
    let Ok(pid) = raw.trim().parse::<i32>() else {
        return false;
    };
    let Ok(comm) = fs::read_to_string(format!("/proc/{pid}/comm")) else {
        return false;
    };
    if !matches!(comm.trim(), "dusky_menu" | "kitty" | "fzf") {
        return false;
    }
    unsafe { libc::kill(pid, libc::SIGTERM) == 0 }
}

struct PidGuard(PathBuf);

impl Drop for PidGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn format_row(item: &MenuItem, palette: &TuiPalette) -> String {
    let accent = palette.get("accent");
    let secondary = palette.get("secondary");
    let tertiary = palette.get("tertiary");
    let (glyph, badge, badge_color) = match item.kind {
        ItemKind::App => ("󰀻", "App", secondary),
        ItemKind::Dusky => ("󰒓", "Dusky", accent),
        ItemKind::Action => ("󰌧", "Action", tertiary),
    };
    let icon_part = paint(glyph, badge_color, false);
    let badge_part = paint(badge, badge_color, true);
    let clean_title = item.title.replace(['\t', '\n', '\r'], " ");
    let clean_cat = item.category.replace(['\t', '\n', '\r'], " ");
    let display = format!("{icon_part}  {clean_title}  \x1b[2m{clean_cat}\x1b[0m  {badge_part}");
    format!("{}\t{display}", item.id)
}

fn format_calc_row(expr: &str, value: &str, palette: &TuiPalette) -> String {
    let green = palette.get("profile_green");
    let color = if green.is_empty() {
        palette.get("success")
    } else {
        green
    };
    let icon = paint("󰃬", color, false);
    let val = paint(&format!("= {value}"), color, true);
    let display = format!("{icon}  {val}  \x1b[2m{expr} · Enter to copy\x1b[0m");
    format!("calc:{value}\t{display}")
}

fn ranked_lines(items: &[MenuItem], tab: Tab, query: &str, palette: &TuiPalette) -> Vec<String> {
    let frecency = FrecencyStore::load();
    let now = matcher::now_secs();
    let mut scored: Vec<(i64, usize)> = Vec::new();

    for (idx, item) in items.iter().enumerate() {
        if !tab.matches(item.kind) {
            continue;
        }
        let bonus = frecency.bonus(&item.id, now);
        if let Some(score) = matcher::score_item(
            query,
            &item.title_lower,
            &item.title_words,
            &item.category_lower,
            &item.keywords_lower,
            bonus,
        ) {
            scored.push((score, idx));
        }
    }

    scored.sort_by(|a, b| {
        b.0.cmp(&a.0)
            .then_with(|| items[a.1].title_lower.cmp(&items[b.1].title_lower))
    });

    let mut out = Vec::with_capacity(scored.len() + 1);
    if let Some(value) = calc::eval_math(query) {
        out.push(format_calc_row(query.trim(), &value, palette));
    }
    for (_, idx) in scored {
        out.push(format_row(&items[idx], palette));
    }
    out
}

fn print_preview(target: &str) {
    let palette = TuiPalette::load();
    let accent = palette.get("accent");
    let muted = palette.get("fg_muted");
    let border = palette.get("border");
    let success = {
        let g = palette.get("profile_green");
        if g.is_empty() {
            palette.get("success")
        } else {
            g
        }
    };

    if let Some(val) = target.strip_prefix("calc:") {
        println!("\n  {}", paint(&format!("= {val}"), success, true));
        println!("  {}", paint("────────────────────────────────────", border, false));
        println!("\n  {}", paint("Press Enter to copy result to clipboard.", muted, false));
        return;
    }

    let items = index::load_or_build(false);
    let Some(item) = items.iter().find(|i| i.id == target) else {
        return;
    };

    println!("\n  {}", paint(&item.title, accent, true));
    println!("  {}", paint(&item.category, muted, false));
    println!("  {}", paint("────────────────────────────────────", border, false));
    let cmd_str = item.argv.join(" ");
    println!("\n  {}  {}", paint("Command:", muted, false), cmd_str);
    if !item.keywords.is_empty() {
        println!("  {}  {}", paint("Tags:   ", muted, false), item.keywords);
    }
}

fn copy_to_clipboard(value: &str, expr: &str) {
    if let Ok(mut child) = Command::new("wl-copy")
        .arg(value)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    {
        let _ = child.wait();
    }
    let _ = Command::new("notify-send")
        .args(["-a", "Dusky Spotlight", "Copied Result", &format!("{expr} = {value}")])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
}

fn spawn_item(item: &MenuItem) {
    if item.argv.is_empty() {
        return;
    }
    let mut cmd = Command::new("dusky-run");
    cmd.arg("--");
    cmd.args(&item.argv);
    if let Some(dir) = &item.workdir {
        cmd.current_dir(dir);
    }
    for (k, _) in env::vars() {
        if k.starts_with("ROFI_") {
            cmd.env_remove(k);
        }
    }
    cmd.stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    unsafe {
        cmd.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }
    let _ = cmd.spawn();
}

fn run_tui(self_exe: &str, initial_query: String, force_rebuild: bool) {
    let items = index::load_or_build(force_rebuild);
    let palette = TuiPalette::load();
    let accent = palette.get("accent");
    let mut tab = Tab::All;
    let mut query = initial_query;

    loop {
        let tabs = [
            ("F1", "󰀻", "All", Tab::All),
            ("F2", "󰀻", "Apps", Tab::Apps),
            ("F3", "󰒓", "Dusky", Tab::Dusky),
            ("F4", "󰌧", "Actions", Tab::Actions),
        ];
        let header = tabs
            .into_iter()
            .map(|(k, glyph, name, t)| {
                if tab == t {
                    paint(&format!("▸ {glyph} {k} {name}"), accent, true)
                } else {
                    format!("\x1b[2m{glyph} {k} {name}\x1b[0m")
                }
            })
            .collect::<Vec<_>>()
            .join("   ");

        let footer = "Enter Launch  ·  Alt+V Preview  ·  F1-F4 Filter  ·  Esc Close";
        let reload_cmd = format!(
            "{} --search {} {{q}}",
            shell_quote(self_exe),
            tab.as_str()
        );
        let preview_cmd = format!("{} --preview {{1}}", shell_quote(self_exe));

        let mut args = vec![
            "--layout=reverse".to_string(),
            "--ansi".to_string(),
            "--margin=0,1".to_string(),
            "--padding=1,2".to_string(),
            "--header-first".to_string(),
            "--border=rounded".to_string(),
            "--border-label= 󰍉 Dusky Spotlight ".to_string(),
            "--input-border=rounded".to_string(),
            "--header-border=bottom".to_string(),
            "--footer-border=top".to_string(),
            "--ghost=Search apps, Dusky tools, actions, or math…".to_string(),
            "--prompt=󰍉  ".to_string(),
            "--no-multi".to_string(),
            "--delimiter=\t".to_string(),
            "--with-nth=2".to_string(),
            "--pointer=▌".to_string(),
            "--ellipsis=…".to_string(),
            "--info=inline-right".to_string(),
            "--cycle".to_string(),
            "--disabled".to_string(),
            "--no-sort".to_string(),
            "--print-query".to_string(),
            "--expect=f1,f2,f3,f4".to_string(),
            format!("--query={query}"),
            format!("--header={header}"),
            format!("--footer={footer}"),
            format!("--bind=change:reload-sync:{reload_cmd}"),
            format!("--preview={preview_cmd}"),
            "--preview-window=right,40%,wrap,border-rounded,hidden,<80(down,35%,border-rounded,hidden)".to_string(),
            "--bind=alt-v:toggle-preview".to_string(),
        ];

        let scheme = palette.fzf_colors();
        if !scheme.is_empty() {
            args.push(format!("--color={}", scheme.join(",")));
        }

        let initial_rows = ranked_lines(&items, tab, &query, &palette).join("\n");

        let mut child = match Command::new("fzf")
            .args(&args)
            .env("FZF_DEFAULT_OPTS", "")
            .env("FZF_DEFAULT_OPTS_FILE", "")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
        {
            Ok(c) => c,
            Err(_) => return,
        };

        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(initial_rows.as_bytes());
        }

        let Ok(output) = child.wait_with_output() else {
            return;
        };
        let code = output.status.code().unwrap_or(130);
        if code != 0 && code != 1 {
            return;
        }

        let stdout = String::from_utf8_lossy(&output.stdout);
        let mut lines = stdout.lines();
        let next_query = lines.next().unwrap_or("").to_string();
        let key = lines.next().unwrap_or("");
        let selection = lines.next().unwrap_or("");

        if matches!(key, "f1" | "f2" | "f3" | "f4") {
            tab = Tab::from_key(key);
            query = next_query;
            continue;
        }

        let target = selection.split('\t').next().unwrap_or("");
        if target.is_empty() {
            return;
        }

        if let Some(val) = target.strip_prefix("calc:") {
            copy_to_clipboard(val, next_query.trim());
            return;
        }

        if let Some(item) = items.iter().find(|i| i.id == target) {
            let mut frecency = FrecencyStore::load();
            frecency.record(&item.id);
            spawn_item(item);
        }
        return;
    }
}

fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn pango_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

fn rofi_pidfile() -> PathBuf {
    let runtime = env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    runtime.join("dusky-spotlight.rofi.pid")
}

fn close_rofi_if_open() -> bool {
    let path = rofi_pidfile();
    let Ok(raw) = fs::read_to_string(&path) else {
        return false;
    };
    let Ok(pid) = raw.trim().parse::<i32>() else {
        return false;
    };
    let Ok(cmdline) = fs::read(format!("/proc/{pid}/cmdline")) else {
        return false;
    };
    let exe_ok = cmdline
        .split(|&b| b == 0)
        .next()
        .and_then(|first| first.rsplit(|&b| b == b'/').next())
        .is_some_and(|name| name == b"rofi");
    if !exe_ok {
        return false;
    }
    unsafe { libc::kill(pid, libc::SIGTERM) == 0 }
}

fn run_rofi_menu() {
    let mut items = index::load_or_build(false);
    let mut frecency = FrecencyStore::load();
    let now = matcher::now_secs();
    items.sort_by(|a, b| {
        frecency
            .bonus(&b.id, now)
            .cmp(&frecency.bonus(&a.id, now))
            .then_with(|| a.title_lower.cmp(&b.title_lower))
    });

    let event = env::var("ROFI_RETV").unwrap_or_else(|_| "0".to_string());
    let mut path = env::var("ROFI_DATA").unwrap_or_default();
    let selected = env::var("ROFI_INFO").unwrap_or_default();

    let mut categories: Vec<String> = Vec::new();
    for item in &items {
        let top = item.category.split(" › ").next().unwrap_or(&item.category);
        if !top.is_empty() && !categories.iter().any(|c| c == top) {
            categories.push(top.to_string());
        }
    }
    categories.sort_by_key(|a| a.to_ascii_lowercase());

    if event == "10" || selected == "back" {
        path.clear();
    } else if event == "1" {
        if let Some(cat) = selected.strip_prefix("group:") {
            path = cat.to_string();
        } else if let Some(item) = items.iter().find(|i| i.id == selected) {
            frecency.record(&item.id);
            spawn_item(item);
            return;
        }
    }

    let prompt = if path.is_empty() {
        "󰍉  Spotlight".to_string()
    } else {
        format!("󰉋  {path}")
    };
    println!("\0data\x1f{path}");
    println!("\0prompt\x1f{prompt}");
    println!("\0markup-rows\x1ftrue");
    println!("\0no-custom\x1ftrue");
    println!("\0use-hot-keys\x1ftrue");
    if path.is_empty() {
        println!("\0message\x1f<b>Spotlight</b>  <span alpha='45%'>│</span>  <span alpha='75%'>Type to search apps &amp; actions, or open a category</span>");
        for cat in &categories {
            let icon = match cat.as_str() {
                "Applications" => "view-app-grid-symbolic,system-run",
                "Dusky" | "System" => "preferences-system",
                "Software" => "system-software-install",
                "Tools" => "applications-accessories",
                _ => "folder",
            };
            let esc = pango_escape(cat);
            let display = format!("<b>{esc}</b>  <span size='small' alpha='65%'>·  Category</span>  <span size='small' alpha='70%'>󰅂</span>");
            println!("{esc}\0display\x1f{display}\x1ficon\x1f{icon}\x1finfo\x1fgroup:{cat}\x1fmeta\x1f{cat}");
        }
    } else {
        let esc_path = pango_escape(&path);
        println!("\0message\x1f<b>{esc_path}</b>  <span alpha='45%'>│</span>  <span alpha='75%'>Alt+← Back</span>");
    }

    for item in &items {
        let top = item.category.split(" › ").next().unwrap_or(&item.category);
        if !path.is_empty() && top != path {
            continue;
        }
        let esc_title = pango_escape(&item.title);
        let context = if path.is_empty() || item.category != path {
            format!("  <span size='small' alpha='65%'>·  {}</span>", pango_escape(&item.category))
        } else {
            String::new()
        };
        let display = format!("<b>{esc_title}</b>{context}");
        let meta = format!("{} {} {}", item.id, item.keywords, item.category);
        println!(
            "{esc_title}\0display\x1f{display}\x1ficon\x1f{}\x1finfo\x1f{}\x1fmeta\x1f{meta}",
            item.icon, item.id
        );
    }

    if !path.is_empty() {
        println!("Back\0display\x1f<b>Back</b>  <span size='small' alpha='65%'>·  Previous level</span>\x1ficon\x1fgo-previous\x1finfo\x1fback");
    }
}

fn dismiss_other_rofi() {
    let uid = unsafe { libc::getuid() }.to_string();
    let _ = Command::new("pkill")
        .args(["-u", &uid, "-x", "rofi"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    for _ in 0..30 {
        let alive = Command::new("pgrep")
            .args(["-u", &uid, "-x", "rofi"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success());
        if !alive {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
}

fn launch_rofi(self_exe: &str, filter: &str) {
    if close_rofi_if_open() {
        return;
    }
    dismiss_other_rofi();
    let pidfile = rofi_pidfile();
    let theme_str = r#"
        window { width: 580px; }
        entry { placeholder: "Search apps, tools & actions…"; }
    "#;
    let modi = format!("spotlight:{} --rofi-menu", shell_quote(self_exe));
    let mut cmd = Command::new("rofi");
    cmd.args([
        "-pid",
        &pidfile.to_string_lossy(),
        "-show",
        "spotlight",
        "-modes",
        &modi,
        "-matching",
        "normal",
        "-sort",
        "-sorting-method",
        "fzf",
        "-kb-custom-1",
        "Alt+Left",
        "-filter",
        filter,
        "-theme-str",
        theme_str,
    ]);
    for (k, _) in env::vars() {
        if k.starts_with("ROFI_") {
            cmd.env_remove(k);
        }
    }
    let _ = cmd.status();
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();

    if args.first().is_some_and(|a| a == "--check") {
        let items = index::load_or_build(true);
        let apps = items.iter().filter(|i| i.kind == ItemKind::App).count();
        let dusky = items.iter().filter(|i| i.kind == ItemKind::Dusky).count();
        let acts = items.iter().filter(|i| i.kind == ItemKind::Action).count();
        println!(
            "dusky_spotlight: {acts} custom actions, {dusky} Dusky Center actions, {apps} apps (total {})",
            items.len()
        );
        return;
    }

    if args.first().is_some_and(|a| a == "--rofi-menu") {
        run_rofi_menu();
        return;
    }

    let self_exe = env::current_exe()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|_| "dusky_spotlight".to_string());

    if args.first().is_some_and(|a| a == "--rofi") {
        let filter = args[1..].join(" ");
        launch_rofi(&self_exe, &filter);
        return;
    }

    if args.first().is_some_and(|a| a == "--search") {
        let tab = args.get(1).map(|s| Tab::from_key(s)).unwrap_or(Tab::All);
        let query = args.get(2..).map(|s| s.join(" ")).unwrap_or_default();
        let items = index::load_or_build(false);
        let palette = TuiPalette::load();
        for line in ranked_lines(&items, tab, &query, &palette) {
            println!("{line}");
        }
        return;
    }

    if args.first().is_some_and(|a| a == "--preview") {
        if let Some(target) = args.get(1) {
            print_preview(target);
        }
        return;
    }

    if args.first().is_some_and(|a| a == "--tui") {
        let in_kitty = env::var_os("KITTY_WINDOW_ID").is_some();
        if !std::io::stdin().is_terminal() || !in_kitty {
            if toggle_existing_instance() {
                return;
            }
            let mut cmd = Command::new("kitty");
            cmd.args([
                "--class",
                "dusky_tui",
                "--title",
                "Dusky Spotlight",
                "-e",
                &self_exe,
                "--tui",
            ]);
            let err = cmd.exec();
            eprintln!("Failed to launch kitty: {err}");
            std::process::exit(1);
        }

        let pid_path = pidfile_path();
        let _ = fs::write(&pid_path, std::process::id().to_string());
        let _guard = PidGuard(pid_path);
        run_tui(&self_exe, String::new(), false);
        return;
    }

    if args.first().is_some_and(|a| a == "--rebuild") {
        let _ = index::load_or_build(true);
        let filter = args[1..].join(" ");
        launch_rofi(&self_exe, &filter);
        return;
    }

    let filter = args.join(" ");
    launch_rofi(&self_exe, &filter);
}
