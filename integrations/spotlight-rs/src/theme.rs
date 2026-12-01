use serde::Deserialize;
use std::{collections::HashMap, fs, path::PathBuf};

#[derive(Debug, Clone, Default)]
pub struct TuiPalette {
    pub colors: HashMap<String, String>,
}

#[derive(Deserialize)]
struct RawPalette(HashMap<String, serde_json::Value>);

impl TuiPalette {
    pub fn load() -> Self {
        let config_dir = std::env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".config")
            });
        let path = config_dir.join("matugen/generated/dusky_tui.json");
        let Ok(raw) = fs::read_to_string(path) else {
            return Self::default();
        };
        let Ok(RawPalette(map)) = serde_json::from_str::<RawPalette>(&raw) else {
            return Self::default();
        };
        let colors = map
            .into_iter()
            .filter_map(|(k, v)| {
                let s = v.as_str()?;
                (s.len() == 7 && s.starts_with('#') && s[1..].bytes().all(|b| b.is_ascii_hexdigit()))
                    .then(|| (k, s.to_string()))
            })
            .collect();
        Self { colors }
    }

    pub fn get(&self, key: &str) -> &str {
        self.colors.get(key).map(String::as_str).unwrap_or("")
    }

    pub fn fzf_colors(&self) -> Vec<String> {
        let fields = [
            ("bg", "bg"),
            ("fg", "fg"),
            ("bg+", "card_hover"),
            ("fg+", "fg"),
            ("border", "border"),
            ("preview-bg", "card_bg"),
            ("preview-border", "border"),
            ("input-border", "border"),
            ("header-border", "border"),
            ("footer-border", "border"),
            ("header", "fg_muted"),
            ("prompt", "accent"),
            ("pointer", "accent"),
            ("spinner", "accent"),
            ("hl", "accent"),
            ("hl+", "accent"),
            ("info", "fg_muted"),
            ("label", "accent"),
            ("ghost", "fg_muted"),
            ("footer", "fg_muted"),
            ("separator", "border"),
        ];
        fields
            .into_iter()
            .filter_map(|(fzf_name, key)| {
                let hex = self.get(key);
                (!hex.is_empty()).then(|| format!("{fzf_name}:{hex}"))
            })
            .collect()
    }
}

pub fn paint(text: &str, hex: &str, bold: bool) -> String {
    if hex.len() != 7 || !hex.starts_with('#') {
        return if bold {
            format!("\x1b[1m{text}\x1b[0m")
        } else {
            text.to_string()
        };
    }
    let Ok(r) = u8::from_str_radix(&hex[1..3], 16) else {
        return text.to_string();
    };
    let Ok(g) = u8::from_str_radix(&hex[3..5], 16) else {
        return text.to_string();
    };
    let Ok(b) = u8::from_str_radix(&hex[5..7], 16) else {
        return text.to_string();
    };
    if bold {
        format!("\x1b[1;38;2;{r};{g};{b}m{text}\x1b[0m")
    } else {
        format!("\x1b[38;2;{r};{g};{b}m{text}\x1b[0m")
    }
}
