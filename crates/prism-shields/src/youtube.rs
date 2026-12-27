//! YouTube ad-blocking scriptlets and the 4x Live-Stream Guard (Rust + JS dual-layer).
//!
//! Four-fold live-stream protection invariant:
//! 1. `is_live` (player `isLive` signal)
//! 2. `is_live_content` (`videoDetails.isLiveContent`)
//! 3. `is_hls_or_dash_manifest` (HLS `.m3u8` / DASH live manifest stream or request)
//! 4. `has_live_heartbeat` (live `heartbeat` / live chat pulse signal)
//!
//! Whenever **any** of the four conditions holds true, live playback requests MUST be
//! allowed and destructive ad-patching scriptlets MUST be skipped so live streams never stall.

use crate::types::YouTubeLiveContext;

/// YouTube web page hosts eligible for YouTube cosmetic & scriptlet ad-blocking.
const YOUTUBE_WEB_HOSTS: &[&str] = &[
    "youtube.com",
    "m.youtube.com",
    "music.youtube.com",
    "www.youtube.com",
    "youtube-nocookie.com",
    "youtu.be",
];

/// Media/CDN hosts used by YouTube live streams alongside primary YouTube hosts.
const YOUTUBE_MEDIA_HOSTS: &[&str] = &["googlevideo.com", "ytimg.com"];

/// Returns `true` if `host` is a YouTube web host (`youtube.com`, `m.youtube.com`,
/// `music.youtube.com`, `www.youtube.com`, `youtube-nocookie.com`, `youtu.be`, or subdomain).
#[must_use]
pub fn is_youtube_host(host: &str) -> bool {
    let h = host.trim().trim_end_matches('.');
    YOUTUBE_WEB_HOSTS
        .iter()
        .any(|&domain| host_matches_domain(h, domain))
}

/// Returns `true` if `url` belongs to a YouTube web host.
#[must_use]
pub fn is_youtube_url(url: &str) -> bool {
    extract_host_fast(url).is_some_and(is_youtube_host)
}

/// Returns `true` if `url` belongs to YouTube or its media CDN (`googlevideo.com`, `ytimg.com`).
#[must_use]
pub fn is_youtube_or_media_url(url: &str) -> bool {
    extract_host_fast(url).is_some_and(|h| {
        is_youtube_host(h)
            || YOUTUBE_MEDIA_HOSTS
                .iter()
                .any(|&domain| host_matches_domain(h, domain))
    })
}

/// Infers YouTube 4x live-stream guard signals statically from a URL string (Rust layer).
#[must_use]
pub fn detect_live_context_from_url(url: &str) -> YouTubeLiveContext {
    let lower = url.to_ascii_lowercase();
    let is_yt_or_media = is_youtube_or_media_url(url);

    // 1. `is_live`: explicit player live flags or `/live` watch URLs.
    let is_live = (is_yt_or_media
        && (lower.contains("/live/") || lower.ends_with("/live") || lower.contains("/live?")))
        || has_query_flag(&lower, "islive=true")
        || has_query_flag(&lower, "islive=1")
        || has_query_flag(&lower, "is_live=true")
        || has_query_flag(&lower, "is_live=1")
        || (is_yt_or_media && has_query_flag(&lower, "live=1"))
        || has_query_flag(&lower, "yt_live=1");

    // 2. `is_live_content`: `videoDetails.isLiveContent` query/path indicators.
    let is_live_content = has_query_flag(&lower, "islivecontent=true")
        || has_query_flag(&lower, "islivecontent=1")
        || has_query_flag(&lower, "is_live_content=true")
        || has_query_flag(&lower, "is_live_content=1")
        || (is_yt_or_media && lower.contains("source=yt_live_broadcast"));

    // 3. `is_hls_or_dash_manifest`: HLS `.m3u8` or DASH manifest streams/endpoints.
    let path_before_query = lower.split(['?', '#']).next().unwrap_or("");
    let is_hls_or_dash_manifest = path_before_query.ends_with(".m3u8")
        || lower.contains(".m3u8?")
        || lower.contains("/manifest/hls_variant/")
        || lower.contains("/manifest/hls_playlist/")
        || lower.contains("/api/manifest/hls_")
        || lower.contains("/manifest/dash/")
        || lower.contains("/api/manifest/dash/")
        || lower.contains("live_manifest")
        || (is_yt_or_media
            && (path_before_query.ends_with(".mpd")
                || lower.contains(".mpd?")
                || lower.contains("hls_chunklist")));

    // 4. `has_live_heartbeat`: YouTube live player heartbeat or live chat endpoints.
    let has_live_heartbeat = lower.contains("/youtubei/v1/player/heartbeat")
        || lower.contains("/youtubei/v1/live_chat")
        || (is_yt_or_media
            && (lower.contains("/live_chat")
                || lower.contains("heartbeat")
                || lower.contains("live_chat_replay")));

    YouTubeLiveContext {
        is_live,
        is_live_content,
        is_hls_or_dash_manifest,
        has_live_heartbeat,
    }
}

