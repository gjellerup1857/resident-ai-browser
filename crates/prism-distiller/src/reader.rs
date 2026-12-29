//! Semantic Reader Markdown distiller (`ReaderDistiller`).
//!
//! Converts raw HTML into clean, low-token Markdown in a single streaming pass
//! by skipping noise subtrees (`<script>`, `<style>`, `<noscript>`, `<svg>`,
//! `<template>`, `<iframe>`, `<nav>`, `<aside>`, `<footer>`, and hidden/ad
//! containers) via zero-allocation depth counting while preserving semantic
//! structure (headings, paragraphs, lists, blockquotes, links, code blocks,
//! and tables) and optional `[來源 N]` citation anchors.

use std::borrow::Cow;

use serde::{Deserialize, Serialize};

use crate::error::{clamp_max_tokens, DEFAULT_MAX_TOKENS};
use crate::tokens::{estimate_tokens, truncate_to_tokens};

/// Hard ceiling (4 MiB) on raw HTML bytes consumed by [`ReaderDistiller`].
///
/// Inputs exceeding this limit are safely truncated on a valid UTF-8 character
/// boundary before parsing to prevent OOM and unbounded CPU usage.
pub const MAX_READER_INPUT_BYTES: usize = 4 * 1024 * 1024;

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
    /// Whether `markdown` was truncated to fit `max_tokens` or `MAX_READER_INPUT_BYTES`.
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
        let (bounded_html, input_truncated) = truncate_utf8_bytes(html, MAX_READER_INPUT_BYTES);
        let mut raw_estimated_tokens = estimate_tokens(bounded_html);
        if input_truncated {
            let skipped_bytes = html.len().saturating_sub(bounded_html.len());
            let approx_skipped = u32::try_from(skipped_bytes / 4).unwrap_or(u32::MAX);
            raw_estimated_tokens = raw_estimated_tokens.saturating_add(approx_skipped);
        }
        let effective_max_tokens = clamp_max_tokens(options.max_tokens);

        let mut builder = MarkdownBuilder::new(options.include_source_anchors);
        stream_html_into_builder(bounded_html, &mut builder);
        let (title, raw_markdown, mut citations) = builder.finish(options.fallback_title_heading);

        let (markdown, estimated_tokens, token_truncated) =
            truncate_to_tokens(&raw_markdown, effective_max_tokens);

        // Keep only citations whose anchors survived truncation so metadata stays consistent.
        if token_truncated && !citations.is_empty() {
            citations.retain(|c| markdown.contains(&c.anchor));
        }

        ReaderOutput {
            title,
            markdown,
            estimated_tokens,
            raw_estimated_tokens,
            truncated: token_truncated || input_truncated,
            citations,
        }
    }
}

/// Truncates `input` to at most `max_bytes` bytes on a valid UTF-8 character boundary.
/// Returns `(slice, was_truncated)`.
fn truncate_utf8_bytes(input: &str, max_bytes: usize) -> (&str, bool) {
    if input.len() <= max_bytes {
        return (input, false);
    }
    let mut end = max_bytes;
    while end > 0 && !input.is_char_boundary(end) {
        end -= 1;
    }
    (&input[..end], true)
}

// ============================================================================
// Single-pass zero-dependency streaming HTML scanner with depth-counted noise skip
// ============================================================================

const VOID_ELEMENTS: &[&str] = &[
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source",
    "track", "wbr",
];

/// Elements whose interior must be skipped verbatim via depth counting until the matching closing tag.
const RAW_SKIP_ELEMENTS: &[&str] = &["script", "style", "noscript", "svg", "template", "iframe"];

/// Structural noise containers skipped along with their entire subtree in a single pass.
const NOISE_CONTAINER_ELEMENTS: &[&str] = &["nav", "aside", "footer"];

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

/// Compound substrings (all lowercase ASCII containing `-`) indicating ad or chrome containers.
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

#[inline]
fn is_void_element(name_lower: &str) -> bool {
    VOID_ELEMENTS.contains(&name_lower)
}

#[inline]
fn is_void_element_icase(name: &str) -> bool {
    VOID_ELEMENTS.iter().any(|v| name.eq_ignore_ascii_case(v))
}

#[inline]
fn is_raw_skip_element(name_lower: &str) -> bool {
    RAW_SKIP_ELEMENTS.contains(&name_lower)
}

#[inline]
fn is_raw_skip_element_icase(name: &str) -> bool {
    RAW_SKIP_ELEMENTS
        .iter()
        .any(|v| name.eq_ignore_ascii_case(v))
}

#[inline]
fn is_structural_noise_element(name_lower: &str) -> bool {
    NOISE_CONTAINER_ELEMENTS.contains(&name_lower)
}

