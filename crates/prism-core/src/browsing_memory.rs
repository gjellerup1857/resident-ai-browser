//! Local-First Browsing Memory & Bilingual Semantic Retrieval Engine.
//!
//! 100% local computation with zero external network calls and zero extra crate dependencies:
//! - Bilingual tokenization: ASCII stemming + CJK character bigrams (Traditional/Simplified Chinese, Japanese, English)
//! - Hybrid BM25 + sparse TF-IDF cosine similarity ranking
//! - Natural-language temporal window extraction ("昨天", "上週", "上個月", "最近 N 天", "last week", "yesterday", "last N days")
//! - Related-topic & contradiction detection (numeric/unit divergence and opposing polarity)
//! - Strict privacy boundaries: HTTP/HTTPS only, incognito 0-write, sensitive token redaction, Zero-AI blocked at engine layer.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::params;
use serde::{Deserialize, Serialize};
use url::Url;

use crate::storage::{contains_sensitive_secret, normalize_origin, PrismStorage};
use crate::types::PrismError;

const SECONDS_PER_DAY: i64 = 86_400;
const MAX_STORED_TOKENS: usize = 256;
const MAX_KEY_CLAIMS: usize = 5;
const MAX_SUMMARY_CHARS: usize = 280;

/// Relation classification stored in `browsing_memory_links`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MemoryRelationType {
    Related,
    Contradicts,
}

impl MemoryRelationType {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Related => "related",
            Self::Contradicts => "contradicts",
        }
    }

    pub fn parse_str(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "related" => Some(Self::Related),
            "contradicts" => Some(Self::Contradicts),
            _ => None,
        }
    }
}

/// Input payload for indexing a visited page into local browsing memory.
#[derive(Debug, Clone)]
pub struct MemoryIndexInput<'a> {
    pub url: &'a str,
    pub title: &'a str,
    pub content: &'a str,
    pub is_incognito: bool,
    pub visited_at_epoch: Option<i64>,
}

/// Persisted browsing memory record.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BrowsingMemoryEntry {
    pub id: String,
    pub url: String,
    pub origin: String,
    pub title: String,
    pub summary: String,
    pub key_claims: Vec<String>,
    pub token_weights: HashMap<String, f32>,
    pub visited_at_epoch: i64,
}

/// Persisted directed knowledge-graph edge between two memory entries.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BrowsingMemoryLink {
    pub source_id: String,
    pub target_id: String,
    pub relation_type: MemoryRelationType,
    pub score: f32,
    pub rationale: String,
}

/// Parsed temporal constraint extracted from natural-language queries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TemporalWindow {
    pub start_epoch: i64,
    pub end_epoch: i64,
    pub label: String,
}

/// Semantic search hit combining BM25, sparse TF-IDF cosine similarity, and temporal matching.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MemorySearchHit {
    pub entry: BrowsingMemoryEntry,
    pub score: f32,
    pub bm25_score: f32,
    pub cosine_score: f32,
    pub matched_snippet: String,
    pub matched_terms: Vec<String>,
    pub parsed_time_label: Option<String>,
}

/// Proactive relation or contradiction hint surfaced when reading a new page.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MemoryRelationHint {
    pub target_entry: BrowsingMemoryEntry,
    pub relation_type: MemoryRelationType,
    pub score: f32,
    pub rationale: String,
    pub shared_terms: Vec<String>,
}

#[derive(Debug, Clone)]
struct ExtractedNumericFact {
    value: f64,
    unit_group: &'static str,
    display: String,
    context_tokens: HashSet<String>,
}

const ASCII_QUERY_STOPWORDS: &[&str] = &[
    "a",
    "an",
    "and",
    "are",
    "about",
    "article",
    "articles",
    "at",
    "be",
    "been",
    "before",
    "blog",
    "by",
    "can",
    "day",
    "days",
    "did",
    "do",
    "for",
    "from",
    "had",
    "has",
    "have",
    "how",
    "i",
    "in",
    "into",
    "is",
    "it",
    "last",
    "month",
    "months",
    "of",
    "on",
    "or",
    "page",
    "pages",
    "past",
    "post",
    "read",
    "recent",
    "saw",
    "show",
    "some",
    "that",
    "the",
    "this",
    "to",
    "today",
    "was",
    "week",
    "weeks",
    "were",
    "what",
    "when",
    "where",
    "which",
    "with",
    "yesterday",
];

const CJK_QUERY_FILLERS: &[&str] = &[
    "看過的那篇",
    "看過那篇",
    "看過的",
    "看過",
    "讀過的",
    "讀過",
    "瀏覽過",
    "記得有篇",
    "那篇講",
    "那篇關於",
    "那篇介紹",
    "那篇",
    "這篇",
    "有關於",
    "關於",
    "講述",
    "介紹",
    "提到的",
    "提到",
    "的文章",
    "文章",
    "的網頁",
    "網頁",
    "紀錄",
    "記錄",
    "歷史",
    "內容",
    "東西",
    "什麼",
    "哪些",
    "哪篇",
    "講",
];

const POSITIVE_MARKERS: &[&str] = &[
    "推薦",
    "建議使用",
    "建議採用",
    "適合",
    "最佳",
    "高效",
    "穩定",
    "優勢",
    "顯著提升",
    "安全可靠",
    "支援",
    "有效",
    "值得",
    "recommended",
    "recommend",
    "best",
    "ideal",
    "faster",
    "reliable",
    "safe",
    "advantage",
    "supported",
    "effective",
    "should use",
];

const NEGATIVE_MARKERS: &[&str] = &[
    "不建議",
    "不推薦",
    "不適合",
    "不要使用",
    "避免使用",
    "切勿",
    "不可",
    "不應",
    "並不",
    "並非",
    "反對",
    "過時",
    "已淘汰",
    "嚴重風險",
    "缺點",
    "劣勢",
    "不支援",
    "無效",
    "失敗",
    "慢",
    "昂貴",
    "not recommended",
    "avoid",
    "do not use",
    "don't use",
    "deprecated",
    "slower",
    "worse",
    "harmful",
    "unsafe",
    "unsupported",
    "false",
    "myth",
    "disadvantage",
    "ineffective",
];

fn now_epoch_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// Validates that a URL is strictly `http://` or `https://` with a non-empty host,
/// stripping URL userinfo and removing sensitive credential query parameters or fragments
/// before computing stable IDs or persisting to SQLite.
pub fn validate_memory_url(raw: &str) -> Option<(String, String)> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.bytes().any(|b| b < 0x20 || b == 0x7F) {
        return None;
    }
    let mut parsed = Url::parse(trimmed).ok()?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    let host = parsed.host_str()?;
    if host.is_empty() {
        return None;
    }

    let _ = parsed.set_username("");
    let _ = parsed.set_password(None);

    if parsed.query().is_some() {
        let safe_pairs: Vec<(String, String)> = parsed
            .query_pairs()
            .filter(|(k, v)| !is_sensitive_url_query_key(k) && !contains_sensitive_secret(v))
            .map(|(k, v)| (k.into_owned(), v.into_owned()))
            .collect();
        if safe_pairs.is_empty() {
            parsed.set_query(None);
        } else {
            let mut ser = parsed.query_pairs_mut();
            ser.clear();
            for (k, v) in safe_pairs {
                ser.append_pair(&k, &v);
            }
        }
    }

    if let Some(frag) = parsed.fragment() {
        if contains_sensitive_secret(frag) || frag.to_ascii_lowercase().contains("token=") {
            parsed.set_fragment(None);
        }
    }

    let canonical = parsed.as_str().to_string();
    let origin = normalize_origin(&canonical);
    Some((canonical, origin))
}

