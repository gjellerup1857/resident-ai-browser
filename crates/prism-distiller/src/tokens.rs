//! Bilingual (Latin/Code + CJK) token estimator and boundary-safe truncation.

/// Returns `true` if `ch` belongs to CJK ideographs, Kana, Hangul, Bopomofo, or fullwidth CJK forms.
#[inline]
fn is_cjk_char(ch: char) -> bool {
    matches!(
        ch as u32,
        0x3000..=0x303F   // CJK Symbols and Punctuation
        | 0x3040..=0x309F // Hiragana
        | 0x30A0..=0x30FF // Katakana
        | 0x3100..=0x312F // Bopomofo
        | 0x3400..=0x4DBF // CJK Unified Ideographs Extension A
        | 0x4E00..=0x9FFF // CJK Unified Ideographs
        | 0xAC00..=0xD7AF // Hangul Syllables
        | 0xF900..=0xFAFF // CJK Compatibility Ideographs
        | 0xFF00..=0xFFEF // Halfwidth and Fullwidth Forms
        | 0x20000..=0x2EBEF // CJK Extensions B..F
    )
}

/// Estimates LLM token count for mixed English/code and CJK text in `O(n)` time with zero allocations.
///
/// Calibration heuristic:
/// - Short ASCII words (`<= 6` chars) count as 1 token; longer words scale at `ceil(len / 4)`.
/// - Numeric runs count at `ceil(len / 3)`.
/// - Each CJK character / fullwidth punctuation counts as 1 token.
/// - Non-whitespace ASCII punctuation counts as 1 token each (matching JSON/code tokenization).
/// - Other non-ASCII alphabetic words scale at `ceil(char_len / 3)`.
pub fn estimate_tokens(text: &str) -> u32 {
    if text.is_empty() {
        return 0;
    }

    let mut total: u64 = 0;
    let mut ascii_word_len: u64 = 0;
    let mut ascii_digit_len: u64 = 0;
    let mut other_word_len: u64 = 0;

    let flush = |total: &mut u64, word: &mut u64, digits: &mut u64, other: &mut u64| {
        if *word > 0 {
            *total += if *word <= 6 { 1 } else { (*word).div_ceil(4) };
            *word = 0;
        }
        if *digits > 0 {
            *total += (*digits).div_ceil(3);
            *digits = 0;
        }
        if *other > 0 {
            *total += (*other).div_ceil(3);
            *other = 0;
        }
    };

    for ch in text.chars() {
        if ch.is_ascii_alphabetic() || ch == '_' {
            if ascii_digit_len > 0 || other_word_len > 0 {
                flush(
                    &mut total,
                    &mut ascii_word_len,
                    &mut ascii_digit_len,
                    &mut other_word_len,
                );
            }
            ascii_word_len += 1;
        } else if ch.is_ascii_digit() {
            if ascii_word_len > 0 || other_word_len > 0 {
                flush(
                    &mut total,
                    &mut ascii_word_len,
                    &mut ascii_digit_len,
                    &mut other_word_len,
                );
            }
            ascii_digit_len += 1;
        } else if ch.is_whitespace() {
            flush(
                &mut total,
                &mut ascii_word_len,
                &mut ascii_digit_len,
                &mut other_word_len,
            );
        } else if is_cjk_char(ch) || ch.is_ascii_punctuation() {
            flush(
                &mut total,
                &mut ascii_word_len,
                &mut ascii_digit_len,
                &mut other_word_len,
            );
            total += 1;
        } else if ch.is_alphanumeric() {
            if ascii_word_len > 0 || ascii_digit_len > 0 {
                flush(
                    &mut total,
                    &mut ascii_word_len,
                    &mut ascii_digit_len,
                    &mut other_word_len,
                );
            }
            other_word_len += 1;
        } else {
            flush(
                &mut total,
                &mut ascii_word_len,
                &mut ascii_digit_len,
                &mut other_word_len,
            );
            total += 1;
        }
    }

    flush(
        &mut total,
        &mut ascii_word_len,
        &mut ascii_digit_len,
        &mut other_word_len,
    );

    u32::try_from(total).unwrap_or(u32::MAX)
}