/// Stack-allocated lowercase ASCII tag name buffer avoiding heap allocations for standard HTML tags.
struct StackTagName {
    buf: [u8; 32],
    len: usize,
}

impl StackTagName {
    #[inline]
    fn from_ascii(raw: &str) -> Option<Self> {
        let bytes = raw.as_bytes();
        if bytes.is_empty() || bytes.len() > 32 || !bytes.is_ascii() {
            return None;
        }
        let mut buf = [0u8; 32];
        for (dst, &src) in buf.iter_mut().zip(bytes.iter()) {
            *dst = src.to_ascii_lowercase();
        }
        Some(Self {
            buf,
            len: bytes.len(),
        })
    }

    #[inline]
    fn as_str(&self) -> &str {
        // SAFETY: `from_ascii` validates every byte is ASCII (hence valid UTF-8).
        std::str::from_utf8(&self.buf[..self.len]).unwrap_or("")
    }
}

/// Extracts `(raw_tag_name, remaining_attrs, self_closing)` from the interior of `<...>`.
#[inline]
fn split_start_tag_header(raw: &str) -> (&str, &str, bool) {
    let trimmed = raw.trim();
    let self_closing = trimmed.ends_with('/');
    let content = if self_closing {
        trimmed[..trimmed.len() - 1].trim_end()
    } else {
        trimmed
    };

    let bytes = content.as_bytes();
    let mut name_end = 0usize;
    while name_end < bytes.len()
        && !bytes[name_end].is_ascii_whitespace()
        && bytes[name_end] != b'/'
    {
        name_end += 1;
    }

    (&content[..name_end], &content[name_end..], self_closing)
}

/// Single-pass streaming HTML parser that drives [`MarkdownBuilder`] directly without
/// materializing an intermediate `Vec<HtmlToken>` and skips noise subtrees in `O(1)` space.
fn stream_html_into_builder(input: &str, builder: &mut MarkdownBuilder) {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut pos = 0usize;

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
                    if builder.should_emit_text() {
                        builder.on_text(&input[pos + 9..pos + 9 + end]);
                    }
                    pos = pos + 9 + end + 3;
                } else {
                    break;
                }
                continue;
            }
            // DOCTYPE or processing instruction: <! ... > or <? ... >
            if pos + 1 < len && (bytes[pos + 1] == b'!' || bytes[pos + 1] == b'?') {
                if let Some(end) = bytes[pos + 2..].iter().position(|&b| b == b'>') {
                    pos = pos + 2 + end + 1;
                } else {
                    break;
                }
                continue;
            }

            // Closing tag: </name ...>
            if pos + 1 < len && bytes[pos + 1] == b'/' {
                let tag_end = find_tag_end(input, pos + 2);
                if tag_end == len {
                    // Truncated incomplete closing tag at EOF.
                    break;
                }
                let inner = input[pos + 2..tag_end].trim();
                let raw_name = inner
                    .split(|c: char| c.is_ascii_whitespace() || c == '/')
                    .next()
                    .unwrap_or("");
                if let Some(lower_tag) = StackTagName::from_ascii(raw_name) {
                    builder.on_end_tag(lower_tag.as_str());
                } else if !raw_name.is_empty() {
                    let owned = raw_name.to_ascii_lowercase();
                    builder.on_end_tag(&owned);
                }
                pos = tag_end + 1;
                continue;
            }

            // Opening tag: must start with ASCII letter after `<`
            if pos + 1 < len && bytes[pos + 1].is_ascii_alphabetic() {
                let tag_end = find_tag_end(input, pos + 1);
                if tag_end == len {
                    // Truncated incomplete opening tag at EOF: stop cleanly without emitting garbage.
                    break;
                }
                let raw_tag = &input[pos + 1..tag_end];
                let (raw_name, raw_attrs, self_closing) = split_start_tag_header(raw_tag);
                let after_tag = tag_end + 1;

                if raw_name.is_empty() {
                    pos = after_tag;
                    continue;
                }

                let stack_name = StackTagName::from_ascii(raw_name);
                let owned_fallback;
                let tag_lower: &str = match &stack_name {
                    Some(st) => st.as_str(),
                    None => {
                        owned_fallback = raw_name.to_ascii_lowercase();
                        &owned_fallback
                    }
                };

                let effective_self_closing = self_closing || is_void_element(tag_lower);

                // 1. Raw noise elements (`<script>`, `<style>`, `<noscript>`, `<svg>`, `<template>`, `<iframe>`):
                // skip immediately via depth counting even inside `<head>`.
                if is_raw_skip_element(tag_lower) {
                    pos = if effective_self_closing {
                        after_tag
                    } else {
                        skip_raw_subtree(input, after_tag, tag_lower)
                    };
                    continue;
                }

                // 2. Track `<title>` and `<head>` without parsing unneeded head metadata attributes.
                if tag_lower == "title" {
                    if !effective_self_closing {
                        builder.in_title = true;
                        builder.title_buf.clear();
                    }
                    pos = after_tag;
                    continue;
                }
                if tag_lower == "head" {
                    if !effective_self_closing {
                        builder.in_head = true;
                    }
                    pos = after_tag;
                    continue;
                }
                if builder.in_head || builder.in_title {
                    pos = after_tag;
                    continue;
                }

                // 3. Structural noise containers (`<nav>`, `<aside>`, `<footer>`):
                // skip entire subtree via depth counting without parsing inner tags or attributes.
                if is_structural_noise_element(tag_lower) {
                    pos = if effective_self_closing {
                        after_tag
                    } else {
                        skip_element_subtree(input, after_tag, tag_lower)
                    };
                    continue;
                }

                // 4. Scan only security/noise/semantic attributes on demand (zero-alloc common path).
                let need_href = tag_lower == "a";
                let need_code_class = builder.in_pre && tag_lower == "code";
                let scanned = scan_start_tag_attrs(raw_attrs, need_href, need_code_class);

                let is_banner_header = tag_lower == "header"
                    && builder.article_depth == 0
                    && scanned.role_is_banner_or_nav;

                if scanned.is_noise || is_banner_header {
                    pos = if effective_self_closing {
                        after_tag
                    } else {
                        skip_element_subtree(input, after_tag, raw_name)
                    };
                    continue;
                }

                builder.on_start_tag(tag_lower, &scanned, effective_self_closing);
                pos = after_tag;
                continue;
            }

            // Lone `<` not starting a tag: treat as literal text.
            if builder.should_emit_text() {
                builder.on_text("<");
            }
            pos += 1;
        } else {
            let next_lt = bytes[pos..]
                .iter()
                .position(|&b| b == b'<')
                .map(|rel| pos + rel)
                .unwrap_or(len);
            if next_lt > pos && builder.should_emit_text() {
                let decoded = decode_html_entities(&input[pos..next_lt]);
                builder.on_text(decoded.as_ref());
            }
            pos = next_lt;
        }
    }

    builder.flush_paragraph();
    builder.flush_list_block();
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

