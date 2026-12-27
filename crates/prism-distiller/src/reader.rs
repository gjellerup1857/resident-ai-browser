//! Semantic Reader Markdown distiller (`ReaderDistiller`).
//!
//! Converts raw HTML into clean, low-token Markdown by stripping scripts, styles, navigation,
//! sidebars, footers, hidden elements, and ad/cookie containers while preserving semantic
//! structure (headings, paragraphs, lists, blockquotes, links, code blocks, and tables)
//! and optional `[來源 N]` citation anchors.

use serde::{Deserialize, Serialize};

use crate::error::{clamp_max_tokens, DEFAULT_MAX_TOKENS};
use crate::tokens::{estimate_tokens, truncate_to_tokens};

/// Configuration options for [`ReaderDistiller`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReaderOptions {
    /// Maximum token budget for output Markdown (clamped to `256..=8192`).
    pub max_tokens: u32,
    /// Append `[來源 N]` anchors to distilled content blocks for cross-page citation lookup.
    pub include_source_anchors: bool,
    /// Include the `<title>` as an H1 heading if the body contains no `<h1>`.
    pub fallback_title_heading: bool,
}

impl Default for ReaderOptions {
    fn default() -> Self {
        Self {
            max_tokens: DEFAULT_MAX_TOKENS,
            include_source_anchors: true,
            fallback_title_heading: true,
        }
    }
}

/// Citation entry corresponding to a `[來源 N]` anchor in distilled Markdown.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SourceCitation {
    /// 1-based citation index (`1`, `2`, ...).
    pub index: u32,
    /// Rendered anchor string, e.g. `"[來源 1]"`.
    pub anchor: String,
    /// Semantic block kind (`"p"`, `"list"`, `"blockquote"`, `"code"`, `"table"`).
    pub block_kind: String,
    /// Short excerpt of the original text for highlight / scroll-to-text lookup.
    pub excerpt: String,
}

/// Result returned by [`ReaderDistiller`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReaderOutput {
    /// Extracted `<title>` if present.
    pub title: Option<String>,
    /// Distilled Markdown respecting `max_tokens`.
    pub markdown: String,
    /// Estimated token count of `markdown`.
    pub estimated_tokens: u32,
    /// Estimated token count of the original raw HTML input.
    pub raw_estimated_tokens: u32,
    /// Whether `markdown` was truncated to fit `max_tokens`.
    pub truncated: bool,
    /// Source citation anchors present in the returned `markdown`.
    pub citations: Vec<SourceCitation>,
}

/// Stateless Semantic Reader Markdown distiller.
#[derive(Debug, Default, Clone)]
pub struct ReaderDistiller;

impl ReaderDistiller {
    /// Creates a new `ReaderDistiller`.
    pub fn new() -> Self {
        Self
    }

    /// Distills raw HTML to semantic Markdown with `[來源 N]` anchors and `max_tokens` budget
    /// (clamped to `256..=8192`).
    pub fn distill(&self, html: &str, max_tokens: u32) -> ReaderOutput {
        self.distill_with_options(
            html,
            &ReaderOptions {
                max_tokens,
                ..ReaderOptions::default()
            },
        )
    }

    /// Distills raw HTML with explicit [`ReaderOptions`].
    pub fn distill_with_options(&self, html: &str, options: &ReaderOptions) -> ReaderOutput {
        let raw_estimated_tokens = estimate_tokens(html);
        let effective_max_tokens = clamp_max_tokens(options.max_tokens);

        let tokens = tokenize_html(html);
        let mut builder = MarkdownBuilder::new(options.include_source_anchors);
        builder.process_tokens(&tokens);
        let (title, raw_markdown, mut citations) = builder.finish(options.fallback_title_heading);

        let (markdown, estimated_tokens, truncated) =
            truncate_to_tokens(&raw_markdown, effective_max_tokens);

        // Keep only citations whose anchors survived truncation so metadata stays consistent.
        if truncated && !citations.is_empty() {
            citations.retain(|c| markdown.contains(&c.anchor));
        }

        ReaderOutput {
            title,
            markdown,
            estimated_tokens,
            raw_estimated_tokens,
            truncated,
            citations,
        }
    }
}

// ============================================================================
// Zero-dependency fault-tolerant streaming HTML tokenizer
// ============================================================================

#[derive(Debug, Clone)]
enum HtmlToken {
    StartTag {
        name: String,
        attrs: Vec<(String, String)>,
        self_closing: bool,
    },
    EndTag {
        name: String,
    },
    Text(String),
}

