//! `prism-shields`: Brave-grade native ad/tracker blocker (`adblock-rust`), cosmetic CSS,
//! Cookie consent hiding, tracking parameter stripping, and YouTube 4x live-stream guard.

pub mod engine;
pub mod rules;
pub mod tracking;
pub mod types;
pub mod youtube;

pub use engine::ShieldsEngine;
pub use rules::{
    COOKIE_CONSENT_HIDE_SELECTORS, DEFAULT_AGGRESSIVE_EXTRA_RULES, DEFAULT_STANDARD_RULES,
};
pub use tracking::{is_tracking_param_key, is_tracking_param_key_for_host, strip_tracking_params};
pub use types::{
    normalize_origin, CosmeticResources, ShieldDecision, ShieldMode, ShieldsError,
    YouTubeLiveContext,
};
pub use youtube::{
    detect_live_context_from_url, is_youtube_host, is_youtube_url,
    should_bypass_network_request_for_live_stream, should_skip_youtube_scriptlet,
    youtube_adblock_scriptlet, YOUTUBE_ADBLOCK_SCRIPTLET,
};

/// Returns the crate identifier.
#[must_use]
pub const fn crate_name() -> &'static str {
    "prism-shields"
}

#[cfg(test)]
mod tests {
    use std::time::Instant;

    use super::*;

    #[test]
    fn crate_sanity() {
        assert_eq!(crate_name(), "prism-shields");
    }

    #[test]
    fn blocks_known_ads_and_trackers_in_standard_mode() {
        let engine = ShieldsEngine::new();

        let ad = engine.evaluate_network_request(
            "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-123",
            "https://news.example.com/story",
            "script",
        );
        assert!(ad.block, "doubleclick ad request must be blocked");
        assert!(ad.matched_rule.is_some());
        assert!(ad.redirect_url.is_none());

        let tracker = engine.evaluate_network_request(
            "https://www.google-analytics.com/g/collect?v=2",
            "https://news.example.com/story",
            "xhr",
        );
        assert!(tracker.block, "google-analytics tracker must be blocked");

        let legit = engine.evaluate_network_request(
            "https://news.example.com/assets/app.js",
            "https://news.example.com/story",
            "script",
        );
        assert!(!legit.block, "first-party asset must be allowed");
        assert!(legit.redirect_url.is_none());

        // Site analytics/error monitoring scripts (e.g. Matomo, Sentry) must NOT be blocked
        // in default Standard mode so legitimate corporate websites load cleanly without errors.
        let matomo_cloud = engine.evaluate_network_request(
            "https://cdn.matomo.cloud/honhai.matomo.cloud/matomo.js",
            "https://www.honhai.com/zh-tw",
            "script",
        );
        assert!(
            !matomo_cloud.block,
            "matomo.js analytics script must be allowed in Standard mode"
        );
        let self_hosted_matomo = engine.evaluate_network_request(
            "https://analytics.honhai.com/matomo.js",
            "https://www.honhai.com/zh-tw",
            "script",
        );
        assert!(
            !self_hosted_matomo.block,
            "self-hosted matomo.js must be allowed in Standard mode"
        );
    }