/// Skips raw/opaque noise element contents (`<script>`, `<style>`, `<noscript>`, `<svg>`,
/// `<template>`, `<iframe>`) in a single byte scan with nesting depth counting until the
/// matching `</tag_name>`.
fn skip_raw_subtree(input: &str, start: usize, tag_name: &str) -> usize {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut pos = start;
    let mut depth = 1usize;
    let tag_bytes = tag_name.as_bytes();
    let tag_len = tag_bytes.len();

    while pos < len {
        let Some(rel) = bytes[pos..].iter().position(|&b| b == b'<') else {
            return len;
        };
        pos += rel;

        // Check closing tag `</tag_name...>`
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
                depth -= 1;
                pos = (end + 1).min(len);
                if depth == 0 {
                    return pos;
                }
                continue;
            }
        }

        // Handle nested same-name opening tags (e.g., nested `<script>`, `<style>`, `<svg>`,
        // `<noscript>`, `<template>`, `<iframe>`).
        // For `<script>` and `<style>`, ignore quoted string literals such as
        // `document.write('<script src="..."><\/script>')` or CSS `content: "<style>"`
        // where the opening tag is immediately preceded by a quote delimiter.
        if pos + 1 + tag_len <= len
            && bytes[pos + 1..pos + 1 + tag_len].eq_ignore_ascii_case(tag_bytes)
        {
            let after = pos + 1 + tag_len;
            if after < len
                && (bytes[after] == b'>'
                    || bytes[after].is_ascii_whitespace()
                    || bytes[after] == b'/')
            {
                let is_quoted_script_or_style_literal = (tag_name.eq_ignore_ascii_case("script")
                    || tag_name.eq_ignore_ascii_case("style"))
                    && preceded_by_quote(bytes, start, pos);
                let end = find_tag_end(input, after);
                if !is_quoted_script_or_style_literal
                    && end < len
                    && !input[pos + 1..end].trim_end().ends_with('/')
                {
                    depth += 1;
                }
                pos = (end + 1).min(len);
                continue;
            }
        }

        pos += 1;
    }

    len
}

/// Returns `true` if the nearest non-whitespace byte before `pos` (back to `lower_bound`)
/// is a string quote delimiter (`"`, `'`, or `` ` ``).
#[inline]
fn preceded_by_quote(bytes: &[u8], lower_bound: usize, pos: usize) -> bool {
    let mut i = pos;
    while i > lower_bound {
        i -= 1;
        let b = bytes[i];
        if !b.is_ascii_whitespace() {
            return matches!(b, b'"' | b'\'' | b'`');
        }
    }
    false
}