/// Truncates `text` so that `estimate_tokens(&truncated) <= max_tokens`.
///
/// Prefers breaking on line boundaries, then whitespace boundaries, and finally UTF-8 char
/// boundaries for ultra-long unbroken lines. Returns `(result, estimated_tokens, was_truncated)`.
pub fn truncate_to_tokens(text: &str, max_tokens: u32) -> (String, u32, bool) {
    let initial_tokens = estimate_tokens(text);
    if initial_tokens <= max_tokens {
        return (text.to_string(), initial_tokens, false);
    }

    if max_tokens == 0 {
        return (String::new(), 0, true);
    }

    const MARKER: &str = "\n...[truncated]";
    let marker_tokens = estimate_tokens(MARKER);
    let use_marker = max_tokens > marker_tokens + 4;
    let body_budget = if use_marker {
        max_tokens - marker_tokens
    } else {
        max_tokens
    };

    // Pass 1: accumulate whole lines while staying within `body_budget`.
    let mut kept = String::new();
    let mut consumed_any_line = false;

    for line in text.lines() {
        let mut candidate = String::with_capacity(kept.len() + line.len() + 1);
        candidate.push_str(&kept);
        if consumed_any_line {
            candidate.push('\n');
        }
        candidate.push_str(line);

        if estimate_tokens(&candidate) <= body_budget {
            kept = candidate;
            consumed_any_line = true;
        } else {
            // If we still have room (or haven't included even one line), include a prefix of this line.
            if !consumed_any_line {
                let partial = truncate_single_line(line, body_budget);
                kept = partial;
            } else {
                let remaining = body_budget.saturating_sub(estimate_tokens(&kept));
                if remaining >= 8 {
                    let partial = truncate_single_line(line, remaining);
                    if !partial.is_empty() {
                        let mut with_partial =
                            String::with_capacity(kept.len() + partial.len() + 1);
                        with_partial.push_str(&kept);
                        with_partial.push('\n');
                        with_partial.push_str(&partial);
                        if estimate_tokens(&with_partial) <= body_budget {
                            kept = with_partial;
                        }
                    }
                }
            }
            break;
        }
    }

    while kept.ends_with('\n') || kept.ends_with(' ') {
        kept.pop();
    }

    if use_marker {
        if kept.is_empty() {
            kept.push_str("...[truncated]");
        } else {
            kept.push_str(MARKER);
        }
    }

    // Hard guarantee: never exceed `max_tokens` under any edge case.
    let mut final_tokens = estimate_tokens(&kept);
    if final_tokens > max_tokens {
        kept = truncate_single_line(&kept, max_tokens);
        final_tokens = estimate_tokens(&kept);
    }

    (kept, final_tokens, true)
}

/// Binary-searches the longest UTF-8 prefix of `s` whose token estimate is `<= max_tokens`,
/// snapping back to whitespace when practical so ASCII words aren't split awkwardly.
fn truncate_single_line(s: &str, max_tokens: u32) -> String {
    if max_tokens == 0 || s.is_empty() {
        return String::new();
    }
    if estimate_tokens(s) <= max_tokens {
        return s.to_string();
    }

    let boundaries: Vec<usize> = s
        .char_indices()
        .map(|(idx, _)| idx)
        .chain(std::iter::once(s.len()))
        .collect();

    let mut lo = 0usize;
    let mut hi = boundaries.len() - 1;
    let mut best = 0usize;

    while lo <= hi {
        let mid = lo + (hi - lo) / 2;
        let slice = &s[..boundaries[mid]];
        if estimate_tokens(slice) <= max_tokens {
            best = boundaries[mid];
            lo = mid + 1;
        } else {
            if mid == 0 {
                break;
            }
            hi = mid - 1;
        }
    }

    let mut cut = best;
    // If cutting in the middle of an ASCII word, snap back to the preceding whitespace if it keeps most content.
    if cut < s.len() && cut > 0 {
        let prev_char = s[..cut].chars().next_back();
        let next_char = s[cut..].chars().next();
        if prev_char.is_some_and(|c| c.is_ascii_alphanumeric())
            && next_char.is_some_and(|c| c.is_ascii_alphanumeric())
        {
            if let Some(ws) = s[..cut].rfind(char::is_whitespace) {
                if ws * 2 >= cut {
                    cut = ws;
                }
            }
        }
    }

    s[..cut].trim_end().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bilingual_token_estimation_is_reasonable() {
        let en = estimate_tokens("Hello world!");
        assert!((2..=4).contains(&en), "en={en}");

        let zh = estimate_tokens("專案稜鏡原生瀏覽器");
        assert_eq!(zh, 9);

        let mixed = estimate_tokens("[1] button \"結帳 Checkout\"");
        assert!((6..=12).contains(&mixed), "mixed={mixed}");
    }

    #[test]
    fn truncate_never_exceeds_budget_for_cjk_and_english() {
        let text = "這是一段很長的繁體中文測試內容，用來驗證截斷演算法不會切壞 UTF-8 字元也不會超出預算。\n".repeat(40);
        let (out, tokens, truncated) = truncate_to_tokens(&text, 64);
        assert!(truncated);
        assert!(tokens <= 64, "tokens={tokens}");
        assert_eq!(estimate_tokens(&out), tokens);
    }

    #[test]
    fn truncate_single_unbroken_line() {
        let long = "a".repeat(2000);
        let (out, tokens, truncated) = truncate_to_tokens(&long, 32);
        assert!(truncated);
        assert!(tokens <= 32, "tokens={tokens}");
        assert_eq!(estimate_tokens(&out), tokens);
    }
}