fn is_sensitive_url_query_key(key: &str) -> bool {
    let lower = key.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "token"
            | "access_token"
            | "id_token"
            | "refresh_token"
            | "api_key"
            | "apikey"
            | "key"
            | "secret"
            | "client_secret"
            | "password"
            | "passwd"
            | "pwd"
            | "auth"
            | "authorization"
            | "bearer"
            | "cookie"
            | "session"
            | "session_id"
            | "sessionid"
            | "sid"
            | "jwt"
            | "code"
            | "sig"
            | "signature"
            | "x-api-key"
    ) || lower.contains("token")
        || lower.contains("secret")
        || lower.contains("password")
        || lower.contains("cookie")
        || lower.contains("apikey")
        || lower.contains("api_key")
}

/// Stable deterministic ID derived from canonical URL via FNV-1a 64-bit hash (zero extra crates).
pub fn stable_memory_id(canonical_url: &str) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in canonical_url.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    format!("mem-{hash:016x}")
}

fn is_cjk_char(ch: char) -> bool {
    matches!(
        ch as u32,
        0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xF900..=0xFAFF
            | 0x3040..=0x309F
            | 0x30A0..=0x30FF
    )
}

fn is_cjk_stop_char(ch: char) -> bool {
    matches!(
        ch,
        '的' | '了'
            | '在'
            | '是'
            | '我'
            | '有'
            | '和'
            | '就'
            | '人'
            | '都'
            | '也'
            | '很'
            | '到'
            | '說'
            | '要'
            | '去'
            | '你'
            | '會'
            | '著'
            | '那'
            | '這'
            | '與'
            | '及'
            | '於'
            | '把'
            | '被'
            | '讓'
            | '嗎'
            | '呢'
            | '吧'
            | '啊'
            | '之'
    )
}

fn stem_ascii_token(raw: &str) -> String {
    let lower = raw.to_ascii_lowercase();
    if lower.len() >= 5 && lower.ends_with("ies") {
        return format!("{}y", &lower[..lower.len() - 3]);
    }
    if lower.len() >= 6 && lower.ends_with("ing") {
        let base = &lower[..lower.len() - 3];
        if base.len() >= 3 {
            return base.to_string();
        }
    }
    if lower.len() >= 5 && lower.ends_with("ed") {
        let base = &lower[..lower.len() - 2];
        if base.len() >= 3 {
            return base.to_string();
        }
    }
    if lower.len() >= 5
        && (lower.ends_with("sses")
            || lower.ends_with("xes")
            || lower.ends_with("ches")
            || lower.ends_with("shes"))
    {
        return lower[..lower.len() - 2].to_string();
    }
    if lower.len() >= 4
        && lower.ends_with('s')
        && !lower.ends_with("ss")
        && !lower.ends_with("us")
        && !lower.ends_with("is")
    {
        return lower[..lower.len() - 1].to_string();
    }
    lower
}

/// Bilingual tokenizer emitting stemmed ASCII words/numbers and CJK bigrams.
pub fn tokenize_bilingual(text: &str, filter_query_stopwords: bool) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut ascii_buf = String::new();
    let mut cjk_buf: Vec<char> = Vec::new();

    let flush_ascii = |buf: &mut String, out: &mut Vec<String>| {
        if buf.is_empty() {
            return;
        }
        let raw = std::mem::take(buf);
        let lower = raw.to_ascii_lowercase();
        if lower.len() < 2 && !lower.chars().all(|c| c.is_ascii_digit()) {
            return;
        }
        if filter_query_stopwords && ASCII_QUERY_STOPWORDS.contains(&lower.as_str()) {
            return;
        }
        let stemmed = stem_ascii_token(&lower);
        if filter_query_stopwords && ASCII_QUERY_STOPWORDS.contains(&stemmed.as_str()) {
            return;
        }
        if !stemmed.is_empty() {
            out.push(stemmed);
        }
    };

    let flush_cjk = |buf: &mut Vec<char>, out: &mut Vec<String>| {
        if buf.is_empty() {
            return;
        }
        let chars = std::mem::take(buf);
        if chars.len() == 1 {
            if !filter_query_stopwords || !is_cjk_stop_char(chars[0]) {
                out.push(chars[0].to_string());
            }
            return;
        }
        for window in chars.windows(2) {
            if filter_query_stopwords && is_cjk_stop_char(window[0]) && is_cjk_stop_char(window[1])
            {
                continue;
            }
            let mut bigram = String::with_capacity(6);
            bigram.push(window[0]);
            bigram.push(window[1]);
            out.push(bigram);
        }
    };

    for ch in text.chars() {
        if ch.is_ascii_alphanumeric() {
            flush_cjk(&mut cjk_buf, &mut tokens);
            ascii_buf.push(ch);
        } else if is_cjk_char(ch) {
            flush_ascii(&mut ascii_buf, &mut tokens);
            if filter_query_stopwords && is_cjk_stop_char(ch) {
                flush_cjk(&mut cjk_buf, &mut tokens);
            } else {
                cjk_buf.push(ch);
            }
        } else {
            flush_ascii(&mut ascii_buf, &mut tokens);
            flush_cjk(&mut cjk_buf, &mut tokens);
        }
    }

    flush_ascii(&mut ascii_buf, &mut tokens);
    flush_cjk(&mut cjk_buf, &mut tokens);
    tokens
}

fn parse_chinese_or_ascii_number(token: &str) -> Option<i64> {
    let trimmed = token.trim();
    if let Ok(n) = trimmed.parse::<i64>() {
        return (n > 0).then_some(n);
    }
    match trimmed {
        "一" => Some(1),
        "二" | "兩" | "两" => Some(2),
        "三" => Some(3),
        "四" => Some(4),
        "五" => Some(5),
        "六" => Some(6),
        "七" => Some(7),
        "八" => Some(8),
        "九" => Some(9),
        "十" => Some(10),
        "十四" => Some(14),
        "十五" => Some(15),
        "二十" => Some(20),
        "三十" => Some(30),
        _ => None,
    }
}

fn extract_dynamic_cjk_days(cleaned: &mut String, now_epoch: i64) -> Option<TemporalWindow> {
    for prefix in ["最近", "過去", "过去", "近"] {
        if let Some(start_idx) = cleaned.find(prefix) {
            let after_prefix = &cleaned[start_idx + prefix.len()..];
            for (unit, multiplier, unit_label) in [
                ("天內", 1i64, "天"),
                ("天内", 1, "天"),
                ("天", 1, "天"),
                ("日", 1, "天"),
                ("週內", 7, "週"),
                ("周内", 7, "週"),
                ("週", 7, "週"),
                ("周", 7, "週"),
            ] {
                if let Some(unit_rel) = after_prefix.find(unit) {
                    let num_slice = after_prefix[..unit_rel].trim();
                    if !num_slice.is_empty() && num_slice.chars().count() <= 4 {
                        if let Some(n) = parse_chinese_or_ascii_number(num_slice) {
                            let end_idx = start_idx + prefix.len() + unit_rel + unit.len();
                            cleaned.replace_range(start_idx..end_idx, " ");
                            let span = (n.clamp(1, 365)) * multiplier * SECONDS_PER_DAY;
                            return Some(TemporalWindow {
                                start_epoch: now_epoch - span,
                                end_epoch: now_epoch + 60,
                                label: format!("最近 {n} {unit_label}"),
                            });
                        }
                    }
                }
            }
        }
    }

    for suffix in ["天前", "日前"] {
        if let Some(unit_idx) = cleaned.find(suffix) {
            let before = &cleaned[..unit_idx];
            let trimmed_before = before.trim_end();
            let mut num_chars = String::new();
            for ch in trimmed_before.chars().rev() {
                if ch.is_ascii_digit()
                    || matches!(
                        ch,
                        '一' | '二'
                            | '兩'
                            | '两'
                            | '三'
                            | '四'
                            | '五'
                            | '六'
                            | '七'
                            | '八'
                            | '九'
                            | '十'
                    )
                {
                    num_chars.insert(0, ch);
                } else {
                    break;
                }
            }
            if let Some(n) = parse_chinese_or_ascii_number(&num_chars) {
                let remove_start = trimmed_before.len().saturating_sub(num_chars.len());
                let remove_end = unit_idx + suffix.len();
                if cleaned.is_char_boundary(remove_start) && cleaned.is_char_boundary(remove_end) {
                    cleaned.replace_range(remove_start..remove_end, " ");
                }
                let target = now_epoch - n.clamp(1, 365) * SECONDS_PER_DAY;
                return Some(TemporalWindow {
                    start_epoch: target - 2 * SECONDS_PER_DAY,
                    end_epoch: target + 2 * SECONDS_PER_DAY,
                    label: format!("{n} 天前"),
                });
            }
        }
    }
    None
}