/// Determines whether a network request MUST be bypassed (allowed) by the YouTube 4x Live-Stream Guard.
///
/// Important security/blocking boundary:
/// - Live playback, manifest, heartbeat, live chat, and first-party YouTube/Googlevideo requests
///   under a live stream context are ALWAYS bypassed to prevent live buffering stalls.
/// - Third-party ad networks (e.g. `doubleclick.net`) requested from a YouTube live page are NOT
///   blindly bypassed unless the request itself is a live manifest/heartbeat.
#[must_use]
pub fn should_bypass_network_request_for_live_stream(
    request_url: &str,
    source_url: &str,
    explicit_ctx: Option<&YouTubeLiveContext>,
) -> bool {
    let req_is_yt_or_media = is_youtube_or_media_url(request_url);
    let src_is_yt = is_youtube_url(source_url);

    // If caller supplied an explicit 4x live context that is active, protect all YouTube/media
    // stream requests (videoplayback, player API, manifests, heartbeats, etc.).
    if let Some(ctx) = explicit_ctx {
        if ctx.is_protected_live_stream() && req_is_yt_or_media {
            return true;
        }
    }

    // Statically inspect the request URL itself.
    if req_is_yt_or_media || src_is_yt {
        let req_ctx = detect_live_context_from_url(request_url);
        if req_ctx.is_protected_live_stream() {
            return true;
        }
    }

    false
}

/// Resolves whether destructive YouTube ad-blocking scriptlets must be skipped for `page_url`.
///
/// Combines caller-provided `YouTubeLiveContext` with URL-derived signals (Rust layer).
#[must_use]
pub fn should_skip_youtube_scriptlet(
    page_url: &str,
    yt_live_ctx: Option<&YouTubeLiveContext>,
) -> bool {
    let url_ctx = detect_live_context_from_url(page_url);
    let merged = match yt_live_ctx {
        Some(ctx) => ctx.merge(url_ctx),
        None => url_ctx,
    };
    merged.is_protected_live_stream()
}

/// Returns the JS-layer YouTube ad-blocking scriptlet with built-in 4x Live-Stream Guard.
///
/// Even when the Rust layer cannot determine live status up front (e.g. a standard `/watch?v=...`
/// URL that turns out to be a livestream once `ytInitialPlayerResponse` arrives), this scriptlet
/// re-checks all 4 conditions (`isLive`, `isLiveContent`, HLS/DASH `.m3u8`/manifest, and
/// `heartbeat`/`live_chat`) at runtime and immediately bails out without mutating live streams.
#[must_use]
pub const fn youtube_adblock_scriptlet() -> &'static str {
    YOUTUBE_ADBLOCK_SCRIPTLET
}