const VOID_ELEMENTS: &[&str] = &[
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source",
    "track", "wbr",
];

/// Elements whose interior must be skipped verbatim until the matching closing tag.
const RAW_SKIP_ELEMENTS: &[&str] = &["script", "style", "noscript", "svg", "template", "iframe"];

/// Structural noise containers stripped along with their entire subtree.
const NOISE_CONTAINER_ELEMENTS: &[&str] = &["nav", "aside", "footer", "head"];

/// Exact token matches (split on whitespace, `-`, `_`) indicating ads, banners, or chrome noise.
const NOISE_CLASS_ID_TOKENS: &[&str] = &[
    "ad",
    "ads",
    "advert",
    "advertisement",
    "adbox",
    "adslot",
    "adunit",
    "adsense",
    "adbanner",
    "sponsored",
    "sponsor",
    "promo",
    "promobox",
    "cookie",
    "cookies",
    "cookiebanner",
    "cookieconsent",
    "onetrust",
    "cookiebot",
    "didomi",
    "newsletter",
    "sidebar",
    "sharebar",
    "socialshare",
    "outbrain",
    "taboola",
    "paywall",
    "popup",
    "modal",
    "interstitial",
    "breadcrumb",
    "breadcrumbs",
];

/// Compound substrings (hyphen/underscore bounded) indicating ad or chrome containers.
const NOISE_COMPOUND_MARKERS: &[&str] = &[
    "ad-container",
    "ad-wrapper",
    "ad-slot",
    "ad-banner",
    "ad-unit",
    "ad-box",
    "google-ad",
    "dfp-ad",
    "gpt-ad",
    "sponsored-content",
    "sponsored-post",
    "cookie-banner",
    "cookie-consent",
    "cookie-notice",
    "promo-banner",
    "related-posts",
    "related-articles",
    "social-share",
    "share-buttons",
    "newsletter-signup",
];

fn is_void_element(name: &str) -> bool {
    VOID_ELEMENTS.contains(&name)
}

fn is_raw_skip_element(name: &str) -> bool {
    RAW_SKIP_ELEMENTS.contains(&name)
}

fn tokenize_html(input: &str) -> Vec<HtmlToken> {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut pos = 0usize;
    let mut out = Vec::new();

    while pos < len {
        if bytes[pos] == b'<' {
            // HTML comment: <!-- ... -->
            if input[pos..].starts_with("<!--") {
                if let Some(end) = input[pos + 4..].find("-->") {
                    pos = pos + 4 + end + 3;
                } else {
                    break;
                }
                continue;
            }
            // CDATA: <![CDATA[ ... ]]>
            if input[pos..].starts_with("<![CDATA[") {
                if let Some(end) = input[pos + 9..].find("]]>") {
                    out.push(HtmlToken::Text(input[pos + 9..pos + 9 + end].to_string()));
                    pos = pos + 9 + end + 3;
                } else {
                    break;
                }
                continue;
            }
            // DOCTYPE or processing instruction: <! ... > or <? ... >
            if pos + 1 < len && (bytes[pos + 1] == b'!' || bytes[pos + 1] == b'?') {
                if let Some(end) = input[pos + 2..].find('>') {
                    pos = pos + 2 + end + 1;
                } else {
                    break;
                }
                continue;
            }

            // Closing tag: </name ...>
            if pos + 1 < len && bytes[pos + 1] == b'/' {
                let tag_end = find_tag_end(input, pos + 2);
                let inner = input[pos + 2..tag_end].trim();
                let name = inner
                    .split(|c: char| c.is_ascii_whitespace() || c == '/')
                    .next()
                    .unwrap_or("")
                    .to_ascii_lowercase();
                if !name.is_empty() {
                    out.push(HtmlToken::EndTag { name });
                }
                pos = (tag_end + 1).min(len);
                continue;
            }

            // Opening tag: must start with ASCII letter after `<`
            if pos + 1 < len && bytes[pos + 1].is_ascii_alphabetic() {
                let tag_end = find_tag_end(input, pos + 1);
                let raw_tag = &input[pos + 1..tag_end];
                let (name, attrs, self_closing) = parse_start_tag(raw_tag);

                if !name.is_empty() {
                    let is_raw = is_raw_skip_element(&name);
                    let effective_self_closing = self_closing || is_void_element(&name);

                    if is_raw {
                        pos = (tag_end + 1).min(len);
                        if !effective_self_closing {
                            pos = skip_until_closing_tag(input, pos, &name);
                        }
                        continue;
                    }

                    out.push(HtmlToken::StartTag {
                        name,
                        attrs,
                        self_closing: effective_self_closing,
                    });
                }

                pos = (tag_end + 1).min(len);
                continue;
            }

            // Lone `<` not starting a tag: treat as literal text.
            out.push(HtmlToken::Text("<".to_string()));
            pos += 1;
        } else {
            let start = pos;
            while pos < len && bytes[pos] != b'<' {
                pos += 1;
            }
            if pos > start {
                out.push(HtmlToken::Text(decode_html_entities(&input[start..pos])));
            }
        }
    }

    out
}