fn extract_dynamic_ascii_days(cleaned: &mut String, now_epoch: i64) -> Option<TemporalWindow> {
    let lower = cleaned.to_ascii_lowercase();
    let words: Vec<&str> = lower.split_whitespace().collect();
    for idx in 0..words.len() {
        if (words[idx] == "last" || words[idx] == "past") && idx + 2 < words.len() {
            if let Ok(n) = words[idx + 1].parse::<i64>() {
                if n > 0 {
                    let unit = words[idx + 2].trim_end_matches(|c: char| !c.is_ascii_alphabetic());
                    let multiplier = match unit {
                        "day" | "days" => Some((1i64, "days")),
                        "week" | "weeks" => Some((7i64, "weeks")),
                        "month" | "months" => Some((30i64, "months")),
                        _ => None,
                    };
                    if let Some((mult, unit_label)) = multiplier {
                        let phrase = format!("{} {} {}", words[idx], words[idx + 1], unit);
                        if let Some(pos) = lower.find(&phrase) {
                            let end = (pos + phrase.len()).min(cleaned.len());
                            if cleaned.is_char_boundary(pos) && cleaned.is_char_boundary(end) {
                                cleaned.replace_range(pos..end, " ");
                            }
                        }
                        let span = n.clamp(1, 365) * mult * SECONDS_PER_DAY;
                        return Some(TemporalWindow {
                            start_epoch: now_epoch - span,
                            end_epoch: now_epoch + 60,
                            label: format!("last {n} {unit_label}"),
                        });
                    }
                }
            }
        }
    }
    None
}

/// Parses natural-language temporal expressions (Chinese & English) and returns both the
/// resolved time window and the remaining semantic query text with filler phrases stripped.
pub fn parse_temporal_query(raw_query: &str, now_epoch: i64) -> (Option<TemporalWindow>, String) {
    let mut cleaned = raw_query.trim().to_string();
    let mut window = extract_dynamic_cjk_days(&mut cleaned, now_epoch)
        .or_else(|| extract_dynamic_ascii_days(&mut cleaned, now_epoch));

    if window.is_none() {
        let cjk_rules: &[(&str, i64, i64, &str)] = &[
            ("前天", 3 * SECONDS_PER_DAY, SECONDS_PER_DAY, "前天"),
            ("昨天", 2 * SECONDS_PER_DAY, 6 * 3600, "昨天"),
            ("昨日", 2 * SECONDS_PER_DAY, 6 * 3600, "昨天"),
            ("今天", SECONDS_PER_DAY, -60, "今天"),
            ("今日", SECONDS_PER_DAY, -60, "今天"),
            (
                "上個星期",
                14 * SECONDS_PER_DAY,
                3 * SECONDS_PER_DAY,
                "上週",
            ),
            (
                "上個禮拜",
                14 * SECONDS_PER_DAY,
                3 * SECONDS_PER_DAY,
                "上週",
            ),
            ("上星期", 14 * SECONDS_PER_DAY, 3 * SECONDS_PER_DAY, "上週"),
            ("上禮拜", 14 * SECONDS_PER_DAY, 3 * SECONDS_PER_DAY, "上週"),
            ("上週", 14 * SECONDS_PER_DAY, 3 * SECONDS_PER_DAY, "上週"),
            ("上周", 14 * SECONDS_PER_DAY, 3 * SECONDS_PER_DAY, "上週"),
            ("這星期", 7 * SECONDS_PER_DAY, -60, "本週"),
            ("本週", 7 * SECONDS_PER_DAY, -60, "本週"),
            ("本周", 7 * SECONDS_PER_DAY, -60, "本週"),
            ("這週", 7 * SECONDS_PER_DAY, -60, "本週"),
            (
                "上個月",
                62 * SECONDS_PER_DAY,
                15 * SECONDS_PER_DAY,
                "上個月",
            ),
            (
                "上个月",
                62 * SECONDS_PER_DAY,
                15 * SECONDS_PER_DAY,
                "上個月",
            ),
            ("上月", 62 * SECONDS_PER_DAY, 15 * SECONDS_PER_DAY, "上個月"),
            ("這個月", 31 * SECONDS_PER_DAY, -60, "本月"),
            ("本月", 31 * SECONDS_PER_DAY, -60, "本月"),
        ];

        for &(phrase, start_ago, end_ago, label) in cjk_rules {
            if let Some(pos) = cleaned.find(phrase) {
                cleaned.replace_range(pos..pos + phrase.len(), " ");
                window = Some(TemporalWindow {
                    start_epoch: now_epoch - start_ago,
                    end_epoch: now_epoch - end_ago,
                    label: label.to_string(),
                });
                break;
            }
        }
    }

    if window.is_none() {
        let lower = cleaned.to_ascii_lowercase();
        let en_rules: &[(&str, i64, i64, &str)] = &[
            (
                "day before yesterday",
                3 * SECONDS_PER_DAY,
                SECONDS_PER_DAY,
                "2 days ago",
            ),
            ("yesterday", 2 * SECONDS_PER_DAY, 6 * 3600, "yesterday"),
            ("today", SECONDS_PER_DAY, -60, "today"),
            (
                "last week",
                14 * SECONDS_PER_DAY,
                3 * SECONDS_PER_DAY,
                "last week",
            ),
            ("this week", 7 * SECONDS_PER_DAY, -60, "this week"),
            (
                "last month",
                62 * SECONDS_PER_DAY,
                15 * SECONDS_PER_DAY,
                "last month",
            ),
            ("this month", 31 * SECONDS_PER_DAY, -60, "this month"),
        ];
        for &(phrase, start_ago, end_ago, label) in en_rules {
            if let Some(pos) = lower.find(phrase) {
                let end = (pos + phrase.len()).min(cleaned.len());
                if cleaned.is_char_boundary(pos) && cleaned.is_char_boundary(end) {
                    cleaned.replace_range(pos..end, " ");
                }
                window = Some(TemporalWindow {
                    start_epoch: now_epoch - start_ago,
                    end_epoch: now_epoch - end_ago,
                    label: label.to_string(),
                });
                break;
            }
        }
    }

    for filler in CJK_QUERY_FILLERS {
        if cleaned.contains(filler) {
            cleaned = cleaned.replace(filler, " ");
        }
    }

    let normalized = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    (window, normalized)
}

fn sanitize_sentence(sentence: &str) -> Option<String> {
    let trimmed = sentence
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .trim()
        .to_string();
    if trimmed.is_empty() || contains_sensitive_secret(&trimmed) {
        return None;
    }
    Some(trimmed)
}