    #[test]
    fn per_origin_mode_switching_standard_aggressive_paused() {
        let engine = ShieldsEngine::new();
        let site = "https://Blog.Example.COM:443/post/1";

        // Default is Standard.
        assert_eq!(engine.get_mode(site), ShieldMode::Standard);

        // Third-party fingerprinting / widget rule is allowed in Standard, blocked in Aggressive.
        let fp_url = "https://cdn.optimizely.com/js/12345.js";
        let std_decision = engine.evaluate_network_request(fp_url, site, "script");
        assert!(
            !std_decision.block,
            "strict third-party rule should not block in Standard mode"
        );

        engine.set_mode("https://blog.example.com/", ShieldMode::Aggressive);
        assert_eq!(engine.get_mode(site), ShieldMode::Aggressive);

        let agg_decision = engine.evaluate_network_request(fp_url, site, "script");
        assert!(
            agg_decision.block,
            "strict third-party rule must block in Aggressive mode"
        );

        // Same-origin first-party request to optimizely itself should NOT be blocked by `$third-party`.
        engine.set_mode("https://cdn.optimizely.com", ShieldMode::Aggressive);
        let first_party =
            engine.evaluate_network_request(fp_url, "https://cdn.optimizely.com/docs", "script");
        assert!(!first_party.block);

        // Paused mode bypasses both ad blocking and tracking param stripping.
        engine.set_mode("blog.example.com", ShieldMode::Paused);
        assert_eq!(engine.get_mode(site), ShieldMode::Paused);

        let paused_ad =
            engine.evaluate_network_request("https://doubleclick.net/ad.js", site, "script");
        assert!(!paused_ad.block, "Paused mode must allow ad requests");

        let paused_tracking = engine.evaluate_network_request(
            "https://blog.example.com/post/1?utm_source=x&fbclid=y&id=7",
            site,
            "document",
        );
        assert!(!paused_tracking.block);
        assert!(
            paused_tracking.redirect_url.is_none(),
            "Paused mode must not strip tracking params"
        );

        // Switching back to Standard restores protection.
        engine.set_mode(site, ShieldMode::Standard);
        assert_eq!(engine.get_mode(site), ShieldMode::Standard);
        assert!(
            engine
                .evaluate_network_request("https://doubleclick.net/ad.js", site, "script")
                .block
        );
    }