/// Finds the index of the closing `>` of a tag, respecting single and double quoted attribute values.
fn find_tag_end(input: &str, mut pos: usize) -> usize {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut quote: Option<u8> = None;

    while pos < len {
        let b = bytes[pos];
        match quote {
            Some(q) => {
                if b == q {
                    quote = None;
                }
            }
            None => {
                if b == b'"' || b == b'\'' {
                    quote = Some(b);
                } else if b == b'>' {
                    return pos;
                }
            }
        }
        pos += 1;
    }

    len
}

/// Skips raw element contents (`<script>`, `<style>`, `<svg>`, etc.) until matching `</tag_name>`.
fn skip_until_closing_tag(input: &str, start: usize, tag_name: &str) -> usize {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut pos = start;
    let mut nesting = 1usize;
    let tag_bytes = tag_name.as_bytes();
    let tag_len = tag_bytes.len();

    while pos < len {
        if bytes[pos] == b'<' {
            // Check closing tag `</tag_name`
            if pos + 2 + tag_len <= len
                && bytes[pos + 1] == b'/'
                && bytes[pos + 2..pos + 2 + tag_len].eq_ignore_ascii_case(tag_bytes)
            {
                let after = pos + 2 + tag_len;
                if after == len
                    || bytes[after] == b'>'
                    || bytes[after].is_ascii_whitespace()
                    || bytes[after] == b'/'
                {
                    let end = find_tag_end(input, after);
                    nesting -= 1;
                    pos = (end + 1).min(len);
                    if nesting == 0 {
                        return pos;
                    }
                    continue;
                }
            }
            // Handle nested `<svg>` inside `<svg>` or nested `<template>` inside `<template>`.
            if matches!(tag_name, "svg" | "template" | "noscript")
                && pos + 1 + tag_len <= len
                && bytes[pos + 1..pos + 1 + tag_len].eq_ignore_ascii_case(tag_bytes)
            {
                let after = pos + 1 + tag_len;
                if after < len && (bytes[after] == b'>' || bytes[after].is_ascii_whitespace()) {
                    let end = find_tag_end(input, after);
                    let raw = input[pos + 1..end].trim_end();
                    if !raw.ends_with('/') {
                        nesting += 1;
                    }
                    pos = (end + 1).min(len);
                    continue;
                }
            }
        }
        pos += 1;
    }

    len
}

fn parse_start_tag(raw: &str) -> (String, Vec<(String, String)>, bool) {
    let trimmed = raw.trim();
    let self_closing = trimmed.ends_with('/');
    let content = if self_closing {
        trimmed[..trimmed.len() - 1].trim_end()
    } else {
        trimmed
    };

    let bytes = content.as_bytes();
    let len = bytes.len();
    let mut pos = 0usize;

    while pos < len && !bytes[pos].is_ascii_whitespace() && bytes[pos] != b'/' {
        pos += 1;
    }
    let name = content[..pos].to_ascii_lowercase();
    let mut attrs = Vec::new();

    while pos < len {
        while pos < len && (bytes[pos].is_ascii_whitespace() || bytes[pos] == b'/') {
            pos += 1;
        }
        if pos >= len {
            break;
        }

        let key_start = pos;
        while pos < len
            && !bytes[pos].is_ascii_whitespace()
            && bytes[pos] != b'='
            && bytes[pos] != b'/'
        {
            pos += 1;
        }
        let key = content[key_start..pos].to_ascii_lowercase();

        while pos < len && bytes[pos].is_ascii_whitespace() {
            pos += 1;
        }

        let value = if pos < len && bytes[pos] == b'=' {
            pos += 1;
            while pos < len && bytes[pos].is_ascii_whitespace() {
                pos += 1;
            }
            if pos < len && (bytes[pos] == b'"' || bytes[pos] == b'\'') {
                let q = bytes[pos];
                pos += 1;
                let val_start = pos;
                while pos < len && bytes[pos] != q {
                    pos += 1;
                }
                let val = decode_html_entities(&content[val_start..pos]);
                if pos < len {
                    pos += 1;
                }
                val
            } else {
                let val_start = pos;
                while pos < len && !bytes[pos].is_ascii_whitespace() {
                    pos += 1;
                }
                decode_html_entities(&content[val_start..pos])
            }
        } else {
            String::new()
        };

        if !key.is_empty() {
            attrs.push((key, value));
        }
    }

    (name, attrs, self_closing)
}

