import Combine
import Foundation
import PrismCoreService

// ============================================================================
// Project Prism for macOS — Generative Page Remodeling Engine
// ============================================================================
// In-place webpage UI remodeling with strict CSS sanitization and one-click
// restoration. Uses isolated `<style data-prism-remodel="1">` and
// `window.__prismRemodelCleanup()` so Prism Shields (`data-prism-cosmetic="1"`)
// and Chrome Extensions (`data-prism-ext-css`) are never disturbed.

/// Supported in-place page remodeling modes.
public enum PageRemodelMode: Equatable, Hashable, Sendable {
    case cleanReader
    case specComparisonCard
    case hideDistractions
    case customInstruction(String)

    public var displayName: String {
        switch self {
        case .cleanReader:
            return "純淨閱讀重排"
        case .specComparisonCard:
            return "規格對比表卡片"
        case .hideDistractions:
            return "隱藏干擾區塊"
        case .customInstruction:
            return "自訂重塑指令"
        }
    }

    public var shortDescription: String {
        switch self {
        case .cleanReader:
            return "隱藏側欄與雜訊，調整單欄寬度與行距便於專注閱讀。"
        case .specComparisonCard:
            return "自動整理頁內規格與價格表格，在頂部置放可收合對比卡片。"
        case .hideDistractions:
            return "一鍵收起浮動彈窗、推播條、側邊推薦與置頂橫幅。"
        case .customInstruction(let instruction):
            return instruction
        }
    }
}

/// Output of `PageRemodelCSSSanitizer` detailing clean CSS and any blocked injection vectors.
public struct PageRemodelSanitizationResult: Equatable, Sendable {
    public let sanitizedCSS: String
    public let rejectedReasons: [String]

    public var isSafe: Bool {
        rejectedReasons.isEmpty && !sanitizedCSS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public init(sanitizedCSS: String, rejectedReasons: [String]) {
        self.sanitizedCSS = sanitizedCSS
        self.rejectedReasons = rejectedReasons
    }
}

/// Strict allowlist-oriented CSS sanitizer blocking script execution, external network
/// loads (`@import`, `url(https://...)`, `url(data:...)`), legacy IE bindings, tag breakout,
/// CSS hex-escape obfuscation, and interference with Prism Shields / Extensions style tags.
public enum PageRemodelCSSSanitizer {
    public static let remodelMarkerAttribute = "data-prism-remodel"