/// Skips an entire structural/ad/hidden noise element subtree (`<nav>`, `<footer>`, `<aside>`,
/// `<div class="ad-container">`, etc.) in a single pass with zero heap allocations.
///
/// Tracks nesting depth of `target_tag`, while skipping HTML comments, CDATA, and nested raw
/// noise elements (`<script>`, `<style>`, `<svg>`, etc.) so embedded closing tags inside
/// scripts/comments cannot terminate the skip prematurely.
fn skip_element_subtree(input: &str, start: usize, target_tag: &str) -> usize {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut pos = start;
    let mut depth = 1usize;

    while pos < len {
        let Some(rel) = bytes[pos..].iter().position(|&b| b == b'<') else {
            return len;
        };
        pos += rel;

        // Skip HTML comments inside noise subtrees.
        if input[pos..].starts_with("<!--") {
            if let Some(end) = input[pos + 4..].find("-->") {
                pos = pos + 4 + end + 3;
                continue;
            }
            return len;
        }
        // Skip CDATA inside noise subtrees.
        if input[pos..].starts_with("<![CDATA[") {
            if let Some(end) = input[pos + 9..].find("]]>") {
                pos = pos + 9 + end + 3;
                continue;
            }
            return len;
        }
        // Skip DOCTYPE / processing instruction.
        if pos + 1 < len && (bytes[pos + 1] == b'!' || bytes[pos + 1] == b'?') {
            if let Some(end) = bytes[pos + 2..].iter().position(|&b| b == b'>') {
                pos = pos + 2 + end + 1;
                continue;
            }
            return len;
        }

        // Closing tag: </name ...>
        if pos + 1 < len && bytes[pos + 1] == b'/' {
            let tag_end = find_tag_end(input, pos + 2);
            let inner = input[pos + 2..tag_end].trim();
            let close_name = inner
                .split(|c: char| c.is_ascii_whitespace() || c == '/')
                .next()
                .unwrap_or("");
            pos = (tag_end + 1).min(len);
            if close_name.eq_ignore_ascii_case(target_tag) {
                depth -= 1;
                if depth == 0 {
                    return pos;
                }
            }
            continue;
        }

        // Opening tag: <name ...>
        if pos + 1 < len && bytes[pos + 1].is_ascii_alphabetic() {
            let tag_end = find_tag_end(input, pos + 1);
            let raw_tag = &input[pos + 1..tag_end];
            let (open_name, _, self_closing) = split_start_tag_header(raw_tag);
            let after_tag = (tag_end + 1).min(len);

            if is_raw_skip_element_icase(open_name) {
                pos = if self_closing || tag_end == len {
                    after_tag
                } else {
                    skip_raw_subtree(input, after_tag, open_name)
                };
                continue;
            }

            if open_name.eq_ignore_ascii_case(target_tag)
                && !self_closing
                && !is_void_element_icase(open_name)
                && tag_end < len
            {
                depth += 1;
            }
            pos = after_tag;
            continue;
        }

        pos += 1;
    }

    len
}

/// Minimal semantic/noise attributes extracted in a single pass over a start tag's raw attribute slice.
#[derive(Default)]
struct ScannedTagAttrs<'a> {
    is_noise: bool,
    role_is_banner_or_nav: bool,
    href: Option<Cow<'a, str>>,
    code_class: Option<Cow<'a, str>>,
}