/// Filters `content` sentence-by-sentence via [`sanitize_sentence`], discarding any segment
/// containing API keys, Bearer JWTs, private keys, or Luhn payment card numbers before building
/// sparse token weights or evaluating cross-memory relations.
fn sanitize_content_for_indexing(content: &str) -> String {
    let mut safe_segments = Vec::new();
    let mut current = String::new();
    let chars: Vec<char> = content.chars().collect();

    for (idx, &ch) in chars.iter().enumerate() {
        let is_hard_break = matches!(ch, '。' | '！' | '？' | '\n' | '\r' | ';' | '；');
        let is_ascii_punct_break = if matches!(ch, '.' | '!' | '?') {
            let prev_is_digit = idx > 0 && chars[idx - 1].is_ascii_digit();
            let next_is_digit = idx + 1 < chars.len() && chars[idx + 1].is_ascii_digit();
            let next_is_boundary = idx + 1 == chars.len() || chars[idx + 1].is_whitespace();
            !(ch == '.' && prev_is_digit && next_is_digit) && next_is_boundary
        } else {
            false
        };

        if is_hard_break || is_ascii_punct_break {
            if let Some(clean) = sanitize_sentence(&current) {
                safe_segments.push(clean);
            }
            current.clear();
        } else {
            current.push(ch);
        }
    }

    if let Some(clean) = sanitize_sentence(&current) {
        safe_segments.push(clean);
    }

    safe_segments.join("。")
}

fn split_sentences(content: &str) -> Vec<String> {
    let mut sentences = Vec::new();
    let mut current = String::new();
    let chars: Vec<char> = content.chars().collect();

    for (idx, &ch) in chars.iter().enumerate() {
        if matches!(ch, '。' | '！' | '？' | '\n' | '\r' | ';' | '；') {
            if let Some(clean) = sanitize_sentence(&current) {
                if clean.chars().count() >= 6 {
                    sentences.push(clean);
                }
            }
            current.clear();
        } else if matches!(ch, '.' | '!' | '?') {
            let prev_is_digit = idx > 0 && chars[idx - 1].is_ascii_digit();
            let next_is_digit = idx + 1 < chars.len() && chars[idx + 1].is_ascii_digit();
            let next_is_boundary = idx + 1 == chars.len() || chars[idx + 1].is_whitespace();
            if ch == '.' && prev_is_digit && next_is_digit {
                current.push(ch);
            } else if next_is_boundary {
                if let Some(clean) = sanitize_sentence(&current) {
                    if clean.chars().count() >= 6 {
                        sentences.push(clean);
                    }
                }
                current.clear();
            } else {
                current.push(ch);
            }
        } else {
            current.push(ch);
        }
    }

    if let Some(clean) = sanitize_sentence(&current) {
        if clean.chars().count() >= 6 {
            sentences.push(clean);
        }
    }

    sentences
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    let count = text.chars().count();
    if count <= max_chars {
        return text.to_string();
    }
    let mut out: String = text.chars().take(max_chars.saturating_sub(1)).collect();
    out.push('…');
    out
}

/// Extracts concise summary and up to `MAX_KEY_CLAIMS` high-information claims from page text.
pub fn extract_summary_and_claims(title: &str, content: &str) -> (String, Vec<String>) {
    let sentences = split_sentences(content);
    let title_tokens: HashSet<String> = tokenize_bilingual(title, true).into_iter().collect();

    let mut scored: Vec<(usize, f32, String)> = sentences
        .iter()
        .enumerate()
        .map(|(idx, sentence)| {
            let mut score = if idx < 2 { 1.2f32 } else { 0.5f32 };
            if sentence.chars().any(|c| c.is_ascii_digit()) {
                score += 1.4;
            }
            let lower = sentence.to_ascii_lowercase();
            if POSITIVE_MARKERS.iter().any(|m| lower.contains(m))
                || NEGATIVE_MARKERS.iter().any(|m| lower.contains(m))
            {
                score += 0.9;
            }
            let sent_tokens = tokenize_bilingual(sentence, true);
            let overlap = sent_tokens
                .iter()
                .filter(|t| title_tokens.contains(*t))
                .count();
            score += (overlap as f32).min(4.0) * 0.45;
            (idx, score, truncate_chars(sentence, 180))
        })
        .collect();

    scored.sort_by(|a, b| {
        b.1.partial_cmp(&a.1)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| a.0.cmp(&b.0))
    });

    let mut seen = HashSet::new();
    let mut claims = Vec::new();
    for (_, _, text) in scored {
        if seen.insert(text.clone()) {
            claims.push(text);
            if claims.len() >= MAX_KEY_CLAIMS {
                break;
            }
        }
    }

    let summary = if !sentences.is_empty() {
        let joined = sentences
            .iter()
            .take(3)
            .cloned()
            .collect::<Vec<_>>()
            .join(" ");
        truncate_chars(&joined, MAX_SUMMARY_CHARS)
    } else if let Some(clean_content) = sanitize_sentence(content) {
        truncate_chars(&clean_content, MAX_SUMMARY_CHARS)
    } else {
        truncate_chars(title.trim(), MAX_SUMMARY_CHARS)
    };

    (summary, claims)
}

/// Computes bounded sparse sublinear TF vector (title terms weighted 2.2x, content 1.0x).
pub fn build_sparse_token_weights(title: &str, content: &str) -> HashMap<String, f32> {
    let mut raw_counts: HashMap<String, f32> = HashMap::new();
    for token in tokenize_bilingual(title, false) {
        *raw_counts.entry(token).or_insert(0.0) += 2.2;
    }
    for token in tokenize_bilingual(content, false) {
        *raw_counts.entry(token).or_insert(0.0) += 1.0;
    }

    let mut weighted: Vec<(String, f32)> = raw_counts
        .into_iter()
        .map(|(token, tf)| (token, 1.0 + tf.ln()))
        .collect();

    weighted.sort_by(|a, b| {
        b.1.partial_cmp(&a.1)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| a.0.cmp(&b.0))
    });
    weighted.truncate(MAX_STORED_TOKENS);

    let norm = weighted
        .iter()
        .map(|(_, w)| w * w)
        .sum::<f32>()
        .sqrt()
        .max(1e-6);

    weighted
        .into_iter()
        .map(|(t, w)| (t, (w / norm * 10_000.0).round() / 10_000.0))
        .collect()
}

fn cosine_similarity_with_idf(
    a: &HashMap<String, f32>,
    b: &HashMap<String, f32>,
    idf: Option<&HashMap<String, f32>>,
) -> (f32, Vec<String>) {
    if a.is_empty() || b.is_empty() {
        return (0.0, Vec::new());
    }
    let mut dot = 0.0f32;
    let mut norm_a = 0.0f32;
    let mut norm_b = 0.0f32;
    let mut shared: Vec<(String, f32)> = Vec::new();

    for (token, &wa) in a {
        let w_idf = idf.and_then(|m| m.get(token).copied()).unwrap_or(1.0);
        let eff_a = wa * w_idf;
        norm_a += eff_a * eff_a;
        if let Some(&wb) = b.get(token) {
            let eff_b = wb * w_idf;
            let contrib = eff_a * eff_b;
            dot += contrib;
            shared.push((token.clone(), contrib));
        }
    }
    for (token, &wb) in b {
        let w_idf = idf.and_then(|m| m.get(token).copied()).unwrap_or(1.0);
        let eff_b = wb * w_idf;
        norm_b += eff_b * eff_b;
    }

    let denom = norm_a.sqrt() * norm_b.sqrt();
    if denom <= 1e-6 {
        return (0.0, Vec::new());
    }
    shared.sort_by(|x, y| {
        y.1.partial_cmp(&x.1)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| x.0.cmp(&y.0))
    });
    let top_terms = shared.into_iter().take(6).map(|(t, _)| t).collect();
    ((dot / denom).clamp(0.0, 1.0), top_terms)
}