    private static let forbiddenPatterns: [(pattern: String, reason: String)] = [
        (#"<\s*/?\s*style\b"#, "禁止 HTML style 標籤逃逸"),
        (#"<\s*/?\s*script\b"#, "禁止 HTML script 標籤注入"),
        (#"@\s*import\b"#, "禁止 @import 外部樣式載入"),
        (#"@\s*namespace\b"#, "禁止 @namespace 規則"),
        (#"@\s*charset\b"#, "禁止 @charset 規則"),
        (#"javascript\s*:"#, "禁止 javascript: 協定"),
        (#"vbscript\s*:"#, "禁止 vbscript: 協定"),
        (#"expression\s*\("#, "禁止 CSS expression() 執行"),
        (#"behavior\s*:"#, "禁止 behavior: 外部元件載入"),
        (#"-moz-binding\s*:"#, "禁止 -moz-binding 腳本綁定"),
        (#"url\s*\("#, "禁止 url(...) 外部或資料資源載入"),
        (#"image-set\s*\("#, "禁止 image-set(...) 外部圖片載入"),
        (#"\\[0-9a-fA-F]{1,6}"#, "禁止 CSS 十六進位跳脫規避"),
        (#"data-prism-cosmetic"#, "禁止覆寫 Prism Shields 樣式節點"),
        (#"data-prism-ext-css"#, "禁止覆寫擴充功能樣式節點"),
    ]

    /// Strips CSS comments and checks for forbidden vectors; returns sanitized CSS or
    /// lists all rejected reasons if any dangerous construct is detected.
    public static func sanitize(_ rawCSS: String) -> PageRemodelSanitizationResult {
        let strippedFence = IntelligenceJSONHelper.stripCodeFences(from: rawCSS)
        // Strip CSS comments (`/* ... */`) first to defeat comment-splitting bypasses like `ex/**/pression(`.
        let withoutComments = strippedFence.replacingOccurrences(
            of: #"/\*[\s\S]*?\*/"#,
            with: "",
            options: .regularExpression
        )
        // Reject ASCII control chars (except \t, \n, \r).
        let cleanedControl = String(
            withoutComments.unicodeScalars.filter { scalar in
                scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar.value >= 0x20
            }
        )

        var rejectedReasons: [String] = []
        let lowered = cleanedControl.lowercased()

        for check in forbiddenPatterns {
            if let regex = try? NSRegularExpression(pattern: check.pattern, options: [.caseInsensitive]) {
                let range = NSRange(lowered.startIndex..<lowered.endIndex, in: lowered)
                if regex.firstMatch(in: lowered, options: [], range: range) != nil {
                    rejectedReasons.append(check.reason)
                }
            }
        }

        // Also reject raw `@` rules other than safe `@media` and `@supports`.
        if let atRuleRegex = try? NSRegularExpression(pattern: #"@([a-zA-Z_-]+)"#, options: []) {
            let range = NSRange(cleanedControl.startIndex..<cleanedControl.endIndex, in: cleanedControl)
            let matches = atRuleRegex.matches(in: cleanedControl, options: [], range: range)
            let allowedAtRules: Set<String> = ["media", "supports", "keyframes"]
            for match in matches where match.numberOfRanges >= 2 {
                if let nameRange = Range(match.range(at: 1), in: cleanedControl) {
                    let name = cleanedControl[nameRange].lowercased()
                    if !allowedAtRules.contains(name) {
                        let reason = "禁止 @\(name) 規則"
                        if !rejectedReasons.contains(reason) {
                            rejectedReasons.append(reason)
                        }
                    }
                }
            }
        }

        let trimmed = cleanedControl.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            rejectedReasons.append("樣式內容為空")
        }

        if !rejectedReasons.isEmpty {
            return PageRemodelSanitizationResult(sanitizedCSS: "", rejectedReasons: rejectedReasons)
        }

        // Bound maximum CSS size to 32 KB to keep rendering latency low.
        let bounded = trimmed.count > 32_768 ? String(trimmed.prefix(32_768)) : trimmed
        return PageRemodelSanitizationResult(sanitizedCSS: bounded, rejectedReasons: [])
    }

    /// Sanitizes CSS and throws `IntelligenceError.unsafeGeneratedCSS` on any security violation.
    public static func validateOrThrow(_ rawCSS: String) throws -> String {
        let result = sanitize(rawCSS)
        guard result.isSafe else {
            throw IntelligenceError.unsafeGeneratedCSS(reasons: result.rejectedReasons)
        }
        return result.sanitizedCSS
    }
}

/// Complete remodeling payload ready for injection via `CefLiveDebugBridge` (`BP-04`)
/// or direct `Runtime.evaluate`, alongside its exact one-click cleanup script.
public struct PageRemodelPayload: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let mode: PageRemodelMode
    public let url: String
    public let css: String
    public let applyScript: String
    public let cleanupScript: String
    public let summary: String
    public let appliedAt: Date

    public init(
        id: UUID = UUID(),
        mode: PageRemodelMode,
        url: String,
        css: String,
        applyScript: String,
        cleanupScript: String,
        summary: String,
        appliedAt: Date = Date()
    ) {
        self.id = id
        self.mode = mode
        self.url = url
        self.css = css
        self.applyScript = applyScript
        self.cleanupScript = cleanupScript
        self.summary = summary
        self.appliedAt = appliedAt
    }
}

/// Drives deterministic native remodeling modes, AI-generated custom CSS remodeling,
/// strict sanitization, Zero-AI blocking, and one-click restoration.
@MainActor
public final class PageRemodelingEngine: ObservableObject {
    @Published public private(set) var isWorking: Bool = false
    @Published public private(set) var activePayloadsByTarget: [String: PageRemodelPayload] = [:]
    @Published public private(set) var lastErrorMessage: String?

    /// Phase B integration hook mapped to `CefLiveDebugBridge` (`prism_cef_host_apply_remodel_css_and_script`).
    public var onApplyRemodel: (@MainActor (_ targetID: String, _ payload: PageRemodelPayload) async throws -> Bool)?

    /// Phase B integration hook mapped to `CefLiveDebugBridge` (`prism_cef_host_clear_remodel`).
    public var onClearRemodel: (@MainActor (_ targetID: String, _ cleanupScript: String) async throws -> Bool)?

    private let securityGate: IntelligenceSecurityGate
    private let dispatcher: IntelligenceLLMDispatcher

    public init(
        securityGate: IntelligenceSecurityGate = IntelligenceSecurityGate(),
        dispatcher: IntelligenceLLMDispatcher = IntelligenceLLMDispatcher()
    ) {
        self.securityGate = securityGate
        self.dispatcher = dispatcher
    }

    public convenience init(
        coreService: PrismCoreService,
        client: OraAIClient = OraAIClient(),
        configStore: OraAIConfigStore = .shared
    ) {
        self.init(
            securityGate: IntelligenceSecurityGate(coreService: coreService),
            dispatcher: IntelligenceLLMDispatcher(client: client, configStore: configStore)
        )
    }

    /// Returns the currently applied remodeling payload for `targetID`, if any.
    public func activePayload(for targetID: String = DualTargetConstants.activeTabTargetID) -> PageRemodelPayload? {
        activePayloadsByTarget[targetID]
    }

    /// Builds a sanitized `PageRemodelPayload` for any mode without injecting it yet.
    public func buildPayload(
        mode: PageRemodelMode,
        url: String,
        pageContextExcerpt: String = ""
    ) async throws -> PageRemodelPayload {
        try securityGate.assertAllowed(url: url)

        let rawCSS: String
        let extraDOMScript: String
        let summary: String

        switch mode {
        case .cleanReader:
            rawCSS = Self.cleanReaderCSS
            extraDOMScript = ""
            summary = "已套用純淨閱讀重排（單欄置中、移除側欄與干擾區塊）"

        case .specComparisonCard:
            rawCSS = Self.specComparisonCardCSS
            extraDOMScript = Self.specComparisonCardDOMScript
            summary = "已萃取頁內規格與價格並建立就地對比卡片"

        case .hideDistractions:
            rawCSS = Self.hideDistractionsCSS
            extraDOMScript = Self.hideDistractionsDOMScript
            summary = "已隱藏浮動蓋板、側邊推薦與橫幅干擾"

        case .customInstruction(let rawInstruction):
            let instruction = rawInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !instruction.isEmpty else {
                throw IntelligenceError.emptyInput("請輸入欲套用的重塑指令。")
            }
            let generatedCSS = try await requestCustomRemodelCSS(
                instruction: instruction,
                url: url,
                pageContextExcerpt: pageContextExcerpt
            )
            rawCSS = generatedCSS
            extraDOMScript = ""
            summary = "已依指令套用重塑樣式：\(String(instruction.prefix(48)))"
        }

        let cleanCSS = try PageRemodelCSSSanitizer.validateOrThrow(rawCSS)
        let applyScript = Self.makeApplyScript(css: cleanCSS, extraDOMScript: extraDOMScript)
        let cleanupScript = Self.cleanupScript

        return PageRemodelPayload(
            mode: mode,
            url: url,
            css: cleanCSS,
            applyScript: applyScript,
            cleanupScript: cleanupScript,
            summary: summary
        )
    }

    /// Builds and applies a remodeling mode to `targetID`.
    @discardableResult
    public func apply(
        mode: PageRemodelMode,
        url: String,
        targetID: String = DualTargetConstants.activeTabTargetID,
        pageContextExcerpt: String = ""
    ) async throws -> PageRemodelPayload {
        isWorking = true
        lastErrorMessage = nil
        defer { isWorking = false }

        do {
            let payload = try await buildPayload(
                mode: mode,
                url: url,
                pageContextExcerpt: pageContextExcerpt
            )
            if let onApplyRemodel {
                let applied = try await onApplyRemodel(targetID, payload)
                guard applied else {
                    throw IntelligenceError.executionFailed("頁面尚未就緒，無法套用重塑樣式。")
                }
            }
            activePayloadsByTarget[targetID] = payload
            return payload
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    /// One-click restoration removing `<style data-prism-remodel="1">` and all remodel DOM nodes.
    @discardableResult
    public func restoreOriginal(
        targetID: String = DualTargetConstants.activeTabTargetID
    ) async throws -> Bool {
        isWorking = true
        lastErrorMessage = nil
        defer { isWorking = false }

        do {
            if let onClearRemodel {
                _ = try await onClearRemodel(targetID, Self.cleanupScript)
            }
            activePayloadsByTarget.removeValue(forKey: targetID)
            return true
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    public func dismissError() {
        lastErrorMessage = nil
    }

    // MARK: - Real LLM Custom CSS Generation

    private func requestCustomRemodelCSS(
        instruction: String,
        url: String,
        pageContextExcerpt: String
    ) async throws -> String {
        let clippedContext = String(pageContextExcerpt.prefix(2_500))
        let systemPrompt = """
        你是安全網頁版面重塑引擎，負責將使用者指令轉成乾淨、局部生效的純 CSS。
        嚴格規則：
        1. 僅輸出合法 CSS，不加解釋或 Markdown 敘述。
        2. 絕對不可使用 @import、url(...)、expression()、javascript:、behavior:、-moz-binding 或任何外部資源。
        3. 絕對不可操作 data-prism-cosmetic 或 data-prism-ext-css 節點。
        """
        let userPrompt = """
        目標頁面：\(url)
        使用者指令：\(instruction)
        頁面摘錄：
        \(clippedContext.isEmpty ? "(無摘錄，請使用通用語意選取器如 main, article, aside, header, footer, table)" : clippedContext)
        """
        let response = try await dispatcher.send(
            messages: [
                OraAIMessage(role: .system, content: systemPrompt),
                OraAIMessage(role: .user, content: userPrompt),
            ],
            temperature: 0.2,
            maxTokens: 1024
        )
        return response.content
    }

    // MARK: - Isolated Injection & Cleanup Scripts (Never Touches Prism Shields or Extensions)

    /// Universal cleanup script removing only `data-prism-remodel="1"` nodes.
    public static let cleanupScript: String = """
    (function(){
      if (typeof window.__prismRemodelCleanup === "function") {
        try { window.__prismRemodelCleanup(); } catch (_) {}
      }
      var nodes = document.querySelectorAll('[data-prism-remodel="1"]');
      for (var i = 0; i < nodes.length; i++) {
        if (nodes[i] && nodes[i].parentNode) { nodes[i].parentNode.removeChild(nodes[i]); }
      }
      if (document.documentElement) {
        document.documentElement.removeAttribute('data-prism-remodel-active');
      }
      return { cleared: nodes.length };
    })();
    """

    /// Wraps sanitized CSS and optional isolated DOM helper into a safe, idempotent IIFE.
    public static func makeApplyScript(css: String, extraDOMScript: String = "") -> String {
        let payloadLiteral = IntelligenceJSONHelper.encodeJSONLiteral(["css": css])
        return """
        (function(payload){
          if (typeof document === "undefined" || !document.documentElement) { return { applied: false }; }
          if (typeof window.__prismRemodelCleanup === "function") {
            try { window.__prismRemodelCleanup(); } catch (_) {}
          }
          var stale = document.querySelectorAll('[data-prism-remodel="1"]');
          for (var i = 0; i < stale.length; i++) {
            if (stale[i].parentNode) { stale[i].parentNode.removeChild(stale[i]); }
          }
          var styleEl = document.createElement('style');
          styleEl.setAttribute('data-prism-remodel', '1');
          styleEl.textContent = payload.css;
          (document.head || document.documentElement).appendChild(styleEl);
          document.documentElement.setAttribute('data-prism-remodel-active', '1');
          window.__prismRemodelCleanup = function() {
            var els = document.querySelectorAll('[data-prism-remodel="1"]');
            for (var j = 0; j < els.length; j++) {
              if (els[j].parentNode) { els[j].parentNode.removeChild(els[j]); }
            }
            if (document.documentElement) {
              document.documentElement.removeAttribute('data-prism-remodel-active');
            }
          };
          \(extraDOMScript)
          return { applied: true };
        })(\(payloadLiteral));
        """
    }

    // MARK: - Built-in Native Remodel Presets

    public static let cleanReaderCSS: String = """
    html[data-prism-remodel-active="1"] body {
      max-width: 780px !important;
      margin: 0 auto !important;
      padding: 28px 24px 64px 24px !important;
      line-height: 1.78 !important;
      font-size: 17px !important;
    }
    html[data-prism-remodel-active="1"] aside,
    html[data-prism-remodel-active="1"] nav,
    html[data-prism-remodel-active="1"] footer,
    html[data-prism-remodel-active="1"] [role="complementary"],
    html[data-prism-remodel-active="1"] [role="banner"],
    html[data-prism-remodel-active="1"] [class*="sidebar"],
    html[data-prism-remodel-active="1"] [class*="newsletter"],
    html[data-prism-remodel-active="1"] [class*="promo"],
    html[data-prism-remodel-active="1"] [class*="related"] {
      display: none !important;
    }
    html[data-prism-remodel-active="1"] main,
    html[data-prism-remodel-active="1"] article {
      width: 100% !important;
      max-width: 100% !important;
      margin: 0 auto !important;
      float: none !important;
    }
    html[data-prism-remodel-active="1"] img,
    html[data-prism-remodel-active="1"] video {
      max-width: 100% !important;
      height: auto !important;
    }
    """

    public static let specComparisonCardCSS: String = """
    #prism-remodel-spec-card {
      position: relative !important;
      margin: 16px auto 24px auto !important;
      max-width: 960px !important;
      padding: 16px 20px !important;
      border-radius: 12px !important;
      border: 1px solid rgba(120, 128, 150, 0.35) !important;
      background: rgba(248, 249, 252, 0.98) !important;
      color: #1b1d24 !important;
      font-family: -apple-system, BlinkMacSystemFont, sans-serif !important;
      font-size: 13.5px !important;
      box-shadow: 0 6px 20px rgba(0, 0, 0, 0.08) !important;
      z-index: 2147483000 !important;
    }
    @media (prefers-color-scheme: dark) {
      #prism-remodel-spec-card {
        background: rgba(28, 30, 36, 0.98) !important;
        color: #f1f3f8 !important;
        border-color: rgba(255, 255, 255, 0.16) !important;
      }
    }
    #prism-remodel-spec-card table {
      width: 100% !important;
      border-collapse: collapse !important;
      margin-top: 10px !important;
    }
    #prism-remodel-spec-card th,
    #prism-remodel-spec-card td {
      text-align: left !important;
      padding: 7px 10px !important;
      border-bottom: 1px solid rgba(128, 134, 150, 0.22) !important;
    }
    """

    private static let specComparisonCardDOMScript: String = """
    (function(){
      var rows = [];
      var tables = document.querySelectorAll('table');
      for (var t = 0; t < tables.length && rows.length < 18; t++) {
        var trs = tables[t].querySelectorAll('tr');
        for (var r = 0; r < trs.length && rows.length < 18; r++) {
          var cells = trs[r].querySelectorAll('th, td');
          if (cells.length >= 2) {
            var k = (cells[0].innerText || '').trim();
            var v = (cells[1].innerText || '').trim();
            if (k && v && k.length <= 48 && v.length <= 160) { rows.push([k, v]); }
          }
        }
      }
      if (rows.length === 0) {
        var dts = document.querySelectorAll('dt');
        for (var d = 0; d < dts.length && rows.length < 18; d++) {
          var dd = dts[d].nextElementSibling;
          if (dd && dd.tagName === 'DD') {
            var dk = (dts[d].innerText || '').trim();
            var dv = (dd.innerText || '').trim();
            if (dk && dv) { rows.push([dk, dv]); }
          }
        }
      }
      if (rows.length === 0) { return; }
      var card = document.createElement('section');
      card.id = 'prism-remodel-spec-card';
      card.setAttribute('data-prism-remodel', '1');
      var heading = document.createElement('div');
      heading.style.fontWeight = '600';
      heading.textContent = '規格摘要表（Prism 重塑）';
      card.appendChild(heading);
      var table = document.createElement('table');
      var tbody = document.createElement('tbody');
      for (var i = 0; i < rows.length; i++) {
        var tr = document.createElement('tr');
        var th = document.createElement('th');
        th.textContent = rows[i][0];
        var td = document.createElement('td');
        td.textContent = rows[i][1];
        tr.appendChild(th);
        tr.appendChild(td);
        tbody.appendChild(tr);
      }
      table.appendChild(tbody);
      card.appendChild(table);
      if (document.body) { document.body.insertBefore(card, document.body.firstChild); }
    })();
    """

    public static let hideDistractionsCSS: String = """
    html[data-prism-remodel-active="1"] [class*="popup"],
    html[data-prism-remodel-active="1"] [class*="modal-backdrop"],
    html[data-prism-remodel-active="1"] [class*="sticky-banner"],
    html[data-prism-remodel-active="1"] [class*="floating-cta"],
    html[data-prism-remodel-active="1"] [class*="cookie-banner"],
    html[data-prism-remodel-active="1"] [class*="subscribe-bar"],
    html[data-prism-remodel-active="1"] [class*="recommend-rail"],
    html[data-prism-remodel-active="1"] [aria-label*="advertisement"],
    html[data-prism-remodel-active="1"] [id*="floating-banner"] {
      display: none !important;
      visibility: hidden !important;
    }
    html[data-prism-remodel-active="1"] body {
      overflow: auto !important;
    }
    """

    private static let hideDistractionsDOMScript: String = """
    (function(){
      var fixed = document.querySelectorAll('div, section, aside');
      for (var i = 0; i < fixed.length; i++) {
        var el = fixed[i];
        if (el.getAttribute('data-prism-remodel') === '1') { continue; }
        var style = window.getComputedStyle(el);
        if (style && style.position === 'fixed') {
          var rect = el.getBoundingClientRect();
          if (rect.height > 40 && rect.height < window.innerHeight * 0.45 && rect.top > window.innerHeight * 0.55) {
            el.setAttribute('data-prism-remodel-hidden', '1');
            el.style.setProperty('display', 'none', 'important');
          }
        }
      }
      var prevCleanup = window.__prismRemodelCleanup;
      window.__prismRemodelCleanup = function() {
        var hidden = document.querySelectorAll('[data-prism-remodel-hidden="1"]');
        for (var k = 0; k < hidden.length; k++) {
          hidden[k].style.removeProperty('display');
          hidden[k].removeAttribute('data-prism-remodel-hidden');
        }
        if (typeof prevCleanup === 'function') { prevCleanup(); }
      };
    })();
    """
}