fn decode_html_entities(s: &str) -> String {
    if !s.contains('&') {
        return s.to_string();
    }

    let mut out = String::with_capacity(s.len());
    let bytes = s.as_bytes();
    let len = bytes.len();
    let mut i = 0usize;

    while i < len {
        if bytes[i] == b'&' {
            if let Some(semi_rel) = s[i + 1..].find(';') {
                if semi_rel <= 12 {
                    let entity = &s[i + 1..i + 1 + semi_rel];
                    if let Some(decoded) = decode_single_entity(entity) {
                        out.push_str(decoded.as_str());
                        i += semi_rel + 2;
                        continue;
                    }
                }
            }
        }
        let ch = s[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }

    out
}

fn decode_single_entity(entity: &str) -> Option<String> {
    if let Some(hex) = entity
        .strip_prefix("#x")
        .or_else(|| entity.strip_prefix("#X"))
    {
        let code = u32::from_str_radix(hex, 16).ok()?;
        let ch = char::from_u32(code)?;
        return Some(ch.to_string());
    }
    if let Some(dec) = entity.strip_prefix('#') {
        let code = dec.parse::<u32>().ok()?;
        let ch = char::from_u32(code)?;
        return Some(ch.to_string());
    }

    let mapped = match entity {
        "amp" => "&",
        "lt" => "<",
        "gt" => ">",
        "quot" => "\"",
        "apos" => "'",
        "nbsp" => " ",
        "mdash" => "—",
        "ndash" => "–",
        "hellip" => "…",
        "copy" => "©",
        "reg" => "®",
        "trade" => "™",
        "ldquo" => "“",
        "rdquo" => "”",
        "lsquo" => "‘",
        "rsquo" => "’",
        "laquo" => "«",
        "raquo" => "»",
        "middot" => "·",
        "bull" => "•",
        _ => return None,
    };
    Some(mapped.to_string())
}

// ============================================================================
// Semantic Markdown builder with noise filtering & `[來源 N]` anchors
// ============================================================================

fn get_attr<'a>(attrs: &'a [(String, String)], name: &str) -> Option<&'a str> {
    attrs
        .iter()
        .find(|(k, _)| k == name)
        .map(|(_, v)| v.as_str())
}

fn is_hidden_or_ad_element(tag: &str, attrs: &[(String, String)], inside_article: bool) -> bool {
    // Structural noise tags (head is handled specially so <title> can still be read).
    if NOISE_CONTAINER_ELEMENTS.contains(&tag) && tag != "head" {
        return true;
    }

    // Site-level header chrome outside article/main when explicitly marked banner/navigation.
    if tag == "header" && !inside_article {
        if let Some(role) = get_attr(attrs, "role") {
            let role_l = role.to_ascii_lowercase();
            if role_l == "banner" || role_l == "navigation" {
                return true;
            }
        }
    }

    // Explicit ARIA / HTML hidden attributes.
    if get_attr(attrs, "hidden").is_some() {
        return true;
    }
    if get_attr(attrs, "aria-hidden").is_some_and(|v| v.eq_ignore_ascii_case("true")) {
        return true;
    }
    if let Some(role) = get_attr(attrs, "role") {
        let role_l = role.to_ascii_lowercase();
        if matches!(
            role_l.as_str(),
            "navigation" | "complementary" | "contentinfo" | "search"
        ) {
            return true;
        }
    }
    if let Some(style) = get_attr(attrs, "style") {
        let compact: String = style
            .chars()
            .filter(|c| !c.is_whitespace())
            .map(|c| c.to_ascii_lowercase())
            .collect();
        if compact.contains("display:none") || compact.contains("visibility:hidden") {
            return true;
        }
    }

    // Data attributes explicitly marking advertisements.
    for (k, v) in attrs {
        if matches!(
            k.as_str(),
            "data-ad" | "data-ad-slot" | "data-ad-client" | "data-ad-unit" | "data-sponsored"
        ) {
            return true;
        }
        if (k == "data-testid" || k == "data-component") && matches_noise_identifier(v) {
            return true;
        }
    }

    // Check `class` and `id` with token-boundary awareness (avoids false positives like `header`, `loading`, `shadow`).
    for attr_name in ["class", "id"] {
        if let Some(val) = get_attr(attrs, attr_name) {
            if matches_noise_identifier(val) {
                return true;
            }
        }
    }

    false
}