/// Scans start-tag attributes directly from `raw_attrs` without building a `Vec<(String, String)>`.
fn scan_start_tag_attrs<'a>(
    raw_attrs: &'a str,
    capture_href: bool,
    capture_code_class: bool,
) -> ScannedTagAttrs<'a> {
    let mut out = ScannedTagAttrs::default();
    let bytes = raw_attrs.as_bytes();
    let len = bytes.len();
    let mut pos = 0usize;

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
        let key = &raw_attrs[key_start..pos];

        while pos < len && bytes[pos].is_ascii_whitespace() {
            pos += 1;
        }

        let raw_val: &'a str = if pos < len && bytes[pos] == b'=' {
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
                let val = &raw_attrs[val_start..pos];
                if pos < len {
                    pos += 1;
                }
                val
            } else {
                let val_start = pos;
                while pos < len && !bytes[pos].is_ascii_whitespace() {
                    pos += 1;
                }
                &raw_attrs[val_start..pos]
            }
        } else {
            ""
        };

        if key.is_empty() {
            continue;
        }

        if key.eq_ignore_ascii_case("hidden")
            || key.eq_ignore_ascii_case("data-ad")
            || key.eq_ignore_ascii_case("data-ad-slot")
            || key.eq_ignore_ascii_case("data-ad-client")
            || key.eq_ignore_ascii_case("data-ad-unit")
            || key.eq_ignore_ascii_case("data-sponsored")
        {
            out.is_noise = true;
            return out;
        }

        if key.eq_ignore_ascii_case("aria-hidden") {
            let val = decode_html_entities(raw_val);
            if val.eq_ignore_ascii_case("true") {
                out.is_noise = true;
                return out;
            }
            continue;
        }

        if key.eq_ignore_ascii_case("role") {
            let val = decode_html_entities(raw_val);
            let r = val.as_ref();
            if r.eq_ignore_ascii_case("navigation")
                || r.eq_ignore_ascii_case("complementary")
                || r.eq_ignore_ascii_case("contentinfo")
                || r.eq_ignore_ascii_case("search")
            {
                out.is_noise = true;
                return out;
            }
            if r.eq_ignore_ascii_case("banner") {
                out.role_is_banner_or_nav = true;
            }
            continue;
        }

        if key.eq_ignore_ascii_case("style") {
            let val = decode_html_entities(raw_val);
            if style_is_hidden(val.as_ref()) {
                out.is_noise = true;
                return out;
            }
            continue;
        }

        if key.eq_ignore_ascii_case("class") {
            let val = decode_html_entities(raw_val);
            if matches_noise_identifier(val.as_ref()) {
                out.is_noise = true;
                return out;
            }
            if capture_code_class && out.code_class.is_none() {
                out.code_class = Some(val);
            }
            continue;
        }

        if key.eq_ignore_ascii_case("id")
            || key.eq_ignore_ascii_case("data-testid")
            || key.eq_ignore_ascii_case("data-component")
        {
            let val = decode_html_entities(raw_val);
            if matches_noise_identifier(val.as_ref()) {
                out.is_noise = true;
                return out;
            }
            continue;
        }

        if capture_href && key.eq_ignore_ascii_case("href") && out.href.is_none() {
            out.href = Some(decode_html_entities(raw_val));
        }
    }

    out
}