fn parse_unit_group(raw_unit: &str) -> Option<(&'static str, f64, &'static str)> {
    match raw_unit.to_ascii_lowercase().as_str() {
        "kb" => Some(("memory_bytes", 1.0 / 1024.0, "KB")),
        "mb" | "mib" => Some(("memory_bytes", 1.0, "MB")),
        "gb" | "gib" => Some(("memory_bytes", 1024.0, "GB")),
        "ms" | "毫秒" => Some(("duration_ms", 1.0, "ms")),
        "s" | "sec" | "secs" | "秒" => Some(("duration_ms", 1000.0, "s")),
        "%" => Some(("percent", 1.0, "%")),
        "usd" | "美元" | "元" => Some(("currency", 1.0, "USD")),
        "x" | "倍" => Some(("multiplier", 1.0, "x")),
        _ => None,
    }
}

fn extract_numeric_facts(text: &str) -> Vec<ExtractedNumericFact> {
    let mut facts = Vec::new();
    for sentence in split_sentences(text) {
        let context_tokens: HashSet<String> =
            tokenize_bilingual(&sentence, true).into_iter().collect();
        let chars: Vec<char> = sentence.chars().collect();
        let mut i = 0usize;
        while i < chars.len() {
            let is_dollar = chars[i] == '$' && i + 1 < chars.len() && chars[i + 1].is_ascii_digit();
            if is_dollar || chars[i].is_ascii_digit() {
                let dollar_prefix = is_dollar;
                if is_dollar {
                    i += 1;
                }
                let start = i;
                while i < chars.len() && (chars[i].is_ascii_digit() || chars[i] == '.') {
                    i += 1;
                }
                let num_str: String = chars[start..i].iter().collect();
                let Ok(parsed_num) = num_str.parse::<f64>() else {
                    continue;
                };

                while i < chars.len() && chars[i] == ' ' {
                    i += 1;
                }
                let unit_start = i;
                while i < chars.len()
                    && (chars[i].is_ascii_alphabetic()
                        || chars[i] == '%'
                        || matches!(chars[i], '秒' | '倍' | '元' | '毫' | '美'))
                {
                    i += 1;
                }
                let unit_raw: String = chars[unit_start..i].iter().collect();

                if dollar_prefix {
                    facts.push(ExtractedNumericFact {
                        value: parsed_num,
                        unit_group: "currency",
                        display: format!("${num_str}"),
                        context_tokens: context_tokens.clone(),
                    });
                } else if let Some((group, scale, canonical_unit)) = parse_unit_group(&unit_raw) {
                    facts.push(ExtractedNumericFact {
                        value: parsed_num * scale,
                        unit_group: group,
                        display: format!("{num_str} {canonical_unit}"),
                        context_tokens: context_tokens.clone(),
                    });
                }
            } else {
                i += 1;
            }
        }
    }
    facts
}

fn polarity_score(text: &str) -> i32 {
    let lower = text.to_ascii_lowercase();
    let neg_hits = NEGATIVE_MARKERS
        .iter()
        .filter(|m| lower.contains(**m))
        .count() as i32;
    let pos_hits = POSITIVE_MARKERS
        .iter()
        .filter(|m| lower.contains(**m))
        .count() as i32;
    // Give negation markers slightly higher precedence since "不建議使用" also contains "建議使用".
    if neg_hits > 0 && neg_hits >= pos_hits {
        -neg_hits
    } else if pos_hits > neg_hits {
        pos_hits - neg_hits
    } else {
        0
    }
}

fn evaluate_relation(
    current_title: &str,
    current_content: &str,
    current_weights: &HashMap<String, f32>,
    candidate: &BrowsingMemoryEntry,
) -> Option<(MemoryRelationType, f32, String, Vec<String>)> {
    let (sim, shared_terms) =
        cosine_similarity_with_idf(current_weights, &candidate.token_weights, None);
    let meaningful_shared = shared_terms.len();
    if sim < 0.14 && meaningful_shared < 2 {
        return None;
    }

    let current_text = format!("{current_title}\n{current_content}");
    let candidate_text = format!(
        "{}\n{}\n{}",
        candidate.title,
        candidate.summary,
        candidate.key_claims.join(" ")
    );

    // 1. Numeric / specification divergence check (e.g., 128 MB vs 512 MB on shared topic).
    let cur_facts = extract_numeric_facts(&current_text);
    let old_facts = extract_numeric_facts(&candidate_text);
    for cur in &cur_facts {
        for old in &old_facts {
            if cur.unit_group != old.unit_group {
                continue;
            }
            let diff = (cur.value - old.value).abs();
            let baseline = cur.value.abs().max(old.value.abs()).max(1e-6);
            if diff / baseline < 0.15 {
                continue;
            }
            let fact_overlap = cur.context_tokens.intersection(&old.context_tokens).count();
            if fact_overlap >= 1 || sim >= 0.22 {
                let rationale = format!(
                    "數據差異：目前頁面提及 {}，過往閱讀「{}」記載為 {}",
                    cur.display,
                    truncate_chars(&candidate.title, 28),
                    old.display
                );
                let boost = (sim + 0.25).min(1.0);
                return Some((
                    MemoryRelationType::Contradicts,
                    boost,
                    rationale,
                    shared_terms,
                ));
            }
        }
    }

    // 2. Opposing stance / polarity check on strongly overlapping topic.
    let cur_pol = polarity_score(&current_text);
    let old_pol = polarity_score(&candidate_text);
    if (sim >= 0.20 || meaningful_shared >= 3) && cur_pol * old_pol < 0 {
        let rationale = format!(
            "觀點差異：與過往閱讀「{}」對同一主題的建議立場相反",
            truncate_chars(&candidate.title, 30)
        );
        let boost = (sim + 0.20).min(1.0);
        return Some((
            MemoryRelationType::Contradicts,
            boost,
            rationale,
            shared_terms,
        ));
    }

    // 3. Topical relation threshold.
    if sim >= 0.20 || (sim >= 0.15 && meaningful_shared >= 3) {
        let preview_terms = shared_terms
            .iter()
            .take(3)
            .cloned()
            .collect::<Vec<_>>()
            .join("、");
        let rationale = if preview_terms.is_empty() {
            format!(
                "與過往閱讀「{}」主題相關",
                truncate_chars(&candidate.title, 30)
            )
        } else {
            format!("共同主題：{preview_terms}")
        };
        return Some((MemoryRelationType::Related, sim, rationale, shared_terms));
    }

    None
}

fn pick_best_snippet(entry: &BrowsingMemoryEntry, query_tokens: &HashSet<String>) -> String {
    if query_tokens.is_empty() {
        return entry.summary.clone();
    }
    let mut best_text = entry.summary.clone();
    let mut best_hits = 0usize;

    for claim in &entry.key_claims {
        let hits = tokenize_bilingual(claim, true)
            .into_iter()
            .filter(|t| query_tokens.contains(t))
            .count();
        if hits > best_hits {
            best_hits = hits;
            best_text = claim.clone();
        }
    }
    best_text
}

/// High-level local browsing memory engine backed by `PrismStorage` SQLite tables.
pub struct LocalBrowsingMemoryEngine<'a> {
    storage: &'a PrismStorage,
}

impl<'a> LocalBrowsingMemoryEngine<'a> {
    pub fn new(storage: &'a PrismStorage) -> Self {
        Self { storage }
    }