fn matches_noise_identifier(raw: &str) -> bool {
    let lower = raw.to_ascii_lowercase();
    for marker in NOISE_COMPOUND_MARKERS {
        if lower.contains(marker) {
            return true;
        }
    }
    for word in lower.split(|c: char| c.is_ascii_whitespace() || c == '-' || c == '_') {
        if !word.is_empty() && NOISE_CLASS_ID_TOKENS.contains(&word) {
            return true;
        }
    }
    false
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ListKind {
    Unordered,
    Ordered(usize),
}

#[derive(Debug, Default)]
struct TableState {
    rows: Vec<(Vec<String>, bool)>, // (cells, is_header_row)
    current_row: Vec<String>,
    current_row_is_header: bool,
    in_cell: bool,
    cell_buf: String,
    in_thead: bool,
}

struct MarkdownBuilder {
    include_source_anchors: bool,
    blocks: Vec<String>,
    citations: Vec<SourceCitation>,
    next_citation_idx: u32,

    // Context flags
    title: Option<String>,
    in_head: bool,
    in_title: bool,
    title_buf: String,
    has_h1: bool,
    article_depth: usize,

    // Subtree skip stack: tag name + depth counter
    skip_stack: Vec<String>,

    // Active block buffers
    current_inline: String,
    active_heading: Option<u8>,
    blockquote_depth: usize,
    list_stack: Vec<ListKind>,
    pending_list_items: Vec<String>,
    in_li: bool,

    // Links
    link_stack: Vec<(String, String)>, // (href, label_buf)

    // Preformatted / code
    in_pre: bool,
    pre_lang: Option<String>,
    pre_buf: String,
    in_inline_code: bool,

    // Table
    table: Option<TableState>,
}

impl MarkdownBuilder {
    fn new(include_source_anchors: bool) -> Self {
        Self {
            include_source_anchors,
            blocks: Vec::new(),
            citations: Vec::new(),
            next_citation_idx: 1,
            title: None,
            in_head: false,
            in_title: false,
            title_buf: String::new(),
            has_h1: false,
            article_depth: 0,
            skip_stack: Vec::new(),
            current_inline: String::new(),
            active_heading: None,
            blockquote_depth: 0,
            list_stack: Vec::new(),
            pending_list_items: Vec::new(),
            in_li: false,
            link_stack: Vec::new(),
            in_pre: false,
            pre_lang: None,
            pre_buf: String::new(),
            in_inline_code: false,
            table: None,
        }
    }

    fn process_tokens(&mut self, tokens: &[HtmlToken]) {
        for tok in tokens {
            match tok {
                HtmlToken::StartTag {
                    name,
                    attrs,
                    self_closing,
                } => self.on_start_tag(name, attrs, *self_closing),
                HtmlToken::EndTag { name } => self.on_end_tag(name),
                HtmlToken::Text(text) => self.on_text(text),
            }
        }
        self.flush_paragraph();
        self.flush_list_block();
    }

    fn on_start_tag(&mut self, name: &str, attrs: &[(String, String)], self_closing: bool) {
        // Track `<title>` regardless of whether `<head>` wrapper is present.
        if name == "title" {
            if !self_closing {
                self.in_title = true;
                self.title_buf.clear();
            }
            return;
        }
        // Track `<head>` so metadata isn't dumped into Markdown body.
        if name == "head" {
            if !self_closing {
                self.in_head = true;
            }
            return;
        }
        if self.in_head || self.in_title {
            return;
        }

        // If already inside a skipped noise subtree, maintain tag nesting.
        if !self.skip_stack.is_empty() {
            if !self_closing {
                self.skip_stack.push(name.to_string());
            }
            return;
        }

        // Check whether this element starts a new noise/ad/hidden subtree.
        if is_hidden_or_ad_element(name, attrs, self.article_depth > 0) {
            if !self_closing {
                self.skip_stack.push(name.to_string());
            }
            return;
        }

        if matches!(name, "article" | "main") && !self_closing {
            self.article_depth += 1;
        }

        // Inside `<pre>`, capture language class from `<code>` if present.
        if self.in_pre {
            if name == "code" {
                if let Some(cls) = get_attr(attrs, "class") {
                    for part in cls.split_whitespace() {
                        if let Some(lang) = part
                            .strip_prefix("language-")
                            .or_else(|| part.strip_prefix("lang-"))
                        {
                            if !lang.is_empty() {
                                self.pre_lang = Some(lang.to_string());
                            }
                        }
                    }
                }
            } else if name == "br" {
                self.pre_buf.push('\n');
            }
            return;
        }

        // Table handling
        if name == "table" {
            self.flush_paragraph();
            self.flush_list_block();
            if !self_closing {
                self.table = Some(TableState::default());
            }
            return;
        }
        if let Some(table) = self.table.as_mut() {
            match name {
                "thead" => table.in_thead = true,
                "tr" => {
                    table.current_row.clear();
                    table.current_row_is_header = table.in_thead;
                }
                "th" => {
                    table.in_cell = true;
                    table.current_row_is_header = true;
                    table.cell_buf.clear();
                }
                "td" => {
                    table.in_cell = true;
                    table.cell_buf.clear();
                }
                "br" if table.in_cell => table.cell_buf.push(' '),
                _ => {}
            }
            return;
        }

        match name {
            "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => {
                self.flush_paragraph();
                self.flush_list_block();
                let level = name.as_bytes()[1] - b'0';
                if level == 1 {
                    self.has_h1 = true;
                }
                self.active_heading = Some(level);
            }
            "p" | "div" | "section" | "article" | "main" | "header" => {
                if !self.in_li && self.active_heading.is_none() {
                    self.flush_paragraph();
                }
            }
            "br" => {
                self.push_inline_text("\n");
            }
            "hr" => {
                self.flush_paragraph();
                self.flush_list_block();
                self.blocks.push("---".to_string());
            }
            "blockquote" => {
                self.flush_paragraph();
                self.flush_list_block();
                if !self_closing {
                    self.blockquote_depth += 1;
                }
            }
            "ul" => {
                if self.in_li {
                    self.flush_list_item();
                    self.in_li = false;
                } else {
                    self.flush_paragraph();
                }
                if !self_closing {
                    self.list_stack.push(ListKind::Unordered);
                }
            }
            "ol" => {
                if self.in_li {
                    self.flush_list_item();
                    self.in_li = false;
                } else {
                    self.flush_paragraph();
                }
                if !self_closing {
                    self.list_stack.push(ListKind::Ordered(1));
                }
            }
            "li" => {
                if self.in_li {
                    self.flush_list_item();
                }
                self.in_li = true;
                self.current_inline.clear();
            }
            "pre" => {
                self.flush_paragraph();
                self.flush_list_block();
                if !self_closing {
                    self.in_pre = true;
                    self.pre_lang = None;
                    self.pre_buf.clear();
                }
            }
            "code" => {
                if !self_closing && !self.in_inline_code {
                    self.in_inline_code = true;
                    self.push_inline_text("`");
                }
            }
            "strong" | "b" => {
                if !self_closing {
                    self.push_inline_text("**");
                }
            }
            "em" | "i" => {
                if !self_closing {
                    self.push_inline_text("*");
                }
            }
            "a" if !self_closing => {
                let href = get_attr(attrs, "href").unwrap_or("").trim().to_string();
                self.link_stack.push((href, String::new()));
            }
            _ => {}
        }
    }

    fn on_end_tag(&mut self, name: &str) {
        if name == "title" {
            self.in_title = false;
            let cleaned = normalize_whitespace(&self.title_buf);
            if !cleaned.is_empty() {
                self.title = Some(cleaned);
            }
            return;
        }
        if name == "head" {
            self.in_head = false;
            self.in_title = false;
            return;
        }
        if self.in_head {
            return;
        }

        if !self.skip_stack.is_empty() {
            if let Some(pos) = self.skip_stack.iter().rposition(|t| t == name) {
                self.skip_stack.truncate(pos);
            }
            return;
        }

        if matches!(name, "article" | "main") {
            self.article_depth = self.article_depth.saturating_sub(1);
        }

        if self.in_pre {
            if name == "pre" {
                self.in_pre = false;
                let code = self.pre_buf.trim_matches('\n').to_string();
                if !code.trim().is_empty() {
                    let lang = self.pre_lang.take().unwrap_or_default();
                    let block = format!("```{lang}\n{code}\n```");
                    self.push_cited_block("code", &block, &code);
                }
                self.pre_buf.clear();
            }
            return;
        }

        if self.table.is_some() {
            match name {
                "table" => {
                    if let Some(table) = self.table.take() {
                        if let Some((rendered, excerpt)) = render_markdown_table(&table) {
                            self.push_cited_block("table", &rendered, &excerpt);
                        }
                    }
                }
                "thead" => {
                    if let Some(t) = self.table.as_mut() {
                        t.in_thead = false;
                    }
                }
                "th" | "td" => {
                    if let Some(t) = self.table.as_mut() {
                        if t.in_cell {
                            let cell = normalize_whitespace(&t.cell_buf).replace('|', "\\|");
                            t.current_row.push(cell);
                            t.cell_buf.clear();
                            t.in_cell = false;
                        }
                    }
                }
                "tr" => {
                    if let Some(t) = self.table.as_mut() {
                        if t.in_cell {
                            let cell = normalize_whitespace(&t.cell_buf).replace('|', "\\|");
                            t.current_row.push(cell);
                            t.cell_buf.clear();
                            t.in_cell = false;
                        }
                        if t.current_row.iter().any(|c| !c.is_empty()) {
                            let row = std::mem::take(&mut t.current_row);
                            t.rows.push((row, t.current_row_is_header));
                        } else {
                            t.current_row.clear();
                        }
                        t.current_row_is_header = t.in_thead;
                    }
                }
                _ => {}
            }
            return;
        }

        match name {
            "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => {
                if let Some(level) = self.active_heading.take() {
                    let text = clean_inline_markdown(&self.current_inline);
                    self.current_inline.clear();
                    if !text.is_empty() {
                        let hashes = "#".repeat(level as usize);
                        self.blocks.push(format!("{hashes} {text}"));
                    }
                }
            }
            "p" | "div" | "section" | "article" | "main" => {
                if self.in_li {
                    if !self.current_inline.is_empty() && !self.current_inline.ends_with(' ') {
                        self.current_inline.push(' ');
                    }
                } else if self.active_heading.is_none() {
                    self.flush_paragraph();
                }
            }
            "blockquote" => {
                self.flush_paragraph();
                self.blockquote_depth = self.blockquote_depth.saturating_sub(1);
            }
            "li" => {
                if self.in_li {
                    self.flush_list_item();
                    self.in_li = false;
                }
            }
            "ul" | "ol" => {
                if self.in_li {
                    self.flush_list_item();
                    self.in_li = false;
                }
                self.list_stack.pop();
                if self.list_stack.is_empty() {
                    self.flush_list_block();
                }
            }
            "code" => {
                if self.in_inline_code {
                    self.in_inline_code = false;
                    self.push_inline_text("`");
                }
            }
            "strong" | "b" => {
                self.push_inline_text("**");
            }
            "em" | "i" => {
                self.push_inline_text("*");
            }
            "a" => {
                if let Some((href, label_raw)) = self.link_stack.pop() {
                    let label = clean_inline_markdown(&label_raw);
                    if !label.is_empty() {
                        let rendered = if is_safe_markdown_href(&href) {
                            format!("[{label}]({href})")
                        } else {
                            label
                        };
                        self.push_inline_text(&rendered);
                    }
                }
            }
            _ => {}
        }
    }

    fn on_text(&mut self, text: &str) {
        if self.in_title {
            self.title_buf.push_str(text);
            return;
        }
        if self.in_head {
            return;
        }
        if !self.skip_stack.is_empty() {
            return;
        }
        if self.in_pre {
            self.pre_buf.push_str(text);
            return;
        }
        if let Some(table) = self.table.as_mut() {
            if table.in_cell {
                table.cell_buf.push_str(text);
            }
            return;
        }

        self.push_inline_text(text);
    }

    fn push_inline_text(&mut self, s: &str) {
        if let Some((_, link_buf)) = self.link_stack.last_mut() {
            link_buf.push_str(s);
        } else {
            self.current_inline.push_str(s);
        }
    }

    fn flush_list_item(&mut self) {
        let text = clean_inline_markdown(&self.current_inline);
        self.current_inline.clear();
        if text.is_empty() {
            return;
        }

        let indent = "  ".repeat(self.list_stack.len().saturating_sub(1));
        let bullet = match self.list_stack.last_mut() {
            Some(ListKind::Ordered(n)) => {
                let b = format!("{n}. ");
                *n += 1;
                b
            }
            _ => "- ".to_string(),
        };

        self.pending_list_items
            .push(format!("{indent}{bullet}{text}"));
    }

    fn flush_list_block(&mut self) {
        if self.pending_list_items.is_empty() {
            return;
        }
        let joined = self.pending_list_items.join("\n");
        let excerpt = self.pending_list_items.first().cloned().unwrap_or_default();
        self.pending_list_items.clear();
        self.push_cited_block("list", &joined, &excerpt);
    }

    fn flush_paragraph(&mut self) {
        if self.active_heading.is_some() || self.in_li {
            return;
        }
        let text = clean_inline_markdown(&self.current_inline);
        self.current_inline.clear();
        if text.is_empty() {
            return;
        }

        if self.blockquote_depth > 0 {
            let prefix = "> ".repeat(self.blockquote_depth);
            let quoted = text
                .lines()
                .map(|l| format!("{prefix}{l}"))
                .collect::<Vec<_>>()
                .join("\n");
            self.push_cited_block("blockquote", &quoted, &text);
        } else {
            self.push_cited_block("p", &text, &text);
        }
    }

    fn push_cited_block(&mut self, kind: &str, block_md: &str, excerpt_source: &str) {
        if self.include_source_anchors {
            let idx = self.next_citation_idx;
            self.next_citation_idx += 1;
            let anchor = format!("[來源 {idx}]");
            let excerpt = make_excerpt(excerpt_source, 96);

            let rendered = if kind == "code" || kind == "table" {
                format!("{block_md}\n{anchor}")
            } else {
                format!("{block_md} {anchor}")
            };
            self.blocks.push(rendered);
            self.citations.push(SourceCitation {
                index: idx,
                anchor,
                block_kind: kind.to_string(),
                excerpt,
            });
        } else {
            self.blocks.push(block_md.to_string());
        }
    }

    fn finish(
        mut self,
        fallback_title_heading: bool,
    ) -> (Option<String>, String, Vec<SourceCitation>) {
        if fallback_title_heading && !self.has_h1 {
            if let Some(title) = &self.title {
                self.blocks.insert(0, format!("# {title}"));
            }
        }
        let md = self.blocks.join("\n\n");
        (self.title, md, self.citations)
    }
}