/// Zero-allocation HTML entity decoder returning `Cow::Borrowed` whenever no `&` is present.
fn decode_html_entities(s: &str) -> Cow<'_, str> {
    if !s.as_bytes().contains(&b'&') {
        return Cow::Borrowed(s);
    }

    let mut out = String::with_capacity(s.len());
    let bytes = s.as_bytes();
    let len = bytes.len();
    let mut i = 0usize;

    while i < len {
        if bytes[i] == b'&' {
            if let Some(semi_rel) = bytes[i + 1..].iter().position(|&b| b == b';') {
                if semi_rel <= 12 {
                    let entity = &s[i + 1..i + 1 + semi_rel];
                    if push_decoded_entity(entity, &mut out) {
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

    Cow::Owned(out)
}

fn push_decoded_entity(entity: &str, out: &mut String) -> bool {
    if let Some(hex) = entity
        .strip_prefix("#x")
        .or_else(|| entity.strip_prefix("#X"))
    {
        if let Some(ch) = u32::from_str_radix(hex, 16).ok().and_then(char::from_u32) {
            out.push(ch);
            return true;
        }
        return false;
    }
    if let Some(dec) = entity.strip_prefix('#') {
        if let Some(ch) = dec.parse::<u32>().ok().and_then(char::from_u32) {
            out.push(ch);
            return true;
        }
        return false;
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
        _ => return false,
    };
    out.push_str(mapped);
    true
}

// ============================================================================
// Zero-allocation noise & hidden style matchers
// ============================================================================

#[inline]
fn contains_ascii_icase(haystack: &str, needle_lower_ascii: &str) -> bool {
    let h = haystack.as_bytes();
    let n = needle_lower_ascii.as_bytes();
    if n.is_empty() || h.len() < n.len() {
        return false;
    }
    h.windows(n.len()).any(|w| w.eq_ignore_ascii_case(n))
}

/// Checks whether `style` contains `needle_lower_ascii` once whitespace is ignored (case-insensitively),
/// without allocating an intermediate compacted `String`.
fn contains_compact_ascii_icase(style: &str, needle_lower_ascii: &[u8]) -> bool {
    if needle_lower_ascii.is_empty() {
        return true;
    }
    let first = needle_lower_ascii[0];
    let mut iter = style.chars();
    while let Some(ch) = iter.next() {
        if ch.is_whitespace() {
            continue;
        }
        if ch.is_ascii() && (ch as u8).to_ascii_lowercase() == first {
            let mut probe = iter.clone();
            let mut matched = true;
            for &expected in &needle_lower_ascii[1..] {
                let next_non_ws = probe.find(|c| !c.is_whitespace());
                match next_non_ws {
                    Some(c) if c.is_ascii() && (c as u8).to_ascii_lowercase() == expected => {}
                    _ => {
                        matched = false;
                        break;
                    }
                }
            }
            if matched {
                return true;
            }
        }
    }
    false
}

#[inline]
fn style_is_hidden(style: &str) -> bool {
    contains_compact_ascii_icase(style, b"display:none")
        || contains_compact_ascii_icase(style, b"visibility:hidden")
}

fn matches_noise_identifier(raw: &str) -> bool {
    if raw.as_bytes().contains(&b'-') {
        for marker in NOISE_COMPOUND_MARKERS {
            if contains_ascii_icase(raw, marker) {
                return true;
            }
        }
    }
    for word in raw.split(|c: char| c.is_ascii_whitespace() || c == '-' || c == '_') {
        if !word.is_empty()
            && NOISE_CLASS_ID_TOKENS
                .iter()
                .any(|tok| word.eq_ignore_ascii_case(tok))
        {
            return true;
        }
    }
    false
}

// ============================================================================
// Semantic Markdown builder with `[來源 N]` anchors
// ============================================================================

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

    #[inline]
    fn should_emit_text(&self) -> bool {
        !self.in_head || self.in_title
    }

    fn on_start_tag(&mut self, name: &str, attrs: &ScannedTagAttrs<'_>, self_closing: bool) {
        if matches!(name, "article" | "main") && !self_closing {
            self.article_depth += 1;
        }

        // Inside `<pre>`, capture language class from `<code>` if present.
        if self.in_pre {
            if name == "code" {
                if let Some(cls) = attrs.code_class.as_deref() {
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
                let href = attrs.href.as_deref().unwrap_or("").trim().to_string();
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
    let bytes = href.as_bytes();
    !(bytes
        .get(..11)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"javascript:"))
        || bytes
            .get(..5)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"data:"))
        || bytes
            .get(..9)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"vbscript:")))
}

fn normalize_whitespace(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    push_normalized_whitespace(s, &mut out);
    out
}

fn push_normalized_whitespace(s: &str, out: &mut String) {
    let start_len = out.len();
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
    if out.len() > start_len && out.ends_with(' ') {
        out.pop();
    }
}

fn clean_inline_markdown(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut line_buf = String::new();

    for raw_line in s.split('\n') {
        line_buf.clear();
        push_normalized_whitespace(raw_line, &mut line_buf);

        if line_buf.is_empty() {
            continue;
        }

        let cleaned: Cow<'_, str> = if line_buf.contains("****") || line_buf.contains("``") {
            let mut filtered = String::with_capacity(line_buf.len());
            let bytes = line_buf.as_bytes();
            let mut i = 0usize;
            while i < bytes.len() {
                if bytes[i..].starts_with(b"****") {
                    i += 4;
                } else if bytes[i..].starts_with(b"``") {
                    i += 2;
                } else {
                    let ch = line_buf[i..].chars().next().unwrap();
                    filtered.push(ch);
                    i += ch.len_utf8();
                }
            }
            Cow::Owned(filtered)
        } else {
            Cow::Borrowed(line_buf.as_str())
        };

        let trimmed = cleaned.trim();
        if !trimmed.is_empty() {
            if !out.is_empty() {
                out.push('\n');
            }
            out.push_str(trimmed);
        }
    }

    out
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn truncate_utf8_bytes_never_splits_multibyte_chars() {
        // 3-byte CJK char ("臺" = 3 bytes) + 4-byte emoji ("🚀" = 4 bytes)
        let sample = "A臺🚀B"; // bytes: [0]=A, [1..4]=臺, [4..8]=🚀, [8]=B (total 9)
        assert_eq!(truncate_utf8_bytes(sample, 9), (sample, false));
        assert_eq!(truncate_utf8_bytes(sample, 8), ("A臺🚀", true));
        assert_eq!(truncate_utf8_bytes(sample, 7), ("A臺", true));
        assert_eq!(truncate_utf8_bytes(sample, 5), ("A臺", true));
        assert_eq!(truncate_utf8_bytes(sample, 4), ("A臺", true));
        assert_eq!(truncate_utf8_bytes(sample, 3), ("A", true));
        assert_eq!(truncate_utf8_bytes(sample, 2), ("A", true));
        assert_eq!(truncate_utf8_bytes(sample, 1), ("A", true));
        assert_eq!(truncate_utf8_bytes(sample, 0), ("", true));
    }

    #[test]
    fn oversized_input_truncates_safely_at_utf8_char_boundary_without_panic() {
        // Craft a > 4 MiB HTML document where MAX_READER_INPUT_BYTES lands mid-character
        // inside a 3-byte Traditional Chinese character and a 4-byte emoji.
        let prefix = "<!DOCTYPE html><html><head><title>超大繁體中文頁面測試</title></head><body><h1>主標題</h1><p>開頭精華內容必須保留，並且不能遺失語意。</p><p>";
        let filler_unit = "繁體中文🚀測試內容"; // 4*3 + 4 + 4*3 = 28 bytes
        let mut html = String::with_capacity(MAX_READER_INPUT_BYTES + 4096);
        html.push_str(prefix);

        // Align so byte offset MAX_READER_INPUT_BYTES falls strictly inside a multi-byte char.
        while html.len() + filler_unit.len() < MAX_READER_INPUT_BYTES - 1 {
            html.push_str(filler_unit);
        }
        // Push one more multi-byte char directly straddling MAX_READER_INPUT_BYTES.
        while html.len() <= MAX_READER_INPUT_BYTES {
            html.push('臺');
        }
        // Append trailing content well past the 4 MiB cap.
        html.push_str("</p><p>TAIL_PAST_4MIB_MUST_NOT_APPEAR</p></body></html>");
        assert!(html.len() > MAX_READER_INPUT_BYTES);
        assert!(
            !html.is_char_boundary(MAX_READER_INPUT_BYTES),
            "test fixture must straddle a UTF-8 char boundary at MAX_READER_INPUT_BYTES"
        );

        let distiller = ReaderDistiller::new();
        let out = distiller.distill(&html, 512);

        assert!(out.truncated, "oversized input must be flagged truncated");
        assert!(out.estimated_tokens <= 512);
        assert_eq!(out.title.as_deref(), Some("超大繁體中文頁面測試"));
        assert!(out.markdown.contains("# 主標題"));
        assert!(out
            .markdown
            .contains("開頭精華內容必須保留，並且不能遺失語意。"));
        assert!(!out.markdown.contains("TAIL_PAST_4MIB_MUST_NOT_APPEAR"));
    }

    #[test]
    fn oversized_noise_heavy_input_sets_truncated_and_keeps_clean_markdown() {
        // > 4 MiB dominated by `<script>`, `<svg>`, and `<nav>` noise, with a short real article.
        let mut html = String::with_capacity(MAX_READER_INPUT_BYTES + 128 * 1024);
        html.push_str("<html><head><title>效能與記憶體上限測試</title></head><body>");
        html.push_str("<article><h1>核心正文</h1><p>這是一段簡短的繁體中文重點。</p></article>");

        let noise_chunk = "<script>var payload = 'SCRIPT_NOISE_XYZ_1234567890';</script>\
                           <svg><svg><path d='M0 0 L99 99'/></svg><text>SVG_NOISE_XYZ</text></svg>\
                           <nav><a href='/x'>NAV_NOISE_XYZ</a></nav>";
        while html.len() < MAX_READER_INPUT_BYTES + 64 * 1024 {
            html.push_str(noise_chunk);
        }
        html.push_str("</body></html>");

        let distiller = ReaderDistiller::new();
        let out = distiller.distill(&html, 2048);

        assert!(
            out.truncated,
            "input exceeding MAX_READER_INPUT_BYTES must report truncated=true even when distilled body is small"
        );
        assert!(out.markdown.contains("# 核心正文"));
        assert!(out.markdown.contains("這是一段簡短的繁體中文重點。"));
        assert!(!out.markdown.contains("SCRIPT_NOISE_XYZ"));
        assert!(!out.markdown.contains("SVG_NOISE_XYZ"));
        assert!(!out.markdown.contains("NAV_NOISE_XYZ"));
    }

    #[test]
    fn nested_raw_and_structural_noise_subtrees_are_completely_skipped() {
        let html = r#"<!DOCTYPE html>
<html>
<head>
  <title>多層巢狀雜訊過濾驗證</title>
  <STYLE>
    .outer { color: red; }
    <style>.inner { display: block; }</style>
    .after-inner-style { content: "STYLE_NESTED_LEAK"; }
  </STYLE>
  <SCRIPT type="text/javascript">
    var a = 1;
    <script>
      var b = 2;
      <script>var c = "DEEP_SCRIPT_LEAK";</script>
      var mid = "MID_SCRIPT_LEAK";
    </script>
    var tail = "OUTER_SCRIPT_LEAK";
  </SCRIPT>
</head>
<body>
  <NAV>
    <nav class="sub-nav"><a href="/a">INNER_NAV_LEAK</a></nav>
    <script>var sneaky = "</nav>NAV_SCRIPT_ESCAPE_LEAK";</script>
    <a href="/b">OUTER_NAV_LEAK</a>
  </NAV>

  <svg width="32" height="32">
    <svg/>
    <g>
      <svg><text>SVG_LEVEL_2_LEAK</text><svg><text>SVG_LEVEL_3_LEAK</text></svg></svg>
    </g>
    <text>SVG_OUTER_LEAK</text>
  </svg>

  <noscript>
    <div>
      <noscript><p>NOSCRIPT_INNER_LEAK</p></noscript>
      <p>NOSCRIPT_OUTER_LEAK</p>
    </div>
  </noscript>

  <template>
    <template><p>TEMPLATE_INNER_LEAK</p></template>
    <p>TEMPLATE_OUTER_LEAK</p>
  </template>

  <iframe>
    <iframe>IFRAME_INNER_LEAK</iframe>
    IFRAME_OUTER_LEAK
  </iframe>

  <svg /><iframe src="https://ads.invalid" /><nav />

  <main>
    <article>
      <h1>文章正常標題</h1>
      <p>這是 <strong>繁體中文</strong> 與 <a href="https://docs.projectprism.app/guide">正常內文連結</a>，搭配公式 <code>a &lt; b &amp;&amp; c &gt; d</code>。</p>
      <div class="ad-container">
        <div class="inner"><p>AD_NESTED_DIV_LEAK</p></div>
        <p>AD_OUTER_DIV_LEAK</p>
      </div>
      <div style="color: red; DISPLAY : NONE !important;">
        <div><p>HIDDEN_STYLE_LEAK</p></div>
      </div>
    </article>
    <aside>
      <aside><p>ASIDE_INNER_LEAK</p></aside>
      <p>ASIDE_OUTER_LEAK</p>
    </aside>
  </main>

  <footer>
    <footer><p>FOOTER_INNER_LEAK</p></footer>
    <p>FOOTER_OUTER_LEAK</p>
  </footer>
  <script>var unclosed_script_at_eof = "UNCLOSED_SCRIPT_LEAK";"#;

        let distiller = ReaderDistiller::new();
        let out = distiller.distill(html, 2048);

        assert_eq!(out.title.as_deref(), Some("多層巢狀雜訊過濾驗證"));
        assert!(!out.truncated);

        for leak in [
            "STYLE_NESTED_LEAK",
            "DEEP_SCRIPT_LEAK",
            "MID_SCRIPT_LEAK",
            "OUTER_SCRIPT_LEAK",
            "INNER_NAV_LEAK",
            "NAV_SCRIPT_ESCAPE_LEAK",
            "OUTER_NAV_LEAK",
            "SVG_LEVEL_2_LEAK",
            "SVG_LEVEL_3_LEAK",
            "SVG_OUTER_LEAK",
            "NOSCRIPT_INNER_LEAK",
            "NOSCRIPT_OUTER_LEAK",
            "TEMPLATE_INNER_LEAK",
            "TEMPLATE_OUTER_LEAK",
            "IFRAME_INNER_LEAK",
            "IFRAME_OUTER_LEAK",
            "AD_NESTED_DIV_LEAK",
            "AD_OUTER_DIV_LEAK",
            "HIDDEN_STYLE_LEAK",
            "ASIDE_INNER_LEAK",
            "ASIDE_OUTER_LEAK",
            "FOOTER_INNER_LEAK",
            "FOOTER_OUTER_LEAK",
            "UNCLOSED_SCRIPT_LEAK",
        ] {
            assert!(
                !out.markdown.contains(leak),
                "noise marker `{leak}` leaked into Markdown:\n{}",
                out.markdown
            );
        }

        assert!(out.markdown.contains("# 文章正常標題"));
        assert!(out.markdown.contains("**繁體中文**"));
        assert!(out
            .markdown
            .contains("[正常內文連結](https://docs.projectprism.app/guide)"));
        assert!(out.markdown.contains("`a < b && c > d`"));
        assert_eq!(out.citations.len(), 1);
        assert_eq!(out.citations[0].anchor, "[來源 1]");
    }

    #[test]
    fn noise_compound_markers_all_contain_hyphen_invariant() {
        for marker in NOISE_COMPOUND_MARKERS {
            assert!(
                marker.contains('-'),
                "NOISE_COMPOUND_MARKERS entry '{marker}' must contain '-' for fast-path guard"
            );
        }
    }

    #[test]
    fn quoted_script_literal_and_multibyte_utf8_href_do_not_swallow_article_or_panic() {
        let html = r#"<!DOCTYPE html>
<html>
<head>
  <script>document.write('<script src="https://cdn.example.com/analytics.js"><\/script>');</script>
  <style>.badge::before { content: "<style>"; }</style>
</head>
<body>
  <article>
    <h1>新聞正文標題</h1>
    <p>參考 <a href="臺灣/導覽/說明文件">中文相對路徑連結</a> 與 <a href="JavaScript:alert(1)">阻擋腳本</a>。</p>
  </article>
</body>
</html>"#;

        let distiller = ReaderDistiller::new();
        let out = distiller.distill(html, 2048);

        assert!(out.markdown.contains("# 新聞正文標題"));
        assert!(out
            .markdown
            .contains("[中文相對路徑連結](臺灣/導覽/說明文件)"));
        assert!(out.markdown.contains("阻擋腳本"));
        assert!(!out.markdown.contains("JavaScript:alert(1)"));
        assert!(!out.markdown.contains("analytics.js"));
    }
}
