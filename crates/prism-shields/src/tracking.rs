//! Zero-allocation fast-path tracking query parameter stripping.
//!
//! Removes known tracking parameters (`utm_*`, `fbclid`, `gclid`, `dclid`, `msclkid`,
//! `mc_cid`, `mc_eid`, `yclid`, `_hsenc`, `si`, `igshid`, etc.) while preserving
//! all non-tracking parameters, original encoding, and URL fragments.

use std::borrow::Cow;

use url::Url;

/// Exact lowercase parameter names that are always stripped when Shields is active.
const TRACKING_PARAM_NAMES: &[&str] = &[
    "fbclid",
    "gclid",
    "dclid",
    "gbraid",
    "wbraid",
    "msclkid",
    "mc_cid",
    "mc_eid",
    "yclid",
    "_hsenc",
    "_hsmi",
    "si",
    "igshid",
    "twclid",
    "ttclid",
    "li_fat_id",
    "mkt_tok",
    "oly_anon_id",
    "oly_enc_id",
    "vero_id",
    "s_cid",
];

/// Returns `true` if `key` is a known tracking query parameter (case-insensitive).
#[inline]
#[must_use]
pub fn is_tracking_param_key(key: &str) -> bool {
    // Prefix match: `utm_*` (e.g. utm_source, utm_medium, utm_campaign, utm_term, utm_content, utm_id).
    if key.len() > 4
        && key.as_bytes()[0].eq_ignore_ascii_case(&b'u')
        && key.as_bytes()[1].eq_ignore_ascii_case(&b't')
        && key.as_bytes()[2].eq_ignore_ascii_case(&b'm')
        && key.as_bytes()[3] == b'_'
    {
        return true;
    }

    TRACKING_PARAM_NAMES
        .iter()
        .any(|candidate| key.eq_ignore_ascii_case(candidate))
}

/// Strips known tracking query parameters from an HTTP(S) URL.
///
/// Returns:
/// - `None` when the URL is not HTTP(S), has no query string, or contains no tracking parameters
///   (zero heap allocation on the fast path).
/// - `Some(cleaned_url)` when at least one tracking parameter was removed.
#[must_use]
pub fn strip_tracking_params(request_url: &str) -> Option<String> {
    // Fast path 1: must contain '?' and be HTTP(S).
    let query_mark = request_url.find('?')?;
    if !has_http_scheme(request_url) {
        return None;
    }

    let after_q = &request_url[query_mark + 1..];
    let (raw_query, fragment) = match after_q.find('#') {
        Some(hash_idx) => (&after_q[..hash_idx], &after_q[hash_idx..]),
        None => (after_q, ""),
    };

    if raw_query.is_empty() {
        return None;
    }

    // Fast path 2: scan raw segments without allocating. Only enter rebuild path if a tracking
    // parameter (or percent-encoded key that may decode to one) is detected.
    let mut needs_rewrite = false;
    for segment in raw_query.split('&') {
        if segment.is_empty() {
            continue;
        }
        let raw_key = segment.split('=').next().unwrap_or("");
        if raw_key.as_bytes().contains(&b'%') {
            let decoded = percent_decode_key(raw_key);
            if is_tracking_param_key(decoded.as_ref()) {
                needs_rewrite = true;
                break;
            }
        } else if is_tracking_param_key(raw_key) {
            needs_rewrite = true;
            break;
        }
    }

    if !needs_rewrite {
        return None;
    }

    // Validate URL syntax before producing a redirect URL.
    if Url::parse(request_url).is_err() {
        return None;
    }

    let mut kept_segments: Vec<&str> = Vec::new();
    let mut removed_any = false;
    for segment in raw_query.split('&') {
        if segment.is_empty() {
            continue;
        }
        let raw_key = segment.split('=').next().unwrap_or("");
        let is_tracker = if raw_key.as_bytes().contains(&b'%') {
            let decoded = percent_decode_key(raw_key);
            is_tracking_param_key(decoded.as_ref())
        } else {
            is_tracking_param_key(raw_key)
        };

        if is_tracker {
            removed_any = true;
        } else {
            kept_segments.push(segment);
        }
    }

    if !removed_any {
        return None;
    }

    let base = &request_url[..query_mark];
    let mut cleaned = String::with_capacity(request_url.len());
    cleaned.push_str(base);
    if !kept_segments.is_empty() {
        cleaned.push('?');
        for (idx, seg) in kept_segments.iter().enumerate() {
            if idx > 0 {
                cleaned.push('&');
            }
            cleaned.push_str(seg);
        }
    }
    cleaned.push_str(fragment);

    if cleaned == request_url {
        None
    } else {
        Some(cleaned)
    }
}

#[inline]
fn has_http_scheme(url: &str) -> bool {
    let bytes = url.as_bytes();
    (bytes.len() >= 8 && bytes[..8].eq_ignore_ascii_case(b"https://"))
        || (bytes.len() >= 7 && bytes[..7].eq_ignore_ascii_case(b"http://"))
}

fn percent_decode_key(raw: &str) -> Cow<'_, str> {
    let bytes = raw.as_bytes();
    if !bytes.contains(&b'%') {
        return Cow::Borrowed(raw);
    }

    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }

    match String::from_utf8(out) {
        Ok(s) => Cow::Owned(s),
        Err(_) => Cow::Borrowed(raw),
    }
}

#[inline]
const fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strips_all_required_tracking_params_and_preserves_legitimate_ones() {
        let url = "https://example.com/article?id=42&utm_source=twitter&utm_medium=social&utm_campaign=launch&fbclid=IwAR123&gclid=Cj0KC&dclid=d1&msclkid=m1&mc_cid=c1&mc_eid=e1&yclid=y1&_hsenc=h1&si=share123&igshid=ig9&lang=zh-TW#comments";
        let cleaned = strip_tracking_params(url).expect("should strip tracking params");
        assert_eq!(
            cleaned,
            "https://example.com/article?id=42&lang=zh-TW#comments"
        );
    }

    #[test]
    fn removes_question_mark_when_all_params_are_trackers() {
        let url = "https://youtu.be/dQw4w9WgXcQ?si=abc123XYZ#t=10s";
        assert_eq!(
            strip_tracking_params(url).as_deref(),
            Some("https://youtu.be/dQw4w9WgXcQ#t=10s")
        );

        let no_frag = "https://example.com/page?fbclid=xyz987";
        assert_eq!(
            strip_tracking_params(no_frag).as_deref(),
            Some("https://example.com/page")
        );
    }

    #[test]
    fn returns_none_when_no_tracking_params_present() {
        assert_eq!(
            strip_tracking_params("https://example.com/search?q=rust&page=2"),
            None
        );
        assert_eq!(strip_tracking_params("https://example.com/no-query"), None);
        assert_eq!(strip_tracking_params("data:text/plain?utm_source=x"), None);
    }

    #[test]
    fn handles_case_insensitivity_and_percent_encoded_keys() {
        assert_eq!(
            strip_tracking_params("https://example.com/?UTM_TERM=ai&FBCLID=1&keep=yes").as_deref(),
            Some("https://example.com/?keep=yes")
        );
        assert_eq!(
            strip_tracking_params("https://example.com/?%75tm_source=mail&keep=1").as_deref(),
            Some("https://example.com/?keep=1")
        );
    }
}