    /// Indexes a visited page into SQLite (`browsing_memory_entries` + `browsing_memory_links`).
    /// Strictly refuses incognito pages, non-HTTP(S) schemes, and empty payloads.
    pub fn index_page(
        &self,
        input: &MemoryIndexInput<'_>,
    ) -> Result<Option<BrowsingMemoryEntry>, PrismError> {
        if input.is_incognito {
            return Ok(None);
        }
        let Some((canonical_url, origin)) = validate_memory_url(input.url) else {
            return Ok(None);
        };

        let safe_title_opt = sanitize_sentence(input.title);
        let safe_content = sanitize_content_for_indexing(input.content);
        if safe_title_opt.is_none() && safe_content.is_empty() {
            return Ok(None);
        }
        let clean_title = safe_title_opt.unwrap_or_else(|| origin.clone());

        let (summary, key_claims) = extract_summary_and_claims(&clean_title, &safe_content);
        let token_weights = build_sparse_token_weights(&clean_title, &safe_content);
        if token_weights.is_empty() {
            return Ok(None);
        }

        let visited_at_epoch = input.visited_at_epoch.unwrap_or_else(now_epoch_secs);
        let id = stable_memory_id(&canonical_url);
        let entry = BrowsingMemoryEntry {
            id: id.clone(),
            url: canonical_url,
            origin,
            title: clean_title,
            summary,
            key_claims,
            token_weights,
            visited_at_epoch,
        };

        let existing = self.list_all_entries()?;
        let claims_json =
            serde_json::to_string(&entry.key_claims).map_err(|_| PrismError::InternalError)?;
        let weights_json =
            serde_json::to_string(&entry.token_weights).map_err(|_| PrismError::InternalError)?;

        self.storage.with_connection(|conn| {
            conn.execute(
                "INSERT INTO browsing_memory_entries
                    (id, url, origin, title, summary, key_claims_json, token_weights_json, visited_at_epoch)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(url) DO UPDATE SET
                    id = excluded.id,
                    origin = excluded.origin,
                    title = excluded.title,
                    summary = excluded.summary,
                    key_claims_json = excluded.key_claims_json,
                    token_weights_json = excluded.token_weights_json,
                    visited_at_epoch = excluded.visited_at_epoch",
                params![
                    entry.id,
                    entry.url,
                    entry.origin,
                    entry.title,
                    entry.summary,
                    claims_json,
                    weights_json,
                    entry.visited_at_epoch
                ],
            )
            .map_err(|err| {
                tracing::error!(error = %err, "Failed to upsert browsing memory entry");
                PrismError::InternalError
            })?;

            // Refresh outgoing links from this entry against previously stored memories.
            conn.execute(
                "DELETE FROM browsing_memory_links WHERE source_id = ?1",
                params![entry.id],
            )
            .map_err(|_| PrismError::InternalError)?;

            for candidate in &existing {
                if candidate.id == entry.id || candidate.url == entry.url {
                    continue;
                }
                if let Some((rel_type, score, rationale, _)) =
                    evaluate_relation(&entry.title, &safe_content, &entry.token_weights, candidate)
                {
                    conn.execute(
                        "INSERT INTO browsing_memory_links
                            (source_id, target_id, relation_type, score, rationale)
                         VALUES (?1, ?2, ?3, ?4, ?5)
                         ON CONFLICT(source_id, target_id) DO UPDATE SET
                            relation_type = excluded.relation_type,
                            score = excluded.score,
                            rationale = excluded.rationale",
                        params![
                            entry.id,
                            candidate.id,
                            rel_type.as_str(),
                            f64::from(score),
                            rationale
                        ],
                    )
                    .map_err(|_| PrismError::InternalError)?;
                }
            }
            Ok(())
        })?;

        Ok(Some(entry))
    }