/// Concise YouTube ad-blocking scriptlet with runtime 4x Live-Stream Guard.
pub const YOUTUBE_ADBLOCK_SCRIPTLET: &str = r#"(function () {
  'use strict';
  if (window.__PRISM_YT_SHIELD_ACTIVE__) return;
  window.__PRISM_YT_SHIELD_ACTIVE__ = true;

  var LIVE_MANIFEST_RE = /(\.m3u8(\?|$)|\.mpd(\?|$)|\/manifest\/(hls|dash)|\/api\/manifest\/(hls|dash)|source=yt_live_broadcast)/i;
  var LIVE_HEARTBEAT_RE = /(\/youtubei\/v1\/player\/heartbeat|\/youtubei\/v1\/live_chat|\/live_chat)/i;

  function markLiveHeartbeat() {
    window.__PRISM_YT_LIVE_HEARTBEAT__ = true;
  }

  function hasLiveDomSignals() {
    if (window.__PRISM_YT_LIVE_HEARTBEAT__) return true;
    try {
      if (document.querySelector('ytd-live-chat-frame, #chatframe')) return true;
      var badge = document.querySelector('.ytp-live-badge');
      if (badge && !badge.hidden && badge.getAttribute('disabled') !== 'true') return true;
    } catch (_) {}
    return false;
  }

  // YouTube 4x Live-Stream Guard:
  // 1) isLive  2) isLiveContent  3) HLS/DASH manifest  4) live heartbeat/chat
  function isProtectedLiveStream(playerObj, reqUrl) {
    var url = typeof reqUrl === 'string' ? reqUrl : String(window.location && window.location.href || '');
    var details = playerObj && playerObj.videoDetails ? playerObj.videoDetails : null;
    var streaming = playerObj && playerObj.streamingData ? playerObj.streamingData : null;
    var playability = playerObj && playerObj.playabilityStatus ? playerObj.playabilityStatus : null;

    var isLive = Boolean(
      (playerObj && playerObj.isLive === true) ||
      (details && details.isLive === true) ||
      (playability && playability.liveStreamability)
    );
    var isLiveContent = Boolean(details && details.isLiveContent === true);
    var isHlsOrDashManifest = Boolean(
      (streaming && (streaming.hlsManifestUrl || streaming.dashManifestUrl)) ||
      LIVE_MANIFEST_RE.test(url)
    );
    var hasLiveHeartbeat = Boolean(LIVE_HEARTBEAT_RE.test(url) || hasLiveDomSignals());

    if (LIVE_HEARTBEAT_RE.test(url)) {
      markLiveHeartbeat();
    }
    return isLive || isLiveContent || isHlsOrDashManifest || hasLiveHeartbeat;
  }

  function stripPlayerAds(payload, reqUrl) {
    if (!payload || typeof payload !== 'object') return payload;
    if (isProtectedLiveStream(payload, reqUrl)) return payload;
    if (Array.isArray(payload.adPlacements)) payload.adPlacements = [];
    if (Array.isArray(payload.playerAds)) payload.playerAds = [];
    if (Array.isArray(payload.adSlots)) payload.adSlots = [];
    return payload;
  }

  // Guard ytInitialPlayerResponse on page load (skipped for live streams).
  if (window.ytInitialPlayerResponse && typeof window.ytInitialPlayerResponse === 'object') {
    stripPlayerAds(window.ytInitialPlayerResponse, window.location.href);
  }

  // Wrap fetch to strip adPlacements on VOD player calls while always passing through live streams.
  if (typeof window.fetch === 'function') {
    var nativeFetch = window.fetch.bind(window);
    window.fetch = function (input, init) {
      var reqUrl = typeof input === 'string' ? input : (input && input.url) || '';
      if (LIVE_HEARTBEAT_RE.test(reqUrl)) {
        markLiveHeartbeat();
        return nativeFetch(input, init);
      }
      if (LIVE_MANIFEST_RE.test(reqUrl)) {
        return nativeFetch(input, init);
      }
      if (reqUrl.indexOf('/youtubei/v1/player') !== -1) {
        return nativeFetch(input, init).then(function (resp) {
          try {
            var cloned = resp.clone();
            return cloned.json().then(function (data) {
              if (isProtectedLiveStream(data, reqUrl)) {
                return resp;
              }
              stripPlayerAds(data, reqUrl);
              return new Response(JSON.stringify(data), {
                status: resp.status,
                statusText: resp.statusText,
                headers: resp.headers
              });
            }).catch(function () { return resp; });
          } catch (_) {
            return resp;
          }
        });
      }
      return nativeFetch(input, init);
    };
  }

  // Passive XHR observer to detect live heartbeat/chat signals without modifying live requests.
  if (typeof window.XMLHttpRequest === 'function') {
    var origOpen = window.XMLHttpRequest.prototype.open;
    window.XMLHttpRequest.prototype.open = function (method, url) {
      if (typeof url === 'string' && LIVE_HEARTBEAT_RE.test(url)) {
        markLiveHeartbeat();
      }
      return origOpen.apply(this, arguments);
    };
  }

  // Safe DOM skip button clicker for VOD skippable ads (never touches live streams).
  var observerTimer = window.setInterval(function () {
    if (isProtectedLiveStream(window.ytInitialPlayerResponse, window.location.href)) {
      return;
    }
    var skipBtn = document.querySelector('.ytp-ad-skip-button, .ytp-skip-ad-button, .ytp-ad-skip-button-modern');
    if (skipBtn && typeof skipBtn.click === 'function') {
      skipBtn.click();
    }
  }, 600);

  window.addEventListener('yt-navigate-start', function () {
    window.__PRISM_YT_LIVE_HEARTBEAT__ = false;
  });

  window.addEventListener('beforeunload', function () {
    window.clearInterval(observerTimer);
  }, { once: true });
})();"#;

