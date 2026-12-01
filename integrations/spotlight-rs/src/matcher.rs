use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    fs,
    path::PathBuf,
    time::{SystemTime, UNIX_EPOCH},
};

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct FrecencyEntry {
    pub count: u32,
    pub last_used: u64,
}

#[derive(Debug, Clone, Default)]
pub struct FrecencyStore {
    path: PathBuf,
    entries: HashMap<String, FrecencyEntry>,
}

impl FrecencyStore {
    pub fn load() -> Self {
        let cache_dir = std::env::var_os("XDG_CACHE_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".cache")
            });
        let path = cache_dir.join("dusky-spotlight/frecency.json");
        let entries = fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        Self { path, entries }
    }

    pub fn bonus(&self, key: &str, now: u64) -> i64 {
        let Some(entry) = self.entries.get(key) else {
            return 0;
        };
        let age_hours = now.saturating_sub(entry.last_used) / 3600;
        let recency = match age_hours {
            0..=1 => 140,
            2..=24 => 90,
            25..=168 => 45,
            _ => 15,
        };
        let freq = (entry.count.min(30) as i64) * 12;
        recency + freq
    }

    pub fn record(&mut self, key: &str) {
        let now = now_secs();
        let entry = self.entries.entry(key.to_string()).or_default();
        entry.count = entry.count.saturating_add(1);
        entry.last_used = now;
        if let Some(parent) = self.path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(json) = serde_json::to_string(&self.entries) {
            let tmp = self.path.with_extension("json.tmp");
            if fs::write(&tmp, json).is_ok() {
                let _ = fs::rename(tmp, &self.path);
            }
        }
    }
}

pub fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Scores a single item against space-separated query tokens.
/// Higher is better; `None` means no match.
///
/// Prioritizes:
/// 1. Exact title match
/// 2. Title prefix / word-start match
/// 3. Contiguous substring in title
/// 4. Typo-tolerant Damerau-Levenshtein match on title words (len >= 4)
/// 5. Category / keywords match
pub fn score_item(
    query: &str,
    title_lower: &str,
    title_words: &[String],
    category_lower: &str,
    keywords_lower: &str,
    frecency_bonus: i64,
) -> Option<i64> {
    let q = query.trim().to_ascii_lowercase();
    if q.is_empty() {
        return Some(frecency_bonus);
    }

    let tokens: Vec<&str> = q.split_whitespace().collect();
    if tokens.is_empty() {
        return Some(frecency_bonus);
    }

    let mut total: i64 = 0;

    if title_lower == q {
        total += 2000;
    } else if title_lower.starts_with(&q) {
        total += 1200;
    }

    for token in &tokens {
        let mut best_tok: Option<i64> = None;

        // 1. Word-exact or word-prefix match in title
        for (idx, word) in title_words.iter().enumerate() {
            if word == token {
                let pos_bonus = if idx == 0 { 160 } else { 80 };
                best_tok = Some(best_tok.unwrap_or(0).max(750 + pos_bonus));
            } else if word.starts_with(token) {
                let pos_bonus = if idx == 0 { 120 } else { 60 };
                best_tok = Some(best_tok.unwrap_or(0).max(560 + pos_bonus));
            }
        }

        // 2. Contiguous substring in title
        if best_tok.is_none()
            && let Some(pos) = title_lower.find(token)
        {
            let early = 80i64.saturating_sub(pos as i64 * 2);
            best_tok = Some(420 + early);
        }

        // 3. Typo-tolerant match against title words (for tokens >= 4 chars, max 1-2 edits)
        if best_tok.is_none() && token.len() >= 4 {
            let max_dist = if token.len() >= 7 { 2 } else { 1 };
            for word in title_words {
                if word.len().abs_diff(token.len()) <= max_dist
                    && let Some(dist) = damerau_bounded(token, word, max_dist)
                {
                    let penalty = (dist as i64) * 110;
                    best_tok = Some(best_tok.unwrap_or(0).max(340 - penalty));
                }
                // Prefix typo: compare token against word prefix of similar length
                if word.len() > token.len() + 1 {
                    let prefix: String = word.chars().take(token.len() + 1).collect();
                    if let Some(dist) = damerau_bounded(token, &prefix, 1) {
                        best_tok = Some(best_tok.unwrap_or(0).max(300 - (dist as i64) * 90));
                    }
                }
            }
        }

        // 4. Substring in category or keywords (only exact token substring, no scattered fuzzy!)
        if best_tok.is_none() {
            if category_lower.contains(token) {
                best_tok = Some(220);
            } else if keywords_lower.contains(token) {
                best_tok = Some(190);
            }
        }

        // 5. Typo-tolerant fallback against keyword words (for tokens >= 5 chars, max 1 edit)
        if best_tok.is_none() && token.len() >= 5 {
            for kw in keywords_lower.split_whitespace() {
                if kw.len() >= 4
                    && kw.len().abs_diff(token.len()) <= 1
                    && damerau_bounded(token, kw, 1).is_some()
                {
                    best_tok = Some(130);
                    break;
                }
            }
        }

        total += best_tok?;
    }

    // Prefer shorter, tighter titles when scores tie
    total -= (title_lower.len() as i64).min(60);
    Some(total + frecency_bonus)
}

fn damerau_bounded(a: &str, b: &str, max_dist: usize) -> Option<usize> {
    let a_chars: Vec<char> = a.chars().collect();
    let b_chars: Vec<char> = b.chars().collect();
    let n = a_chars.len();
    let m = b_chars.len();
    if n.abs_diff(m) > max_dist {
        return None;
    }

    let mut d = vec![vec![0usize; m + 1]; n + 1];
    for (i, row) in d.iter_mut().enumerate() {
        row[0] = i;
    }
    for (j, cell) in d[0].iter_mut().enumerate() {
        *cell = j;
    }

    for i in 1..=n {
        let mut row_min = usize::MAX;
        for j in 1..=m {
            let cost = usize::from(a_chars[i - 1] != b_chars[j - 1]);
            let mut val = (d[i - 1][j] + 1)
                .min(d[i][j - 1] + 1)
                .min(d[i - 1][j - 1] + cost);
            if i > 1
                && j > 1
                && a_chars[i - 1] == b_chars[j - 2]
                && a_chars[i - 2] == b_chars[j - 1]
            {
                val = val.min(d[i - 2][j - 2] + 1);
            }
            d[i][j] = val;
            row_min = row_min.min(val);
        }
        if row_min > max_dist {
            return None;
        }
    }

    let dist = d[n][m];
    (dist <= max_dist).then_some(dist)
}