fn render_markdown_table(table: &TableState) -> Option<(String, String)> {
    if table.rows.is_empty() {
        return None;
    }

    let col_count = table
        .rows
        .iter()
        .map(|(cells, _)| cells.len())
        .max()
        .unwrap_or(0);
    if col_count == 0 {
        return None;
    }

    let mut lines = Vec::with_capacity(table.rows.len() + 1);
    let pad_row = |cells: &[String]| -> String {
        let mut padded = Vec::with_capacity(col_count);
        for i in 0..col_count {
            padded.push(cells.get(i).map(String::as_str).unwrap_or(""));
        }
        format!("| {} |", padded.join(" | "))
    };

    let (first_cells, _) = &table.rows[0];
    lines.push(pad_row(first_cells));
    let sep = vec!["---"; col_count].join(" | ");
    lines.push(format!("| {sep} |"));

    for (cells, _) in table.rows.iter().skip(1) {
        lines.push(pad_row(cells));
    }

    let excerpt = first_cells.join(" | ");
    Some((lines.join("\n"), excerpt))
}

fn is_safe_markdown_href(href: &str) -> bool {
    if href.is_empty() || href.starts_with('#') {
        return false;
    }
    let lower = href.to_ascii_lowercase();
    !(lower.starts_with("javascript:")
        || lower.starts_with("data:")
        || lower.starts_with("vbscript:"))
}

fn normalize_whitespace(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut prev_ws = true;
    for ch in s.chars() {
        if ch.is_whitespace() {
            if !prev_ws {
                out.push(' ');
                prev_ws = true;
            }
        } else {
            out.push(ch);
            prev_ws = false;
        }
    }
    if out.ends_with(' ') {
        out.pop();
    }
    out
}

fn clean_inline_markdown(s: &str) -> String {
    let mut lines = Vec::new();
    for raw_line in s.split('\n') {
        let cleaned = normalize_whitespace(raw_line)
            .replace("****", "")
            .replace("``", "");
        let trimmed = cleaned.trim();
        if !trimmed.is_empty() {
            lines.push(trimmed.to_string());
        }
    }
    lines.join("\n")
}

fn make_excerpt(source: &str, max_chars: usize) -> String {
    let norm = normalize_whitespace(source);
    let mut chars = norm.chars();
    let excerpt: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{excerpt}…")
    } else {
        excerpt
    }
}