/// Checks exact domain match or dot-bounded subdomain match (prevents `notyoutube.com` false positives).
#[inline]
fn host_matches_domain(host: &str, domain: &str) -> bool {
    if host.eq_ignore_ascii_case(domain) {
        return true;
    }
    if host.len() > domain.len() {
        let prefix_len = host.len() - domain.len();
        host.as_bytes()[prefix_len - 1] == b'.' && host[prefix_len..].eq_ignore_ascii_case(domain)
    } else {
        false
    }
}

/// Zero-allocation host extractor for HTTP(S) URLs.
#[inline]
pub(crate) fn extract_host_fast(url: &str) -> Option<&str> {
    let rest = if let Some(idx) = url.find("://") {
        &url[idx + 3..]
    } else {
        url
    };

    let authority = rest.split(['/', '?', '#']).next()?;
    let host_port = authority.rsplit('@').next()?;
    if host_port.is_empty() {
        return None;
    }
    // Strip optional `:port` (for non-IPv6 hosts).
    if host_port.starts_with('[') {
        host_port.split(']').next().map(|s| &s[1..])
    } else {
        host_port.split(':').next()
    }
}

#[inline]
fn has_query_flag(lower_url: &str, flag: &str) -> bool {
    if let Some(q_idx) = lower_url.find('?') {
        let query = &lower_url[q_idx + 1..];
        let query = query.split('#').next().unwrap_or(query);
        query.split('&').any(|part| part == flag)
    } else {
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn youtube_host_boundary_matching() {
        assert!(is_youtube_url("https://youtube.com/watch?v=abc"));
        assert!(is_youtube_url("https://www.youtube.com/watch?v=abc"));
        assert!(is_youtube_url("https://m.youtube.com/watch?v=abc"));
        assert!(is_youtube_url("https://music.youtube.com/watch?v=abc"));
        assert!(!is_youtube_url("https://notyoutube.com/watch?v=abc"));
        assert!(!is_youtube_url(
            "https://youtube.com.evil.example/watch?v=abc"
        ));
    }

    #[test]
    fn detects_all_four_live_signals_from_urls() {
        // 1. is_live
        let c1 = detect_live_context_from_url("https://www.youtube.com/live/abc123");
        assert!(c1.is_live);
        assert!(c1.is_protected_live_stream());

        let c1b = detect_live_context_from_url("https://www.youtube.com/watch?v=abc&isLive=true");
        assert!(c1b.is_live);

        // 2. is_live_content
        let c2 = detect_live_context_from_url(
            "https://rr1---sn.googlevideo.com/videoplayback?source=yt_live_broadcast&id=1",
        );
        assert!(c2.is_live_content);
        assert!(c2.is_protected_live_stream());

        // 3. is_hls_or_dash_manifest
        let c3 = detect_live_context_from_url(
            "https://manifest.googlevideo.com/api/manifest/hls_variant/file/index.m3u8",
        );
        assert!(c3.is_hls_or_dash_manifest);
        assert!(c3.is_protected_live_stream());

        // 4. has_live_heartbeat
        let c4 = detect_live_context_from_url(
            "https://www.youtube.com/youtubei/v1/player/heartbeat?prettyPrint=false",
        );
        assert!(c4.has_live_heartbeat);
        assert!(c4.is_protected_live_stream());

        // Regular VOD should NOT trigger any live guard.
        let vod = detect_live_context_from_url("https://www.youtube.com/watch?v=dQw4w9WgXcQ");
        assert!(!vod.is_protected_live_stream());
    }

    #[test]
    fn js_scriptlet_contains_all_four_live_guards() {
        let js = youtube_adblock_scriptlet();
        assert!(js.contains("isLive"));
        assert!(js.contains("isLiveContent"));
        assert!(js.contains(".m3u8"));
        assert!(js.contains("dashManifestUrl"));
        assert!(js.contains("heartbeat"));
        assert!(js.contains("live_chat"));
    }
}
