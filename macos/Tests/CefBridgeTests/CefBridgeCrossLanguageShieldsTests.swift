import CefBridge
import Foundation
import PrismCoreService
import Testing

/// Bridges `PrismCoreService.evaluateNetworkRequest` directly into CefBridge's
/// synchronous `OnBeforeResourceLoad` C callback with zero Swift-side lock contention.
private let realShieldsInterceptorCallback: PrismRequestInterceptorCallback = {
    requestUrlPtr, sourceUrlPtr, resourceTypePtr, context in
    guard let context else {
        return prism_cef_make_network_decision(false, nil, nil)
    }
    let service = Unmanaged<PrismCoreService>.fromOpaque(context).takeUnretainedValue()
    let requestUrl = String(cString: requestUrlPtr)
    let sourceUrl = String(cString: sourceUrlPtr)
    let resourceType = String(cString: resourceTypePtr)

    let decision = service.evaluateNetworkRequest(
        requestUrl: requestUrl,
        sourceUrl: sourceUrl,
        resourceType: resourceType
    )

    return prism_cef_make_network_decision(
        decision.block,
        decision.redirectUrl,
        decision.matchedRule
    )
}

private func readHostCurrentUrl(_ handle: OpaquePointer) -> String {
    var buffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
    _ = prism_cef_host_copy_current_url(handle, &buffer, buffer.count)
    return buffer.withUnsafeBufferPointer { ptr in
        String(cString: ptr.baseAddress!)
    }
}

private func makeHost(targetId: String, initialUrl: String = "about:blank") -> OpaquePointer? {
    targetId.withCString { tid in
        initialUrl.withCString { url in
            let config = PrismCefHostConfig(
                target_kind: .mainTab,
                target_id: tid,
                initial_url: url,
                width: 1200,
                height: 800
            )
            return prism_cef_host_create(config)
        }
    }
}

@Suite("CefBridge Cross-Language Shields Integration (ObjC++ -> Swift -> UniFFI -> Rust)")
struct CefBridgeCrossLanguageShieldsTests {
    @Test("DoubleClick & YouTube ads blocked; YouTube live-stream heartbeat & HLS manifest allowed")
    func blocksAdsAndProtectsYouTubeLiveStreams() throws {
        let service = PrismCoreService(dataDir: ":memory:")
        let handle = try #require(makeHost(targetId: "tab-ads", initialUrl: "https://www.youtube.com/watch?v=live123"))
        defer { prism_cef_host_destroy(handle) }

        let ctx = Unmanaged.passUnretained(service).toOpaque()
        prism_cef_host_register_request_interceptor(handle, realShieldsInterceptorCallback, ctx)

        // 1. DoubleClick ad subresource must be synchronously blocked.
        var dcDecision = prism_cef_host_evaluate_resource_request(
            handle,
            "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-123456",
            "https://news.example.com/article/1",
            "script"
        )
        #expect(dcDecision.block == true)
        #expect(!String(cString: prism_cef_decision_matched_rule(&dcDecision)).isEmpty)

        // 2. YouTube ad stats & ad_break subresources must be synchronously blocked.
        var ytAdDecision = prism_cef_host_evaluate_resource_request(
            handle,
            "https://www.youtube.com/api/stats/ads?adformat=15_2_1",
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "xhr"
        )
        #expect(ytAdDecision.block == true)
        #expect(!String(cString: prism_cef_decision_matched_rule(&ytAdDecision)).isEmpty)

        let ytBreakDecision = prism_cef_host_evaluate_resource_request(
            handle,
            "https://www.youtube.com/youtubei/v1/player/ad_break?prettyPrint=false",
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "xhr"
        )
        #expect(ytBreakDecision.block == true)

        // 3. YouTube 4x live-stream safeguard: heartbeat and HLS live manifest MUST NOT be blocked.
        let heartbeatDecision = prism_cef_host_evaluate_resource_request(
            handle,
            "https://www.youtube.com/youtubei/v1/player/heartbeat?live=1",
            "https://www.youtube.com/watch?v=live123",
            "xhr"
        )
        #expect(heartbeatDecision.block == false)

        let hlsDecision = prism_cef_host_evaluate_resource_request(
            handle,
            "https://rr1---sn.googlevideo.com/api/manifest/hls_variant/live.m3u8",
            "https://www.youtube.com/watch?v=live123",
            "media"
        )
        #expect(hlsDecision.block == false)

        #expect(prism_cef_host_get_blocked_request_count(handle) == 3)
        #expect(prism_cef_host_get_total_request_count(handle) == 5)
    }

    @Test("Tracking parameters (utm_source, fbclid) stripped into redirect_url and applied on navigate")
    func stripsTrackingParamsIntoRedirectUrl() throws {
        let service = PrismCoreService(dataDir: ":memory:")
        let handle = try #require(makeHost(targetId: "tab-tracking"))
        defer { prism_cef_host_destroy(handle) }

        let ctx = Unmanaged.passUnretained(service).toOpaque()
        prism_cef_host_register_request_interceptor(handle, realShieldsInterceptorCallback, ctx)

        let dirtyUrl = "https://example.com/article?id=42&utm_source=newsletter&fbclid=IwAR999&lang=zh-TW"
        var decision = prism_cef_host_evaluate_resource_request(
            handle,
            dirtyUrl,
            "https://example.com/",
            "main_frame"
        )
        #expect(decision.block == false)
        let cleaned = String(cString: prism_cef_decision_redirect_url(&decision))
        #expect(cleaned == "https://example.com/article?id=42&lang=zh-TW")

        // Navigating through CefBridge must automatically redirect to the cleaned URL.
        let navigated = prism_cef_host_navigate(handle, dirtyUrl)
        #expect(navigated == true)
        #expect(readHostCurrentUrl(handle) == "https://example.com/article?id=42&lang=zh-TW")
    }