    #[test]
    fn strips_tracking_params_and_returns_redirect_url_when_allowed() {
        let engine = ShieldsEngine::new();
        // Per PRD §6, `?si=` is scoped strictly to YouTube/Spotify domains, so general commerce
        // sites like `shop.example.com` preserve `?si=` while global tracking params are stripped.
        let req = "https://shop.example.com/item?sku=42&utm_source=newsletter&utm_medium=email&fbclid=fb1&gclid=g1&dclid=d1&msclkid=m1&mc_cid=c1&mc_eid=e1&yclid=y1&_hsenc=h1&si=s1&igshid=ig1&color=blue#specs";

        let decision =
            engine.evaluate_network_request(req, "https://shop.example.com/", "document");
        assert!(!decision.block);
        assert_eq!(
            decision.redirect_url.as_deref(),
            Some("https://shop.example.com/item?sku=42&si=s1&color=blue#specs")
        );

        // YouTube & Spotify requests MUST strip `?si=`.
        let yt_decision = engine.evaluate_network_request(
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ&si=shareToken99",
            "https://www.youtube.com/",
            "document",
        );
        assert!(!yt_decision.block);
        assert_eq!(
            yt_decision.redirect_url.as_deref(),
            Some("https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        );

        let spotify_decision = engine.evaluate_network_request(
            "https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT?si=spotifyShare1",
            "https://open.spotify.com/",
            "document",
        );
        assert!(!spotify_decision.block);
        assert_eq!(
            spotify_decision.redirect_url.as_deref(),
            Some("https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT")
        );

        // General site carrying only `?si=` MUST NOT trigger a redirect.
        let general_si_only = engine.evaluate_network_request(
            "https://shop.example.com/search?si=search_idx_7",
            "https://shop.example.com/",
            "document",
        );
        assert!(!general_si_only.block);
        assert!(general_si_only.redirect_url.is_none());
    }

    #[test]
    fn cosmetic_hides_cookie_banners_and_domain_ads() {
        let engine = ShieldsEngine::new();

        let res = engine.cosmetic_and_scriptlets_for_url("https://news.example.com/article", None);
        assert!(res
            .hide_selectors
            .iter()
            .any(|s| s == "#onetrust-consent-sdk"));
        assert!(res
            .hide_selectors
            .iter()
            .any(|s| s == "#CybotCookiebotDialog"));
        assert!(res.hide_selectors.iter().any(|s| s == "#didomi-host"));
        assert!(
            res.injected_script.is_empty(),
            "non-YouTube pages should not receive the YouTube adblock scriptlet"
        );
        assert!(!res.live_guard_triggered);

        // Generic class/id selector query via adblock-rust.
        let dyn_sels = engine.hidden_class_id_selectors(
            "https://news.example.com/article",
            &["ad-banner", "article-body"],
            &[],
        );
        assert!(dyn_sels.iter().any(|s| s == ".ad-banner"));

        // Paused origin disables cosmetic hiding too.
        engine.set_mode("https://news.example.com", ShieldMode::Paused);
        let paused_res =
            engine.cosmetic_and_scriptlets_for_url("https://news.example.com/article", None);
        assert!(paused_res.hide_selectors.is_empty());
        assert!(paused_res.injected_script.is_empty());
    }

    #[test]
    fn youtube_vod_blocks_ads_and_injects_scriptlet_with_runtime_4x_guard() {
        let engine = ShieldsEngine::new();
        let vod_url = "https://www.youtube.com/watch?v=dQw4w9WgXcQ";

        // YouTube ad network request is blocked on VOD.
        let yt_ad = engine.evaluate_network_request(
            "https://www.youtube.com/youtubei/v1/player/ad_break?key=abc",
            vod_url,
            "xhr",
        );
        assert!(
            yt_ad.block,
            "YouTube ad_break endpoint must be blocked on VOD"
        );

        // Regular VOD receives YouTube cosmetic selectors + adblock scriptlet with JS 4x live guard.
        for url in [
            vod_url,
            "https://m.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://music.youtube.com/watch?v=dQw4w9WgXcQ",
        ] {
            let res =
                engine.cosmetic_and_scriptlets_for_url(url, Some(&YouTubeLiveContext::default()));
            assert!(!res.live_guard_triggered);
            assert!(
                !res.injected_script.is_empty(),
                "VOD on {url} should receive YouTube adblock scriptlet"
            );
            assert!(res.injected_script.contains("isProtectedLiveStream"));
            assert!(res.injected_script.contains("isLive"));
            assert!(res.injected_script.contains("isLiveContent"));
            assert!(res.injected_script.contains(".m3u8"));
            assert!(res.injected_script.contains("heartbeat"));
        }

        // YouTube domain-specific cosmetic selector is returned from adblock-rust.
        let yt_cosmetic = engine.cosmetic_and_scriptlets_for_url(vod_url, None);
        assert!(yt_cosmetic
            .hide_selectors
            .iter()
            .any(|s| s == "ytd-ad-slot-renderer"));
    }

    #[test]
    fn youtube_4x_live_stream_guard_bypasses_when_any_single_condition_is_true() {
        let engine = ShieldsEngine::new();
        let watch_url = "https://www.youtube.com/watch?v=liveStream123";

        // Test each of the 4 independent conditions individually.
        let four_cases = [
            (
                "is_live",
                YouTubeLiveContext {
                    is_live: true,
                    ..Default::default()
                },
            ),
            (
                "is_live_content",
                YouTubeLiveContext {
                    is_live_content: true,
                    ..Default::default()
                },
            ),
            (
                "is_hls_or_dash_manifest",
                YouTubeLiveContext {
                    is_hls_or_dash_manifest: true,
                    ..Default::default()
                },
            ),
            (
                "has_live_heartbeat",
                YouTubeLiveContext {
                    has_live_heartbeat: true,
                    ..Default::default()
                },
            ),
        ];

        for (label, ctx) in four_cases {
            // 1. Cosmetic/scriptlet layer MUST skip destructive YouTube scriptlet.
            let cosmetic = engine.cosmetic_and_scriptlets_for_url(watch_url, Some(&ctx));
            assert!(
                cosmetic.live_guard_triggered,
                "live_guard_triggered must be true when `{label}` is set"
            );
            assert!(
                cosmetic.injected_script.is_empty(),
                "destructive scriptlet must be skipped when `{label}` is set"
            );

            // 2. Network layer MUST allow YouTube/media requests under live context even if a rule matches.
            let decision = engine.evaluate_network_request_with_live_context(
                "https://www.youtube.com/api/stats/ads?docid=live123",
                watch_url,
                "xhr",
                Some(&ctx),
            );
            assert!(
                !decision.block,
                "network request must be bypassed under live guard `{label}`"
            );
        }

        // 3. Static URL detection (without explicit YouTubeLiveContext) also allows live requests even
        //    under Aggressive mode and custom broad blocking rules!
        let strict_engine = ShieldsEngine::with_filter_rules([
            "||googlevideo.com/api/manifest/*",
            "||youtube.com/youtubei/v1/player/*",
        ]);
        strict_engine.set_mode("https://www.youtube.com", ShieldMode::Aggressive);

        let live_urls = [
            "https://manifest.googlevideo.com/api/manifest/hls_variant/file/index.m3u8",
            "https://manifest.googlevideo.com/api/manifest/dash/id/abc123",
            "https://www.youtube.com/youtubei/v1/player/heartbeat?prettyPrint=false",
            "https://www.youtube.com/youtubei/v1/live_chat/get_live_chat",
            "https://rr1---sn.googlevideo.com/videoplayback?source=yt_live_broadcast&id=99",
            "https://www.youtube.com/youtubei/v1/player?isLive=true",
        ];

        for live_req in live_urls {
            let decision = strict_engine.evaluate_network_request(
                live_req,
                "https://www.youtube.com/live/channelLive",
                "xhr",
            );
            assert!(
                !decision.block,
                "4x live guard MUST allow live stream URL even against broad rules: {live_req}"
            );
        }

        // URL-based `/live/` page also suppresses scriptlets without needing explicit context.
        let live_page_cosmetic =
            engine.cosmetic_and_scriptlets_for_url("https://www.youtube.com/live/abc123", None);
        assert!(live_page_cosmetic.live_guard_triggered);
        assert!(live_page_cosmetic.injected_script.is_empty());

        // Third-party ad networks requested from a live page are still blocked (guard only
        // protects live playback/manifest/heartbeat requests, not external ad networks).
        let live_page_third_party_ad = engine.evaluate_network_request_with_live_context(
            "https://googleads.g.doubleclick.net/pagead/ads",
            "https://www.youtube.com/live/abc123",
            "script",
            Some(&YouTubeLiveContext {
                is_live: true,
                ..Default::default()
            }),
        );
        assert!(
            live_page_third_party_ad.block,
            "third-party doubleclick ad should still be blocked on a live page"
        );
    }

    #[test]
    fn concurrent_mode_updates_and_evaluations_are_thread_safe() {
        use std::sync::Arc;
        use std::thread;

        fn assert_send_sync<T: Send + Sync>() {}
        assert_send_sync::<ShieldsEngine>();

        let engine = Arc::new(ShieldsEngine::new());
        let mut handles = Vec::new();

        for idx in 0..4 {
            let eng = Arc::clone(&engine);
            handles.push(thread::spawn(move || {
                let origin = format!("https://site-{idx}.example.com");
                for step in 0..100 {
                    let mode = match step % 3 {
                        0 => ShieldMode::Standard,
                        1 => ShieldMode::Aggressive,
                        _ => ShieldMode::Paused,
                    };
                    eng.set_mode(&origin, mode);
                    let _ = eng.get_mode(&origin);
                    let _ = eng.evaluate_network_request(
                        "https://doubleclick.net/ad.js",
                        &format!("{origin}/page"),
                        "script",
                    );
                    let _ = eng.cosmetic_and_scriptlets_for_url(&format!("{origin}/page"), None);
                }
            }));
        }

        for h in handles {
            h.join().expect("worker thread panicked");
        }
    }

    #[test]
    fn dynamic_rule_loading_supports_custom_abp_rules() {
        let engine = ShieldsEngine::new();
        let custom_ad = "https://custom-tracker-999.example.org/beacon.js";
        assert!(
            !engine
                .evaluate_network_request(custom_ad, "https://site.example.com/", "script")
                .block
        );

        // Production default (`debug_rules = false`) blocks accurately without retaining raw rule strings.
        engine.load_rules(["||custom-tracker-999.example.org^"]);
        let blocked =
            engine.evaluate_network_request(custom_ad, "https://site.example.com/", "script");
        assert!(blocked.block);
        assert_eq!(blocked.matched_rule.as_deref(), Some("adblock:matched"));

        // Explicit debug mode (`debug_rules = true`) retains exact raw filter rule text.
        engine.load_filter_list("||custom-tracker-999.example.org^", true, true);
        let debug_blocked =
            engine.evaluate_network_request(custom_ad, "https://site.example.com/", "script");
        assert!(debug_blocked.block);
        assert_eq!(
            debug_blocked.matched_rule.as_deref(),
            Some("||custom-tracker-999.example.org^")
        );
    }

    #[test]
    fn production_default_disables_debug_rules_while_explicit_debug_retains_raw_rule() {
        let prod_engine = ShieldsEngine::new();
        let ad_url = "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-123";
        let prod_decision = prod_engine.evaluate_network_request(
            ad_url,
            "https://news.example.com/story",
            "script",
        );
        assert!(prod_decision.block);
        assert_eq!(
            prod_decision.matched_rule.as_deref(),
            Some("adblock:matched"),
            "ShieldsEngine::new() must default to debug_rules = false"
        );

        let debug_engine = ShieldsEngine::from_filter_list("", true, true);
        let debug_decision = debug_engine.evaluate_network_request(
            ad_url,
            "https://news.example.com/story",
            "script",
        );
        assert!(debug_decision.block);
        assert!(
            debug_decision
                .matched_rule
                .as_deref()
                .is_some_and(|r| r != "adblock:matched" && r.contains("doubleclick.net")),
            "explicit debug_rules = true must retain original filter rule string, got {:?}",
            debug_decision.matched_rule
        );
    }

    #[test]
    fn perf_benchmark_large_easylist_under_100_microseconds_per_eval() {
        // Construct a realistic large ABP/EasyList-style rule set (30,000+ rules).
        let mut large_list = String::with_capacity(1_500_000);
        for i in 0..25_000usize {
            use std::fmt::Write;
            let _ = writeln!(large_list, "||ad-network-{i}.tracker-bench.invalid^");
        }
        for i in 0..5_000usize {
            use std::fmt::Write;
            let _ = writeln!(large_list, "/promo-pixel-{i}/track.gif$image,third-party");
        }

        let engine = ShieldsEngine::from_filter_list(&large_list, true, false);
        assert!(engine.loaded_rule_count() >= 30_000);

        // Representative mix of blocked ads, third-party trackers, clean first-party assets,
        // YouTube live manifest bypass, and tracking-param URLs.
        let samples = [
            (
                "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-1",
                "https://news.example.com/article",
                "script",
                true,
            ),
            (
                "https://ad-network-19420.tracker-bench.invalid/banner.js",
                "https://news.example.com/article",
                "script",
                true,
            ),
            (
                "https://news.example.com/static/main.bundle.js",
                "https://news.example.com/article",
                "script",
                false,
            ),
            (
                "https://cdn.example.net/images/hero-photo.webp",
                "https://news.example.com/article",
                "image",
                false,
            ),
            (
                "https://manifest.googlevideo.com/api/manifest/hls_variant/file/index.m3u8",
                "https://www.youtube.com/watch?v=live",
                "xhr",
                false,
            ),
        ];

        // Warm-up pass (populates CPU caches / branch predictors).
        for &(req, src, rtype, expected_block) in &samples {
            let decision = engine.evaluate_network_request(req, src, rtype);
            assert_eq!(decision.block, expected_block);
        }

        const ITERATIONS: usize = 1_000;
        let start = Instant::now();
        let mut blocked_hits = 0usize;
        for i in 0..ITERATIONS {
            let (req, src, rtype, _) = samples[i % samples.len()];
            let decision = engine.evaluate_network_request(req, src, rtype);
            if decision.block {
                blocked_hits += 1;
            }
        }
        let elapsed = start.elapsed();
        assert_eq!(blocked_hits, 400);

        let avg_us = elapsed.as_secs_f64() * 1_000_000.0 / (ITERATIONS as f64);
        eprintln!(
            "[prism-shields perf] rules={}, iters={}, total={:?}, avg={:.2}us/eval",
            engine.loaded_rule_count(),
            ITERATIONS,
            elapsed,
            avg_us
        );

        // Mandatory PRD / Sprint 1 gate: < 0.1ms (100us) average latency in release mode.
        #[cfg(not(debug_assertions))]
        assert!(
            avg_us < 100.0,
            "Release average evaluation latency {:.2}us exceeded 100us (0.1ms) budget",
            avg_us
        );

        // In unoptimized debug builds, `adblock` 0.14 runs O(N) `debug_assert!(self.is_sorted())`
        // inside `SortedIndex` on every lookup; verify no catastrophic regression here while
        // enforcing the strict < 100us (0.1ms) budget under `--release`.
        #[cfg(debug_assertions)]
        assert!(
            avg_us < 15_000.0,
            "Debug average evaluation latency {:.2}us exceeded sanity threshold",
            avg_us
        );
    }
}