    /// Hybrid BM25 + sparse TF-IDF cosine semantic search with natural-language temporal filtering.
    pub fn semantic_search(
        &self,
        query: &str,
        limit: usize,
        now_epoch: Option<i64>,
    ) -> Result<Vec<MemorySearchHit>, PrismError> {
        let trimmed = query.trim();
        if trimmed.is_empty() || limit == 0 {
            return Ok(Vec::new());
        }

        let reference_epoch = now_epoch.unwrap_or_else(now_epoch_secs);
        let (temporal_window, semantic_query) = parse_temporal_query(trimmed, reference_epoch);
        let query_tokens = tokenize_bilingual(&semantic_query, true);
        let query_token_set: HashSet<String> = query_tokens.iter().cloned().collect();

        let all_entries = self.list_all_entries()?;
        if all_entries.is_empty() {
            return Ok(Vec::new());
        }

        let filtered: Vec<BrowsingMemoryEntry> = match &temporal_window {
            Some(win) => all_entries
                .into_iter()
                .filter(|e| {
                    e.visited_at_epoch >= win.start_epoch && e.visited_at_epoch <= win.end_epoch
                })
                .collect(),
            None => all_entries,
        };

        if filtered.is_empty() {
            return Ok(Vec::new());
        }

        // Pure temporal query (e.g. "昨天看過的文章"): return chronologically.
        if query_tokens.is_empty() {
            let label = temporal_window.map(|w| w.label);
            let mut chronological = filtered;
            chronological.sort_by_key(|b| std::cmp::Reverse(b.visited_at_epoch));
            return Ok(chronological
                .into_iter()
                .take(limit)
                .map(|entry| {
                    let snippet = entry.summary.clone();
                    MemorySearchHit {
                        entry,
                        score: 1.0,
                        bm25_score: 0.0,
                        cosine_score: 0.0,
                        matched_snippet: snippet,
                        matched_terms: Vec::new(),
                        parsed_time_label: label.clone(),
                    }
                })
                .collect());
        }

        // Compute corpus DF and average doc length for BM25 + IDF-weighted cosine.
        let doc_count = filtered.len() as f32;
        let mut df: HashMap<String, usize> = HashMap::new();
        let mut doc_token_counts: Vec<(HashMap<String, f32>, f32)> =
            Vec::with_capacity(filtered.len());
        let mut total_dl = 0.0f32;

        for entry in &filtered {
            let mut tf_map: HashMap<String, f32> = HashMap::new();
            for token in tokenize_bilingual(&entry.title, false) {
                *tf_map.entry(token).or_insert(0.0) += 2.2;
            }
            for token in tokenize_bilingual(&entry.summary, false) {
                *tf_map.entry(token).or_insert(0.0) += 1.0;
            }
            for claim in &entry.key_claims {
                for token in tokenize_bilingual(claim, false) {
                    *tf_map.entry(token).or_insert(0.0) += 0.9;
                }
            }
            for token in entry.token_weights.keys() {
                tf_map.entry(token.clone()).or_insert(1.0);
            }
            for token in tf_map.keys() {
                *df.entry(token.clone()).or_insert(0) += 1;
            }
            let dl: f32 = tf_map.values().sum::<f32>().max(1.0);
            total_dl += dl;
            doc_token_counts.push((tf_map, dl));
        }

        let avgdl = (total_dl / doc_count).max(1.0);
        let mut idf_map: HashMap<String, f32> = HashMap::with_capacity(df.len());
        for (term, doc_freq) in &df {
            let f = *doc_freq as f32;
            let idf = ((doc_count - f + 0.5) / (f + 0.5) + 1.0).ln().max(0.1);
            idf_map.insert(term.clone(), idf);
        }

        let query_vec = build_sparse_token_weights(&semantic_query, "");
        let k1 = 1.5f32;
        let b = 0.75f32;

        let mut scored_hits: Vec<(BrowsingMemoryEntry, f32, f32, Vec<String>)> = Vec::new();
        let mut max_bm25 = 0.0f32;

        for (entry, (tf_map, dl)) in filtered.into_iter().zip(doc_token_counts) {
            let mut bm25 = 0.0f32;
            let mut matched_set: BTreeMap<String, ()> = BTreeMap::new();
            for q_term in &query_tokens {
                if let Some(&tf) = tf_map.get(q_term) {
                    let idf = idf_map.get(q_term).copied().unwrap_or(1.0);
                    let denom = tf + k1 * (1.0 - b + b * (dl / avgdl));
                    bm25 += idf * ((tf * (k1 + 1.0)) / denom.max(1e-6));
                    matched_set.insert(q_term.clone(), ());
                }
            }

            let (cosine, cosine_terms) =
                cosine_similarity_with_idf(&query_vec, &entry.token_weights, Some(&idf_map));
            for term in cosine_terms {
                if query_token_set.contains(&term) {
                    matched_set.insert(term, ());
                }
            }

            if bm25 <= 0.0 && cosine < 0.08 {
                continue;
            }
            if bm25 > max_bm25 {
                max_bm25 = bm25;
            }
            let terms: Vec<String> = matched_set.into_keys().collect();
            scored_hits.push((entry, bm25, cosine, terms));
        }

        let time_label = temporal_window.map(|w| w.label);
        let mut results: Vec<MemorySearchHit> = scored_hits
            .into_iter()
            .map(|(entry, bm25, cosine, matched_terms)| {
                let norm_bm25 = if max_bm25 > 0.0 { bm25 / max_bm25 } else { 0.0 };
                let hybrid = 0.55 * norm_bm25 + 0.45 * cosine;
                let snippet = pick_best_snippet(&entry, &query_token_set);
                MemorySearchHit {
                    entry,
                    score: hybrid,
                    bm25_score: bm25,
                    cosine_score: cosine,
                    matched_snippet: snippet,
                    matched_terms,
                    parsed_time_label: time_label.clone(),
                }
            })
            .collect();

        results.sort_by(|a, b| {
            b.score
                .partial_cmp(&a.score)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| b.entry.visited_at_epoch.cmp(&a.entry.visited_at_epoch))
        });
        results.truncate(limit);
        Ok(results)
    }

    /// Finds related memories and potential claim/stance contradictions for a page being read.
    pub fn find_related_and_conflicting(
        &self,
        url: &str,
        title: &str,
        content: &str,
        limit: usize,
    ) -> Result<Vec<MemoryRelationHint>, PrismError> {
        if limit == 0 {
            return Ok(Vec::new());
        }
        let canonical = validate_memory_url(url).map(|(c, _)| c);
        let clean_title = sanitize_sentence(title).unwrap_or_default();
        let safe_content = sanitize_content_for_indexing(content);
        let current_weights = build_sparse_token_weights(&clean_title, &safe_content);
        if current_weights.is_empty() {
            return Ok(Vec::new());
        }

        let candidates = self.list_all_entries()?;
        let mut hints = Vec::new();
        for candidate in candidates {
            if canonical.as_deref() == Some(candidate.url.as_str()) {
                continue;
            }
            if let Some((relation_type, score, rationale, shared_terms)) =
                evaluate_relation(&clean_title, &safe_content, &current_weights, &candidate)
            {
                hints.push(MemoryRelationHint {
                    target_entry: candidate,
                    relation_type,
                    score,
                    rationale,
                    shared_terms,
                });
            }
        }

        hints.sort_by(|a, b| {
            let a_conflict = matches!(a.relation_type, MemoryRelationType::Contradicts);
            let b_conflict = matches!(b.relation_type, MemoryRelationType::Contradicts);
            b_conflict.cmp(&a_conflict).then_with(|| {
                b.score
                    .partial_cmp(&a.score)
                    .unwrap_or(std::cmp::Ordering::Equal)
            })
        });
        hints.truncate(limit);
        Ok(hints)
    }

    pub fn list_all_entries(&self) -> Result<Vec<BrowsingMemoryEntry>, PrismError> {
        self.storage.with_connection(|conn| {
            let mut stmt = conn
                .prepare(
                    "SELECT id, url, origin, title, summary, key_claims_json, token_weights_json, visited_at_epoch
                     FROM browsing_memory_entries
                     ORDER BY visited_at_epoch DESC",
                )
                .map_err(|_| PrismError::InternalError)?;
            let rows = stmt
                .query_map([], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, String>(3)?,
                        row.get::<_, String>(4)?,
                        row.get::<_, String>(5)?,
                        row.get::<_, String>(6)?,
                        row.get::<_, i64>(7)?,
                    ))
                })
                .map_err(|_| PrismError::InternalError)?;

            let mut entries = Vec::new();
            for row in rows {
                let (id, url, origin, title, summary, claims_json, weights_json, visited_at_epoch) =
                    row.map_err(|_| PrismError::InternalError)?;
                let key_claims: Vec<String> = serde_json::from_str(&claims_json).unwrap_or_default();
                let token_weights: HashMap<String, f32> =
                    serde_json::from_str(&weights_json).unwrap_or_default();
                entries.push(BrowsingMemoryEntry {
                    id,
                    url,
                    origin,
                    title,
                    summary,
                    key_claims,
                    token_weights,
                    visited_at_epoch,
                });
            }
            Ok(entries)
        })
    }

    pub fn list_links(&self) -> Result<Vec<BrowsingMemoryLink>, PrismError> {
        self.storage.with_connection(|conn| {
            let mut stmt = conn
                .prepare(
                    "SELECT source_id, target_id, relation_type, score, rationale
                     FROM browsing_memory_links
                     ORDER BY score DESC",
                )
                .map_err(|_| PrismError::InternalError)?;
            let rows = stmt
                .query_map([], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, f64>(3)?,
                        row.get::<_, String>(4)?,
                    ))
                })
                .map_err(|_| PrismError::InternalError)?;

            let mut links = Vec::new();
            for row in rows {
                let (source_id, target_id, raw_type, score, rationale) =
                    row.map_err(|_| PrismError::InternalError)?;
                if let Some(relation_type) = MemoryRelationType::parse_str(&raw_type) {
                    links.push(BrowsingMemoryLink {
                        source_id,
                        target_id,
                        relation_type,
                        score: score as f32,
                        rationale,
                    });
                }
            }
            Ok(links)
        })
    }

    pub fn delete_entry(&self, id: &str) -> Result<bool, PrismError> {
        self.storage.with_connection(|conn| {
            let affected = conn
                .execute(
                    "DELETE FROM browsing_memory_entries WHERE id = ?1",
                    params![id],
                )
                .map_err(|_| PrismError::InternalError)?;
            Ok(affected > 0)
        })
    }

    pub fn clear_all(&self) -> Result<usize, PrismError> {
        self.storage.with_connection(|conn| {
            let _ = conn.execute("DELETE FROM browsing_memory_links", []);
            let affected = conn
                .execute("DELETE FROM browsing_memory_entries", [])
                .map_err(|_| PrismError::InternalError)?;
            Ok(affected)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bilingual_temporal_search_recalls_cloudflare_workers_memory_article() {
        let storage = PrismStorage::in_memory().unwrap();
        let engine = LocalBrowsingMemoryEngine::new(&storage);
        let now = 1_800_000_000i64;

        // Indexed 7 days ago (within "上週" window)
        engine
            .index_page(&MemoryIndexInput {
                url: "https://blog.cloudflare.com/workers-memory-limits",
                title: "Cloudflare Workers 記憶體限制與 Isolate 運作機制",
                content: "每個 Cloudflare Workers Isolate 預設記憶體上限為 128 MB。超過記憶體限制會觸發 OOM 終止請求，建議以串流方式處理大型回應。",
                is_incognito: false,
                visited_at_epoch: Some(now - 7 * SECONDS_PER_DAY),
            })
            .unwrap()
            .expect("must index valid page");

        // Indexed 45 days ago (outside "上週" window)
        engine
            .index_page(&MemoryIndexInput {
                url: "https://old.example.com/workers-archive",
                title: "Cloudflare Workers 早期記憶體限制回顧",
                content: "這是兩個月前關於 Cloudflare Workers 記憶體限制的舊文章。",
                is_incognito: false,
                visited_at_epoch: Some(now - 45 * SECONDS_PER_DAY),
            })
            .unwrap();

        // Unrelated page 6 days ago
        engine
            .index_page(&MemoryIndexInput {
                url: "https://coffee.example.com/pour-over-guide",
                title: "手沖咖啡水溫與研磨度指南",
                content: "淺焙豆建議使用 92 度水溫沖煮，時間控制在兩分鐘內。",
                is_incognito: false,
                visited_at_epoch: Some(now - 6 * SECONDS_PER_DAY),
            })
            .unwrap();

        let hits = engine
            .semantic_search(
                "上週看過那篇講 Cloudflare Workers 記憶體限制的文章",
                5,
                Some(now),
            )
            .unwrap();

        assert_eq!(hits.len(), 1);
        assert_eq!(
            hits[0].entry.url,
            "https://blog.cloudflare.com/workers-memory-limits"
        );
        assert_eq!(hits[0].parsed_time_label.as_deref(), Some("上週"));
        assert!(hits[0].score > 0.3);
        assert!(hits[0].matched_snippet.contains("128 MB"));
    }

    #[test]
    fn detects_related_topics_and_numeric_or_stance_contradictions() {
        let storage = PrismStorage::in_memory().unwrap();
        let engine = LocalBrowsingMemoryEngine::new(&storage);
        let now = 1_800_000_000i64;

        engine
            .index_page(&MemoryIndexInput {
                url: "https://docs.example.com/workers-2024",
                title: "Cloudflare Workers 記憶體配置指南",
                content: "Cloudflare Workers 每個 isolate 的記憶體上限固定為 128 MB，強烈推薦在邊緣節點使用快取。",
                is_incognito: false,
                visited_at_epoch: Some(now - 5 * SECONDS_PER_DAY),
            })
            .unwrap();

        // New article reports a conflicting numeric limit (512 MB vs 128 MB)
        let numeric_hints = engine
            .find_related_and_conflicting(
                "https://news.example.com/workers-2026-update",
                "Cloudflare Workers 記憶體上限更新",
                "最新方案指出 Cloudflare Workers 單一 isolate 記憶體上限已提升至 512 MB。",
                5,
            )
            .unwrap();
        assert!(!numeric_hints.is_empty());
        assert_eq!(
            numeric_hints[0].relation_type,
            MemoryRelationType::Contradicts
        );
        assert!(numeric_hints[0].rationale.contains("512 MB"));
        assert!(numeric_hints[0].rationale.contains("128 MB"));

        // New article with opposing stance on same topic
        let stance_hints = engine
            .find_related_and_conflicting(
                "https://opinion.example.com/workers-critique",
                "Cloudflare Workers 邊緣快取實測",
                "我們不建議使用 Cloudflare Workers 邊緣快取處理動態資料，避免使用過時架構。",
                5,
            )
            .unwrap();
        assert!(!stance_hints.is_empty());
        assert_eq!(
            stance_hints[0].relation_type,
            MemoryRelationType::Contradicts
        );

        // New article on closely related topic without contradiction
        let related_hints = engine
            .find_related_and_conflicting(
                "https://guide.example.com/workers-best-practices",
                "Cloudflare Workers 記憶體與快取最佳實踐",
                "在 Cloudflare Workers 的 isolate 中善用邊緣快取可維持高效能與穩定延遲。",
                5,
            )
            .unwrap();
        assert!(!related_hints.is_empty());
        assert_eq!(related_hints[0].relation_type, MemoryRelationType::Related);
    }

    #[test]
    fn enforces_incognito_scheme_and_clear_invariants() {
        let storage = PrismStorage::in_memory().unwrap();
        let engine = LocalBrowsingMemoryEngine::new(&storage);

        assert!(engine
            .index_page(&MemoryIndexInput {
                url: "https://example.com/private",
                title: "Private Research",
                content: "Should never be written in incognito mode.",
                is_incognito: true,
                visited_at_epoch: Some(1_800_000_000),
            })
            .unwrap()
            .is_none());

        assert!(engine
            .index_page(&MemoryIndexInput {
                url: "file:///etc/passwd",
                title: "Local File",
                content: "Non-HTTP URLs must never be indexed.",
                is_incognito: false,
                visited_at_epoch: Some(1_800_000_000),
            })
            .unwrap()
            .is_none());

        let saved = engine
            .index_page(&MemoryIndexInput {
                url: "https://docs.rust-lang.org/book/",
                title: "The Rust Programming Language",
                content: "Rust guarantees memory safety without garbage collection.",
                is_incognito: false,
                visited_at_epoch: Some(1_800_000_000),
            })
            .unwrap()
            .expect("normal https page must persist");

        assert_eq!(engine.list_all_entries().unwrap().len(), 1);
        assert!(engine.delete_entry(&saved.id).unwrap());
        assert!(engine.list_all_entries().unwrap().is_empty());

        engine
            .index_page(&MemoryIndexInput {
                url: "https://sqlite.org/fts5.html",
                title: "SQLite FTS5 Extension",
                content: "FTS5 provides full-text search with BM25 ranking inside SQLite.",
                is_incognito: false,
                visited_at_epoch: Some(1_800_000_000),
            })
            .unwrap();
        assert_eq!(engine.clear_all().unwrap(), 1);
        assert!(engine.list_all_entries().unwrap().is_empty());
    }

    #[test]
    fn strips_url_credentials_and_never_persists_secrets_in_token_weights() {
        let storage = PrismStorage::in_memory().unwrap();
        let engine = LocalBrowsingMemoryEngine::new(&storage);

        let entry = engine
            .index_page(&MemoryIndexInput {
                url: "https://alice:hunter2@docs.example.com/guide?page=3&access_token=eyJhbGciOiJIUzI1NiJ9.payload.sig&api_key=sk-or-v1-secretkey999&code=oauthcode123#access_token=frag_tok",
                title: "Cloudflare Workers Security Guide",
                content: "Cloudflare Workers isolates stay fast at the edge. \
                          Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.secretpayload.signature999. \
                          Backup key sk-or-v1-abcdef1234567890abcdef1234567890 and ghp_1234567890abcdef1234567890abcdef1234. \
                          Card 4532-0151-1283-0366 should never be indexed. \
                          Memory ceiling defaults to 128 MB per isolate.",
                is_incognito: false,
                visited_at_epoch: Some(1_800_000_000),
            })
            .unwrap()
            .expect("safe portion of page should still be indexed");

        // URL must strip userinfo, sensitive query parameters, and sensitive fragment while keeping benign params.
        assert_eq!(entry.url, "https://docs.example.com/guide?page=3");
        let serialized = serde_json::to_string(&entry).unwrap();
        for leaked in [
            "hunter2",
            "alice",
            "eyJhbGciOiJIUzI1NiJ9",
            "secretpayload",
            "sk-or-v1",
            "secretkey999",
            "ghp_1234567890",
            "4532",
            "0366",
            "oauthcode123",
            "frag_tok",
        ] {
            assert!(
                !serialized.contains(leaked),
                "sensitive secret '{leaked}' leaked into stored memory entry: {serialized}"
            );
        }
        assert!(entry.token_weights.contains_key("cloudflare"));
        assert!(entry.token_weights.contains_key("worker"));

        // Page whose title & content are exclusively secrets must NOT be indexed at all.
        let secret_only = engine
            .index_page(&MemoryIndexInput {
                url: "https://vault.example.com/dump",
                title: "Bearer sk-or-v1-topsecret99999999999999",
                content: "ghp_1234567890abcdef1234567890abcdef1234",
                is_incognito: false,
                visited_at_epoch: Some(1_800_000_000),
            })
            .unwrap();
        assert!(secret_only.is_none());
    }
}