    @Test("Per-origin shield mode Paused immediately allows ads, Standard re-blocks")
    func perOriginShieldModePausedTogglesBlocking() throws {
        let service = PrismCoreService(dataDir: ":memory:")
        let handle = try #require(makeHost(targetId: "tab-mode"))
        defer { prism_cef_host_destroy(handle) }

        let ctx = Unmanaged.passUnretained(service).toOpaque()
        prism_cef_host_register_request_interceptor(handle, realShieldsInterceptorCallback, ctx)

        let siteOrigin = "https://news.example.com"
        let sourcePage = "https://news.example.com/story/42"
        let adUrl = "https://googleads.g.doubleclick.net/pagead/ads?slot=top"

        // Standard (default): blocked.
        #expect(service.getShieldMode(origin: siteOrigin) == .standard)
        let beforePause = prism_cef_host_evaluate_resource_request(handle, adUrl, sourcePage, "script")
        #expect(beforePause.block == true)

        // Paused: same ad request immediately allowed.
        service.setShieldMode(origin: siteOrigin, mode: .paused)
        #expect(service.getShieldMode(origin: siteOrigin) == .paused)
        let whilePaused = prism_cef_host_evaluate_resource_request(handle, adUrl, sourcePage, "script")
        #expect(whilePaused.block == false)

        // Re-enabled Standard: blocked again.
        service.setShieldMode(origin: siteOrigin, mode: .standard)
        let afterResume = prism_cef_host_evaluate_resource_request(handle, adUrl, sourcePage, "script")
        #expect(afterResume.block == true)

        // Aggressive mode blocks strict third-party fingerprinters.
        let fingerprinterUrl = "https://cdn.fingerprintjs.com/v3/fp.min.js"
        let standardFp = prism_cef_host_evaluate_resource_request(handle, fingerprinterUrl, sourcePage, "script")
        #expect(standardFp.block == false)

        service.setShieldMode(origin: siteOrigin, mode: .aggressive)
        let aggressiveFp = prism_cef_host_evaluate_resource_request(handle, fingerprinterUrl, sourcePage, "script")
        #expect(aggressiveFp.block == true)
    }

    @Test("500 synchronous cross-language OnBeforeResourceLoad calls average < 100us (0.1ms)")
    func crossLanguageOnBeforeResourceLoadLatencyUnder100Microseconds() throws {
        let service = PrismCoreService(dataDir: ":memory:")
        let handle = try #require(makeHost(targetId: "tab-bench"))
        defer { prism_cef_host_destroy(handle) }

        let ctx = Unmanaged.passUnretained(service).toOpaque()
        prism_cef_host_register_request_interceptor(handle, realShieldsInterceptorCallback, ctx)

        let samples: [(url: String, source: String, type: String)] = [
            ("https://googleads.g.doubleclick.net/pagead/ads?id=1", "https://news.example.com/", "script"),
            ("https://www.youtube.com/api/stats/ads?v=xyz", "https://www.youtube.com/watch?v=xyz", "xhr"),
            ("https://example.com/page?utm_source=x&fbclid=y&p=1", "https://example.com/", "main_frame"),
            ("https://cdn.example.com/static/app.bundle.js", "https://example.com/", "script"),
            ("https://www.youtube.com/youtubei/v1/player/heartbeat?live=1", "https://www.youtube.com/watch?v=live", "xhr"),
        ]

        // Warm up caches and branch predictors.
        for i in 0..<25 {
            let s = samples[i % samples.count]
            _ = prism_cef_host_evaluate_resource_request(handle, s.url, s.source, s.type)
        }
        prism_cef_host_reset_request_counters(handle)

        let iterations = 500
        var blockedCount = 0
        var redirectedCount = 0

        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for i in 0..<iterations {
                let s = samples[i % samples.count]
                var d = prism_cef_host_evaluate_resource_request(handle, s.url, s.source, s.type)
                if d.block {
                    blockedCount += 1
                } else if prism_cef_decision_redirect_url(&d).pointee != 0 {
                    redirectedCount += 1
                }
            }
        }

        let totalSeconds =
            Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1e18
        let avgMicroseconds = (totalSeconds * 1_000_000.0) / Double(iterations)

        print(
            String(
                format: "[CefBridge Bench] %d ObjC++->Swift->UniFFI->Rust calls: total=%.3fms avg=%.2fus (blocked=%d redirected=%d)",
                iterations,
                totalSeconds * 1000.0,
                avgMicroseconds,
                blockedCount,
                redirectedCount
            )
        )

        #expect(blockedCount == 200)
        #expect(redirectedCount == 100)
        #expect(prism_cef_host_get_total_request_count(handle) == UInt64(iterations))
        #expect(prism_cef_host_get_blocked_request_count(handle) == UInt64(blockedCount))
        #expect(avgMicroseconds < 100.0)
    }
}
