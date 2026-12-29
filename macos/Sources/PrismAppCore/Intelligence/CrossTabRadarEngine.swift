import Combine
import Foundation
import PrismCoreService

// ============================================================================
// Project Prism for macOS — Cross-Tab Contradiction Radar & Dark Pattern X-Ray
// ============================================================================
// 1. Cross-Tab Contradiction Radar: reads multiple non-Zero-AI tabs, runs
//    deterministic structured extraction (price/currency, fees, specs, dates),
//    cross-checks discrepancies, optionally runs real `OraAIClient` deep review,
//    and attaches clickable `[分頁來源]` references.
// 2. Dark Pattern X-Ray: fast bilingual detector (fake countdown timers,
//    pre-checked add-ons, auto-renewal / hard-to-cancel traps, hidden fees,
//    confirmshaming) with optional real `OraAIClient` review and toggleable
//    isolated `data-prism-xray="1"` page highlight overlay scripts.

// MARK: - Cross-Tab Contradiction Radar Models

/// Lightweight snapshot of a single browser tab participating in cross-tab radar analysis.
public struct TabDocumentSnapshot: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { targetID }

    public let targetID: String
    public let targetKind: TargetKind
    public let title: String
    public let url: String
    public let content: String

    public init(
        targetID: String,
        targetKind: TargetKind = .mainTab,
        title: String,
        url: String,
        content: String
    ) {
        self.targetID = targetID
        self.targetKind = targetKind
        self.title = title
        self.url = url
        self.content = content
    }
}

/// Clickable tab source pointer allowing one-click tab activation and excerpt highlight.
public struct CrossTabSourceRef: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let targetID: String
    public let targetKind: TargetKind
    public let title: String
    public let url: String
    public let excerpt: String

    public init(
        id: String = UUID().uuidString,
        targetID: String,
        targetKind: TargetKind = .mainTab,
        title: String,
        url: String,
        excerpt: String
    ) {
        self.id = id
        self.targetID = targetID
        self.targetKind = targetKind
        self.title = title
        self.url = url
        self.excerpt = excerpt
    }

    public var badgeLabel: String {
        let shortTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if shortTitle.isEmpty {
            return "[\(targetID)]"
        }
        return "[\(String(shortTitle.prefix(18)))]"
    }
}

public enum RadarFactCategory: String, CaseIterable, Sendable, Equatable, Hashable {
    case price
    case fee
    case spec
    case date
    case claim

    public var displayName: String {
        switch self {
        case .price:
            return "價格差異"
        case .fee:
            return "費用與條款"
        case .spec:
            return "規格數值"
        case .date:
            return "日期與期限"
        case .claim:
            return "敘述矛盾"
        }
    }
}

public enum RadarRiskSeverity: String, CaseIterable, Comparable, Sendable, Equatable, Hashable {
    case low
    case medium
    case high

    private var sortRank: Int {
        switch self {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        }
    }

    public static func < (lhs: RadarRiskSeverity, rhs: RadarRiskSeverity) -> Bool {
        lhs.sortRank < rhs.sortRank
    }

    public var displayName: String {
        switch self {
        case .high: return "高風險"
        case .medium: return "中風險"
        case .low: return "提醒"
        }
    }
}

/// Structured fact extracted deterministically from a tab before cross-comparison.
public struct ExtractedFactClaim: Equatable, Sendable {
    public let category: RadarFactCategory
    public let normalizedKey: String
    public let topicLabel: String
    public let displayValue: String
    public let numericValue: Double?
    public let unit: String?
    public let source: CrossTabSourceRef

    public init(
        category: RadarFactCategory,
        normalizedKey: String,
        topicLabel: String,
        displayValue: String,
        numericValue: Double? = nil,
        unit: String? = nil,
        source: CrossTabSourceRef
    ) {
        self.category = category
        self.normalizedKey = normalizedKey
        self.topicLabel = topicLabel
        self.displayValue = displayValue
        self.numericValue = numericValue
        self.unit = unit
        self.source = source
    }
}

/// One detected discrepancy or contradiction across two or more tabs.
public struct CrossTabContradictionFinding: Identifiable, Equatable, Sendable {
    public let id: String
    public let category: RadarFactCategory
    public let topic: String
    public let severity: RadarRiskSeverity
    public let summary: String
    public let sources: [CrossTabSourceRef]
    public let fromLLM: Bool

    public init(
        id: String = UUID().uuidString,
        category: RadarFactCategory,
        topic: String,
        severity: RadarRiskSeverity,
        summary: String,
        sources: [CrossTabSourceRef],
        fromLLM: Bool = false
    ) {
        self.id = id
        self.category = category
        self.topic = topic
        self.severity = severity
        self.summary = summary
        self.sources = sources
        self.fromLLM = fromLLM
    }
}

/// Deliverable produced by Cross-Tab Contradiction Radar.
public struct CrossTabRadarReport: Equatable, Sendable {
    public let analyzedTabs: [TabDocumentSnapshot]
    public let skippedZeroAiURLs: [String]
    public let extractedFacts: [ExtractedFactClaim]
    public let findings: [CrossTabContradictionFinding]
    public let llmDeepAnalysisNote: String?
    public let generatedAt: Date

    public init(
        analyzedTabs: [TabDocumentSnapshot],
        skippedZeroAiURLs: [String],
        extractedFacts: [ExtractedFactClaim],
        findings: [CrossTabContradictionFinding],
        llmDeepAnalysisNote: String? = nil,
        generatedAt: Date = Date()
    ) {
        self.analyzedTabs = analyzedTabs
        self.skippedZeroAiURLs = skippedZeroAiURLs
        self.extractedFacts = extractedFacts
        self.findings = findings
        self.llmDeepAnalysisNote = llmDeepAnalysisNote
        self.generatedAt = generatedAt
    }
}

// MARK: - Dark Pattern X-Ray Models

public enum DarkPatternCategory: String, CaseIterable, Sendable, Equatable, Hashable {
    case fakeCountdown
    case precheckedAddon
    case autoRenewalTrap
    case hiddenFees
    case confirmshaming

    public var displayName: String {
        switch self {
        case .fakeCountdown:
            return "假倒數計時器"
        case .precheckedAddon:
            return "預先勾選加購"
        case .autoRenewalTrap:
            return "自動續約／難取消"
        case .hiddenFees:
            return "隱藏手續費"
        case .confirmshaming:
            return "羞辱拒絕話術"
        }
    }

    public var symbolName: String {
        switch self {
        case .fakeCountdown:
            return "timer"
        case .precheckedAddon:
            return "checkmark.square.fill"
        case .autoRenewalTrap:
            return "arrow.triangle.2.circlepath"
        case .hiddenFees:
            return "dollarsign.circle"
        case .confirmshaming:
            return "exclamationmark.bubble"
        }
    }
}

/// One detected dark pattern risk item on a webpage.
public struct DarkPatternFinding: Identifiable, Equatable, Sendable {
    public let id: String
    public let category: DarkPatternCategory
    public let severity: RadarRiskSeverity
    public let title: String
    public let evidenceExcerpt: String
    public let detail: String
    public let fromLLM: Bool

    public init(
        id: String = UUID().uuidString,
        category: DarkPatternCategory,
        severity: RadarRiskSeverity,
        title: String,
        evidenceExcerpt: String,
        detail: String,
        fromLLM: Bool = false
    ) {
        self.id = id
        self.category = category
        self.severity = severity
        self.title = title
        self.evidenceExcerpt = evidenceExcerpt
        self.detail = detail
        self.fromLLM = fromLLM
    }
}

/// Complete Dark Pattern X-Ray inspection result with isolated page overlay scripts.
public struct DarkPatternXRayReport: Equatable, Sendable {
    public let url: String
    public let title: String
    public let findings: [DarkPatternFinding]
    public let highlightScript: String
    public let cleanupScript: String
    public let scannedAt: Date

    public var highestSeverity: RadarRiskSeverity? {
        findings.map(\.severity).max()
    }

    public init(
        url: String,
        title: String,
        findings: [DarkPatternFinding],
        highlightScript: String,
        cleanupScript: String,
        scannedAt: Date = Date()
    ) {
        self.url = url
        self.title = title
        self.findings = findings
        self.highlightScript = highlightScript
        self.cleanupScript = cleanupScript
        self.scannedAt = scannedAt
    }
}

// MARK: - Deterministic Extractors & Detectors

/// Fast deterministic structured extractor for cross-tab factual comparison.
public enum CrossTabFactExtractor {
    public static func extractFacts(from tab: TabDocumentSnapshot) -> [ExtractedFactClaim] {
        var claims: [ExtractedFactClaim] = []
        let lines = tab.content
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for line in lines {
            claims.append(contentsOf: extractPrices(in: line, tab: tab))
            claims.append(contentsOf: extractFeeStatements(in: line, tab: tab))
            claims.append(contentsOf: extractSpecs(in: line, tab: tab))
            claims.append(contentsOf: extractDates(in: line, tab: tab))
        }
        return claims
    }

    private static func extractPrices(in line: String, tab: TabDocumentSnapshot) -> [ExtractedFactClaim] {
        // Skip fee-specific lines so shipping/service fees are compared under `.fee` rather than base `.price`.
        let lower = line.lowercased()
        let isFeeLine = ["運費", "手續費", "清潔費", "服務費", "稅費", "shipping", "service fee", "handling fee", "cleaning fee", "processing fee"]
            .contains(where: { lower.contains($0) })
        if isFeeLine {
            return []
        }

        let patterns: [(regex: String, currency: String)] = [
            (#"(?:NT\$|TWD)\s*([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+(?:\.[0-9]{1,2})?)"#, "TWD"),
            (#"(?:US\$|USD|\$)\s*([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+(?:\.[0-9]{1,2})?)"#, "USD"),
            (#"(?:JPY|¥)\s*([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)"#, "JPY"),
            (#"(?:EUR|€)\s*([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+(?:\.[0-9]{1,2})?)"#, "EUR"),
            (#"([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)\s*元"#, "TWD"),
        ]

        var results: [ExtractedFactClaim] = []
        var seen = Set<String>()

        for entry in patterns {
            guard let regex = try? NSRegularExpression(pattern: entry.regex, options: [.caseInsensitive]) else {
                continue
            }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            let matches = regex.matches(in: line, options: [], range: range)
            for match in matches where match.numberOfRanges >= 2 {
                guard let numRange = Range(match.range(at: 1), in: line),
                      let fullRange = Range(match.range(at: 0), in: line)
                else { continue }
                let rawNumber = line[numRange].replacingOccurrences(of: ",", with: "")
                guard let value = Double(rawNumber), value > 0 else { continue }
                let dedupeKey = "\(entry.currency):\(rawNumber)"
                guard seen.insert(dedupeKey).inserted else { continue }

                let source = CrossTabSourceRef(
                    targetID: tab.targetID,
                    targetKind: tab.targetKind,
                    title: tab.title,
                    url: tab.url,
                    excerpt: String(line.prefix(140))
                )
                results.append(
                    ExtractedFactClaim(
                        category: .price,
                        normalizedKey: "price:\(entry.currency)",
                        topicLabel: "價格（\(entry.currency)）",
                        displayValue: String(line[fullRange]),
                        numericValue: value,
                        unit: entry.currency,
                        source: source
                    )
                )
            }
        }
        return results
    }

    private static func extractFeeStatements(in line: String, tab: TabDocumentSnapshot) -> [ExtractedFactClaim] {
        let lower = line.lowercased()
        let feeTopics: [(key: String, label: String, keywords: [String])] = [
            ("fee:shipping", "運費條件", ["運費", "免運", "shipping", "free shipping", "delivery fee"]),
            ("fee:service", "服務／手續費", ["手續費", "服務費", "平台費", "清潔費", "service fee", "processing fee", "cleaning fee", "handling fee"]),
            ("fee:tax", "稅費標示", ["含稅", "未稅", "稅金", "稅費", "tax included", "plus tax", "excluding tax"]),
        ]

        var results: [ExtractedFactClaim] = []
        for topic in feeTopics {
            guard topic.keywords.contains(where: { lower.contains($0) }) else { continue }
            let isFree = ["免運", "免費", "含稅", "0元", "free shipping", "no fee", "tax included", "$0"]
                .contains(where: { lower.contains($0) })
            let amount = extractFirstAmount(in: line)
            let display: String
            if let amount {
                display = "\(String(format: "%.0f", amount))（\(String(line.prefix(40)))）"
            } else if isFree {
                display = "免費／已含（\(String(line.prefix(40)))）"
            } else {
                display = "另計／需付費（\(String(line.prefix(40)))）"
            }

            let source = CrossTabSourceRef(
                targetID: tab.targetID,
                targetKind: tab.targetKind,
                title: tab.title,
                url: tab.url,
                excerpt: String(line.prefix(140))
            )
            results.append(
                ExtractedFactClaim(
                    category: .fee,
                    normalizedKey: topic.key,
                    topicLabel: topic.label,
                    displayValue: display,
                    numericValue: amount ?? (isFree ? 0.0 : -1.0),
                    unit: isFree ? "FREE" : "CHARGED",
                    source: source
                )
            )
        }
        return results
    }

    private static func extractSpecs(in line: String, tab: TabDocumentSnapshot) -> [ExtractedFactClaim] {
        let specRegexes: [(key: String, label: String, unit: String, pattern: String)] = [
            ("spec:memory_gb", "記憶體容量", "GB", #"(?:RAM|記憶體|Memory)[^0-9]{0,12}([0-9]+(?:\.[0-9]+)?)\s*GB"#),
            ("spec:storage_gb", "儲存容量", "GB", #"(?:SSD|NVMe|儲存容量|硬碟容量|儲存空間|儲存|硬碟|Storage)[^0-9]{0,12}([0-9]+(?:\.[0-9]+)?)\s*(GB|TB)"#),
            ("spec:refresh_hz", "螢幕更新率", "Hz", #"([0-9]{2,3})\s*Hz"#),
            ("spec:battery_mah", "電池容量", "mAh", #"([0-9]{3,5})\s*mAh"#),
            ("spec:warranty_yr", "保固期限", "年", #"(?:保固|Warranty)[^0-9]{0,10}([0-9]+)\s*(?:年|years?|yr)"#),
            ("spec:power_w", "充電／功耗", "W", #"([0-9]{2,4})\s*W\b"#),
        ]

        var results: [ExtractedFactClaim] = []
        for spec in specRegexes {
            guard let regex = try? NSRegularExpression(pattern: spec.pattern, options: [.caseInsensitive]) else {
                continue
            }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = regex.firstMatch(in: line, options: [], range: range),
                  match.numberOfRanges >= 2,
                  let valRange = Range(match.range(at: 1), in: line),
                  var number = Double(line[valRange])
            else { continue }

            var resolvedUnit = spec.unit
            if spec.key == "spec:storage_gb",
               match.numberOfRanges >= 3,
               let unitRange = Range(match.range(at: 2), in: line)
            {
                let rawUnit = line[unitRange].uppercased()
                if rawUnit == "TB" {
                    number *= 1024
                    resolvedUnit = "GB"
                }
            }

            let source = CrossTabSourceRef(
                targetID: tab.targetID,
                targetKind: tab.targetKind,
                title: tab.title,
                url: tab.url,
                excerpt: String(line.prefix(140))
            )
            let formattedVal = number.truncatingRemainder(dividingBy: 1) == 0
                ? "\(Int(number)) \(resolvedUnit)"
                : String(format: "%.1f %@", number, resolvedUnit)

            results.append(
                ExtractedFactClaim(
                    category: .spec,
                    normalizedKey: spec.key,
                    topicLabel: spec.label,
                    displayValue: formattedVal,
                    numericValue: number,
                    unit: resolvedUnit,
                    source: source
                )
            )
        }
        return results
    }

    private static func extractDates(in line: String, tab: TabDocumentSnapshot) -> [ExtractedFactClaim] {
        let lower = line.lowercased()
        let dateContextKeywords = ["截止", "出貨", "到期", "開賣", "活動", "保固", "deadline", "release", "shipping", "expires", "until"]
        guard dateContextKeywords.contains(where: { lower.contains($0) }) else {
            return []
        }

        guard let regex = try? NSRegularExpression(pattern: #"(20[2-3][0-9][-/](?:0?[1-9]|1[0-2])[-/](?:0?[1-9]|[12][0-9]|3[01]))"#) else {
            return []
        }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, options: [], range: range),
              let dateRange = Range(match.range(at: 1), in: line)
        else { return [] }

        let normalizedDate = line[dateRange].replacingOccurrences(of: "/", with: "-")
        let source = CrossTabSourceRef(
            targetID: tab.targetID,
            targetKind: tab.targetKind,
            title: tab.title,
            url: tab.url,
            excerpt: String(line.prefix(140))
        )
        return [
            ExtractedFactClaim(
                category: .date,
                normalizedKey: "date:event",
                topicLabel: "關鍵日期／期限",
                displayValue: normalizedDate,
                numericValue: nil,
                unit: "DATE",
                source: source
            ),
        ]
    }

    private static func extractFirstAmount(in line: String) -> Double? {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?:NT\$|TWD|US\$|USD|\$|¥|€)?\s*([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+(?:\.[0-9]{1,2})?)\s*(?:元|USD|TWD)?"#
        ) else {
            return nil
        }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, options: [], range: range),
              match.numberOfRanges >= 2,
              let numRange = Range(match.range(at: 1), in: line)
        else { return nil }
        return Double(line[numRange].replacingOccurrences(of: ",", with: ""))
    }

    /// Cross-compares facts extracted across multiple tabs and surfaces concrete discrepancies.
    public static func detectContradictions(from facts: [ExtractedFactClaim]) -> [CrossTabContradictionFinding] {
        let grouped = Dictionary(grouping: facts, by: \.normalizedKey)
        var findings: [CrossTabContradictionFinding] = []

        for (_, group) in grouped {
            // Keep first representative claim per distinct tab for this key.
            var byTab: [String: ExtractedFactClaim] = [:]
            var orderedTabs: [String] = []
            for claim in group {
                if byTab[claim.source.targetID] == nil {
                    byTab[claim.source.targetID] = claim
                    orderedTabs.append(claim.source.targetID)
                }
            }
            guard orderedTabs.count >= 2 else { continue }
            let distinctClaims = orderedTabs.compactMap { byTab[$0] }
            guard let first = distinctClaims.first else { continue }

            switch first.category {
            case .price:
                let values = distinctClaims.compactMap(\.numericValue)
                guard let minVal = values.min(), let maxVal = values.max(), maxVal > minVal else { continue }
                let diff = maxVal - minVal
                let ratio = minVal > 0 ? (diff / minVal) : 1.0
                let severity: RadarRiskSeverity = ratio >= 0.08 ? .high : .medium
                let detailParts = distinctClaims.map { "\($0.source.badgeLabel) \($0.displayValue)" }
                let summary = "\(first.topicLabel)跨分頁不一致：\(detailParts.joined(separator: " vs "))（價差 \(String(format: "%.0f", diff)) \(first.unit ?? "")）"
                findings.append(
                    CrossTabContradictionFinding(
                        category: .price,
                        topic: first.topicLabel,
                        severity: severity,
                        summary: summary,
                        sources: distinctClaims.map(\.source)
                    )
                )

            case .fee:
                let units = Set(distinctClaims.compactMap(\.unit))
                let numericSet = Set(distinctClaims.compactMap { $0.numericValue.map { Int($0.rounded()) } })
                if units.count > 1 || numericSet.count > 1 {
                    let detailParts = distinctClaims.map { "\($0.source.badgeLabel) \($0.displayValue)" }
                    let severity: RadarRiskSeverity = units.contains("FREE") && units.contains("CHARGED") ? .high : .medium
                    findings.append(
                        CrossTabContradictionFinding(
                            category: .fee,
                            topic: first.topicLabel,
                            severity: severity,
                            summary: "\(first.topicLabel)條件衝突：\(detailParts.joined(separator: " vs "))",
                            sources: distinctClaims.map(\.source)
                        )
                    )
                }

            case .spec:
                let numericSet = Set(distinctClaims.compactMap { $0.numericValue.map { String(format: "%.2f", $0) } })
                guard numericSet.count > 1 else { continue }
                let detailParts = distinctClaims.map { "\($0.source.badgeLabel) \($0.displayValue)" }
                findings.append(
                    CrossTabContradictionFinding(
                        category: .spec,
                        topic: first.topicLabel,
                        severity: .high,
                        summary: "\(first.topicLabel)記載矛盾：\(detailParts.joined(separator: " vs "))",
                        sources: distinctClaims.map(\.source)
                    )
                )

            case .date:
                let uniqueDates = Set(distinctClaims.map(\.displayValue))
                guard uniqueDates.count > 1 else { continue }
                let detailParts = distinctClaims.map { "\($0.source.badgeLabel) \($0.displayValue)" }
                findings.append(
                    CrossTabContradictionFinding(
                        category: .date,
                        topic: first.topicLabel,
                        severity: .medium,
                        summary: "\(first.topicLabel)跨分頁不同：\(detailParts.joined(separator: " vs "))",
                        sources: distinctClaims.map(\.source)
                    )
                )

            case .claim:
                break
            }
        }

        return findings.sorted { lhs, rhs in
            if lhs.severity != rhs.severity {
                return lhs.severity > rhs.severity
            }
            return lhs.topic < rhs.topic
        }
    }
}

/// Fast deterministic Dark Pattern X-Ray rule engine & isolated DOM highlighter.
public enum DarkPatternXRayDetector {
    public static let xrayMarkerAttribute = "data-prism-xray"

    /// Scans webpage text and/or raw HTML markup for deceptive UI / checkout dark patterns.
    public static func detect(
        textContent: String,
        htmlContent: String = ""
    ) -> [DarkPatternFinding] {
        let combined = htmlContent.isEmpty
            ? textContent
            : "\(textContent)\n\(htmlContent)"
        let lines = combined
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var findings: [DarkPatternFinding] = []
        var seenCategories: Set<String> = []

        // 1. Fake Countdown Timers
        if let excerpt = matchFirstLine(
            in: lines,
            pattern: #"(?:限時倒數|優惠倒數|僅剩|即將結束|倒數計時|offer\s+expires\s+in|limited\s+time\s+(?:left|offer)|hurry[!,\s]+only|countdown)[^\n]{0,80}(?:[0-9]{1,2}:[0-9]{2}|分鐘|秒|mins?|secs?|hours?)"#
        ) ?? matchFirstLine(
            in: lines,
            pattern: #"(?:class|id)\s*=\s*["'][^"']*(?:fake-?timer|urgency-?timer|countdown-?banner)[^"']*["']"#
        ) {
            if seenCategories.insert("fakeCountdown").inserted {
                findings.append(
                    DarkPatternFinding(
                        category: .fakeCountdown,
                        severity: .high,
                        title: "疑似製造緊迫感的倒數計時器",
                        evidenceExcerpt: cleanSnippet(excerpt),
                        detail: "頁面出現短時間倒數優惠文案，常見於重新整理即重置的緊迫感催單設計。"
                    )
                )
            }
        }

        // 2. Pre-checked Add-ons (HTML `<input type="checkbox" ... checked>` or Markdown `[x]`/`☑` + add-on keywords)
        let addonKeywords = #"(?:加購|保險|延長保固|加值服務|保障方案|優先出貨|保護計畫|訂閱電子報|protection\s+plan|travel\s+insurance|extended\s+warranty|add-?on|priority\s+support|trip\s+protection|newsletter|bundle)"#
        if let htmlChecked = matchFirstSubstring(
            in: combined,
            pattern: #"<input\b[^>]*type\s*=\s*["']?checkbox["']?[^>]*\bchecked\b[^>]*>[^<\n]{0,120}"# + addonKeywords
        ) ?? matchFirstSubstring(
            in: combined,
            pattern: addonKeywords + #"[^<\n]{0,80}<input\b[^>]*type\s*=\s*["']?checkbox["']?[^>]*\bchecked\b"#
        ) ?? matchFirstLine(
            in: lines,
            pattern: #"(?:\[[xX]\]|☑|✓|已預設勾選|預先勾選|pre-?selected|pre-?checked)[^\n]{0,100}"# + addonKeywords
        ) {
            if seenCategories.insert("precheckedAddon").inserted {
                findings.append(
                    DarkPatternFinding(
                        category: .precheckedAddon,
                        severity: .high,
                        title: "偵測到預先勾選的加購或加值項目",
                        evidenceExcerpt: cleanSnippet(htmlChecked),
                        detail: "結帳或表單預設勾選了額外付費／加值選項，送出前請確認是否需要取消勾選。"
                    )
                )
            }
        }

        // 3. Auto-renewal / Hard-to-cancel traps
        if let renewal = matchFirstLine(
            in: lines,
            pattern: #"(?:自動續約|自動續訂|自動扣款|到期自動|取消須致電|致電客服取消|電話取消|書面申請取消|不可退款|auto-?renew(?:al|s|ing)?|automatically\s+renew|call\s+to\s+cancel|cancel\s+by\s+phone|non-?refundable\s+subscription|recurring\s+charge)"#
        ) {
            if seenCategories.insert("autoRenewalTrap").inserted {
                findings.append(
                    DarkPatternFinding(
                        category: .autoRenewalTrap,
                        severity: .high,
                        title: "自動續約或高阻力取消條款",
                        evidenceExcerpt: cleanSnippet(renewal),
                        detail: "條款包含到期自動扣款或限制線上退訂條件，建議先確認續費週期與取消路徑。"
                    )
                )
            }
        }

        // 4. Hidden fees / checkout surcharges
        if let hiddenFee = matchFirstLine(
            in: lines,
            pattern: #"(?:另收服務費|另收手續費|平台服務費|清潔費|刷卡手續費|結帳時加計|結帳時另計|未含稅及手續費|service\s+fee|convenience\s+fee|resort\s+fee|processing\s+fee|cleaning\s+fee|additional\s+fees?\s+(?:may\s+)?apply|fees?\s+calculated\s+at\s+checkout)"#
        ) {
            if seenCategories.insert("hiddenFees").inserted {
                findings.append(
                    DarkPatternFinding(
                        category: .hiddenFees,
                        severity: .medium,
                        title: "潛在隱藏手續費或結帳加價",
                        evidenceExcerpt: cleanSnippet(hiddenFee),
                        detail: "標價之外另計服務費、清潔費或手續費，實際結帳金額可能高於頁面主標價。"
                    )
                )
            }
        }

        // 5. Confirmshaming
        if let shame = matchFirstLine(
            in: lines,
            pattern: #"(?:不，我不想省錢|我寧願付原價|放棄這次優惠|不需要變聰明|no\s+thanks,?\s+i\s+(?:don'?t\s+want|hate\s+saving|prefer\s+paying\s+full\s+price))"#
        ) {
            if seenCategories.insert("confirmshaming").inserted {
                findings.append(
                    DarkPatternFinding(
                        category: .confirmshaming,
                        severity: .low,
                        title: "羞辱式拒絕按鈕話術",
                        evidenceExcerpt: cleanSnippet(shame),
                        detail: "彈窗使用誘導內疚感的拒絕選項文案，意圖提高訂閱或加購轉換率。"
                    )
                )
            }
        }

        return findings.sorted { $0.severity > $1.severity }
    }

    /// Generates an isolated X-Ray visual highlight script (`data-prism-xray="1"`) that marks
    /// suspicious text nodes and pre-checked checkboxes without touching Prism Shields or site logic.
    public static func makeHighlightScript(findings: [DarkPatternFinding]) -> String {
        let itemsPayload: [[String: String]] = findings.map { finding in
            [
                "category": finding.category.rawValue,
                "label": finding.category.displayName,
                "severity": finding.severity.rawValue,
                "excerpt": String(finding.evidenceExcerpt.prefix(64)),
            ]
        }
        let jsonLiteral = IntelligenceJSONHelper.encodeJSONLiteral(["items": itemsPayload])
        return """
        (function(payload){
          if (typeof document === "undefined" || !document.body) { return { marked: 0 }; }
          if (typeof window.__prismXRayCleanup === "function") {
            try { window.__prismXRayCleanup(); } catch (_) {}
          }
          var styleEl = document.createElement('style');
          styleEl.setAttribute('data-prism-xray', '1');
          styleEl.textContent = '[data-prism-xray-hit="high"]{outline:2px solid #e53935 !important;background:rgba(229,57,53,0.14) !important;border-radius:4px;}'
            + '[data-prism-xray-hit="medium"]{outline:2px solid #fb8c00 !important;background:rgba(251,140,0,0.14) !important;border-radius:4px;}'
            + '[data-prism-xray-hit="low"]{outline:2px dashed #fdd835 !important;background:rgba(253,216,53,0.14) !important;border-radius:4px;}';
          (document.head || document.documentElement).appendChild(styleEl);
          var marked = 0;
          var items = payload.items || [];
          var candidates = document.querySelectorAll('p, span, label, div, li, button, a, input[type="checkbox"]');
          for (var i = 0; i < items.length; i++) {
            var needle = (items[i].excerpt || '').trim().toLowerCase().slice(0, 24);
            var sev = items[i].severity || 'medium';
            for (var j = 0; j < candidates.length; j++) {
              var el = candidates[j];
              if (el.getAttribute('data-prism-xray-hit')) { continue; }
              if (items[i].category === 'precheckedAddon' && el.tagName === 'INPUT' && el.checked) {
                el.setAttribute('data-prism-xray-hit', sev);
                el.setAttribute('title', 'Prism X-Ray：' + items[i].label);
                marked++;
                continue;
              }
              var txt = (el.innerText || '').trim().toLowerCase();
              if (needle.length >= 4 && txt.indexOf(needle) !== -1 && txt.length < 320) {
                el.setAttribute('data-prism-xray-hit', sev);
                el.setAttribute('title', 'Prism X-Ray：' + items[i].label);
                marked++;
                break;
              }
            }
          }
          window.__prismXRayCleanup = function() {
            var styles = document.querySelectorAll('[data-prism-xray="1"]');
            for (var s = 0; s < styles.length; s++) {
              if (styles[s].parentNode) { styles[s].parentNode.removeChild(styles[s]); }
            }
            var hits = document.querySelectorAll('[data-prism-xray-hit]');
            for (var h = 0; h < hits.length; h++) {
              hits[h].removeAttribute('data-prism-xray-hit');
            }
          };
          return { marked: marked };
        })(\(jsonLiteral));
        """
    }

    /// Cleanly removes all `data-prism-xray="1"` highlights and attributes.
    public static let cleanupScript: String = """
    (function(){
      if (typeof window.__prismXRayCleanup === "function") {
        try { window.__prismXRayCleanup(); } catch (_) {}
      }
      var styles = document.querySelectorAll('[data-prism-xray="1"]');
      for (var i = 0; i < styles.length; i++) {
        if (styles[i].parentNode) { styles[i].parentNode.removeChild(styles[i]); }
      }
      var hits = document.querySelectorAll('[data-prism-xray-hit]');
      for (var j = 0; j < hits.length; j++) {
        hits[j].removeAttribute('data-prism-xray-hit');
      }
      return { cleared: hits.length };
    })();
    """

    private static func matchFirstLine(in lines: [String], pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        for line in lines {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            if regex.firstMatch(in: line, options: [], range: range) != nil {
                return line
            }
        }
        return nil
    }

    private static func matchFirstSubstring(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let swiftRange = Range(match.range, in: text)
        else { return nil }
        return String(text[swiftRange])
    }

    private static func cleanSnippet(_ raw: String) -> String {
        let strippedTags = raw.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        let compact = strippedTags
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(compact.prefix(140))
    }
}

// MARK: - CrossTabRadarEngine Controller

/// Coordinates Cross-Tab Contradiction Radar and Dark Pattern X-Ray inspections,
/// enforcing strict Zero-AI 0-byte filtering and real `OraAIClient` optional deep review.
@MainActor
public final class CrossTabRadarEngine: ObservableObject {
    @Published public private(set) var isScanningTabs: Bool = false
    @Published public private(set) var isScanningXRay: Bool = false
    @Published public private(set) var latestRadarReport: CrossTabRadarReport?
    @Published public private(set) var latestXRayReport: DarkPatternXRayReport?
    @Published public private(set) var xrayOverlayEnabledByTarget: [String: Bool] = [:]
    @Published public private(set) var lastFocusedSource: CrossTabSourceRef?
    @Published public private(set) var lastErrorMessage: String?

    /// Phase B hook to switch tab and highlight excerpt when a `[分頁來源]` badge is clicked.
    public var onFocusSource: (@MainActor (_ source: CrossTabSourceRef) -> Void)?

    /// Phase B hook to inject or clear the X-Ray overlay script on the target CEF host.
    public var onApplyXRayScript: (@MainActor (_ targetID: String, _ script: String, _ enabled: Bool) async throws -> Bool)?

    private let securityGate: IntelligenceSecurityGate
    private let dispatcher: IntelligenceLLMDispatcher
    private weak var bridge: DualTargetCdpBridge?

    public init(
        securityGate: IntelligenceSecurityGate = IntelligenceSecurityGate(),
        dispatcher: IntelligenceLLMDispatcher = IntelligenceLLMDispatcher(),
        bridge: DualTargetCdpBridge? = nil
    ) {
        self.securityGate = securityGate
        self.dispatcher = dispatcher
        self.bridge = bridge
    }

    public convenience init(
        bridge: DualTargetCdpBridge,
        client: OraAIClient = OraAIClient(),
        configStore: OraAIConfigStore = .shared
    ) {
        self.init(
            securityGate: IntelligenceSecurityGate(coreService: bridge.coreService),
            dispatcher: IntelligenceLLMDispatcher(client: client, configStore: configStore),
            bridge: bridge
        )
    }

    /// Reads all live non-Zero-AI tabs via `DualTargetCdpBridge` and runs Cross-Tab Contradiction Radar.
    @discardableResult
    public func analyzeOpenTabs(
        includeSidePanel: Bool = true,
        maxTokensPerTab: UInt32 = 1536,
        useLLMDeepAnalysis: Bool = false
    ) async throws -> CrossTabRadarReport {
        guard let bridge else {
            throw IntelligenceError.noReadableTabs
        }

        var candidateTargets: [DualTargetHostSnapshot] = bridge.hostProvider?.allMainTabTargets
            .filter { !$0.isTornDown } ?? []
        if includeSidePanel,
           let side = bridge.hostProvider?.sidePanelTarget,
           !side.isTornDown,
           side.aiReadEnabled
        {
            candidateTargets.append(side)
        }

        var readableTabs: [TabDocumentSnapshot] = []
        var skippedZeroAi: [String] = []

        for target in candidateTargets {
            if securityGate.isZeroAiBlocked(url: target.url) {
                skippedZeroAi.append(target.url)
                continue
            }
            if let readResp = try? bridge.readPage(
                targetID: target.targetID,
                mode: .reader,
                deltaSinceRev: nil,
                maxTokens: maxTokensPerTab
            ) {
                readableTabs.append(
                    TabDocumentSnapshot(
                        targetID: target.targetID,
                        targetKind: target.kind,
                        title: target.title,
                        url: target.url,
                        content: readResp.content
                    )
                )
            }
        }

        return try await analyzeTabs(
            readableTabs,
            preSkippedZeroAiURLs: skippedZeroAi,
            useLLMDeepAnalysis: useLLMDeepAnalysis
        )
    }

    /// Runs Cross-Tab Contradiction Radar across explicit tab snapshots.
    /// Zero-AI tabs are strictly skipped (0 bytes extracted, 0 bytes sent to LLM).
    @discardableResult
    public func analyzeTabs(
        _ tabs: [TabDocumentSnapshot],
        preSkippedZeroAiURLs: [String] = [],
        useLLMDeepAnalysis: Bool = false
    ) async throws -> CrossTabRadarReport {
        isScanningTabs = true
        lastErrorMessage = nil
        defer { isScanningTabs = false }

        var safeTabs: [TabDocumentSnapshot] = []
        var skippedZeroAi = preSkippedZeroAiURLs

        for tab in tabs {
            if securityGate.isZeroAiBlocked(url: tab.url) {
                if !skippedZeroAi.contains(tab.url) {
                    skippedZeroAi.append(tab.url)
                }
                continue
            }
            safeTabs.append(tab)
        }

        guard !safeTabs.isEmpty else {
            let err = IntelligenceError.noReadableTabs
            lastErrorMessage = err.localizedDescription
            throw err
        }

        var extractedFacts: [ExtractedFactClaim] = []
        for tab in safeTabs {
            extractedFacts.append(contentsOf: CrossTabFactExtractor.extractFacts(from: tab))
        }

        var findings = CrossTabFactExtractor.detectContradictions(from: extractedFacts)
        var llmNote: String?

        if useLLMDeepAnalysis && safeTabs.count >= 2 {
            do {
                let (llmFindings, summary) = try await runLLMCrossTabReview(
                    tabs: safeTabs,
                    existingFindings: findings
                )
                findings.append(contentsOf: llmFindings)
                findings.sort { $0.severity > $1.severity }
                llmNote = summary
            } catch {
                lastErrorMessage = error.localizedDescription
                throw error
            }
        }

        let report = CrossTabRadarReport(
            analyzedTabs: safeTabs,
            skippedZeroAiURLs: skippedZeroAi,
            extractedFacts: extractedFacts,
            findings: findings,
            llmDeepAnalysisNote: llmNote
        )
        latestRadarReport = report
        return report
    }

    /// Focuses and highlights a clicked `[分頁來源]` reference.
    public func focusSource(_ source: CrossTabSourceRef) {
        lastFocusedSource = source
        if let onFocusSource {
            onFocusSource(source)
            return
        }
        guard let bridge else { return }
        _ = bridge.activateTarget(targetID: source.targetID)
        _ = bridge.highlightSourceExcerpt(
            targetID: source.targetID,
            excerpt: source.excerpt,
            citationIndex: 1,
            snippetAnchor: ResearchCitationParser.makeSnippetAnchor(for: source.excerpt)
        )
    }

    /// Runs Dark Pattern X-Ray on a webpage (blocking Zero-AI domains with 0 bytes inspected).
    @discardableResult
    public func scanDarkPatterns(
        url: String,
        title: String,
        textContent: String,
        htmlContent: String = "",
        useLLMDeepReview: Bool = false
    ) async throws -> DarkPatternXRayReport {
        isScanningXRay = true
        lastErrorMessage = nil
        defer { isScanningXRay = false }

        do {
            try securityGate.assertAllowed(url: url)
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }

        var findings = DarkPatternXRayDetector.detect(
            textContent: textContent,
            htmlContent: htmlContent
        )

        if useLLMDeepReview {
            do {
                let llmFindings = try await runLLMDarkPatternReview(
                    url: url,
                    title: title,
                    textContent: textContent
                )
                findings.append(contentsOf: llmFindings)
                findings.sort { $0.severity > $1.severity }
            } catch {
                lastErrorMessage = error.localizedDescription
                throw error
            }
        }

        let highlightScript = DarkPatternXRayDetector.makeHighlightScript(findings: findings)
        let report = DarkPatternXRayReport(
            url: url,
            title: title,
            findings: findings,
            highlightScript: highlightScript,
            cleanupScript: DarkPatternXRayDetector.cleanupScript
        )
        latestXRayReport = report
        return report
    }

    /// Toggles the in-page Dark Pattern X-Ray visual highlight overlay on or off.
    @discardableResult
    public func toggleXRayOverlay(
        for targetID: String = DualTargetConstants.activeTabTargetID,
        enabled: Bool
    ) async throws -> Bool {
        if enabled, let report = latestXRayReport {
            try securityGate.assertAllowed(url: report.url)
            let script = report.highlightScript
            if let onApplyXRayScript {
                let ok = try await onApplyXRayScript(targetID, script, true)
                xrayOverlayEnabledByTarget[targetID] = ok
                return ok
            }
            xrayOverlayEnabledByTarget[targetID] = true
            return true
        } else {
            if let onApplyXRayScript {
                _ = try await onApplyXRayScript(targetID, DarkPatternXRayDetector.cleanupScript, false)
            }
            xrayOverlayEnabledByTarget[targetID] = false
            return true
        }
    }

    public func dismissError() {
        lastErrorMessage = nil
    }

    // MARK: - Optional Real LLM Deep Review

    private func runLLMCrossTabReview(
        tabs: [TabDocumentSnapshot],
        existingFindings: [CrossTabContradictionFinding]
    ) async throws -> ([CrossTabContradictionFinding], String?) {
        var tabBlocks: [String] = []
        for (idx, tab) in tabs.prefix(6).enumerated() {
            let clipped = String(tab.content.prefix(1_600))
            tabBlocks.append(
                "分頁 \(idx + 1) [targetID=\(tab.targetID)] 標題：\(tab.title)\n網址：\(tab.url)\n內容：\n\(clipped)"
            )
        }
        let existingSummary = existingFindings.isEmpty
            ? "（規則尚無發現）"
            : existingFindings.map { "- \($0.topic)：\($0.summary)" }.joined(separator: "\n")

        let systemPrompt = """
        你是跨分頁查核分析師。請比對多個安全分頁內容，找出規則引擎尚未涵蓋的隱藏矛盾、條款陷阱或重要差異。
        請嚴格以 JSON 回傳：
        {"summary":"簡短總結（2句內）","findings":[{"topic":"主題","severity":"high|medium|low","summary":"差異說明","tabIndices":[1,2]}]}
        若無額外矛盾，findings 回傳空陣列。
        """
        let userPrompt = """
        既已偵測差異：
        \(existingSummary)

        各分頁摘要：
        \(tabBlocks.joined(separator: "\n---\n"))
        """

        let response = try await dispatcher.send(
            messages: [
                OraAIMessage(role: .system, content: systemPrompt),
                OraAIMessage(role: .user, content: userPrompt),
            ],
            temperature: 0.2,
            maxTokens: 1024
        )
        return Self.parseLLMRadarJSON(response.content, tabs: tabs)
    }

    private func runLLMDarkPatternReview(
        url: String,
        title: String,
        textContent: String
    ) async throws -> [DarkPatternFinding] {
        let clipped = String(textContent.prefix(2_800))
        let systemPrompt = """
        你是網頁消費保護與 Dark Pattern 審查員。請檢查頁面是否存在隱藏續約、預勾加購、誤導倒數或隱藏手續費。
        請僅以 JSON 回傳：
        {"findings":[{"category":"fakeCountdown|precheckedAddon|autoRenewalTrap|hiddenFees|confirmshaming","severity":"high|medium|low","title":"標題","excerpt":"原文片段","detail":"簡短說明"}]}
        """
        let response = try await dispatcher.send(
            messages: [
                OraAIMessage(role: .system, content: systemPrompt),
                OraAIMessage(role: .user, content: "頁面：\(title) (\(url))\n\n內容：\n\(clipped)"),
            ],
            temperature: 0.2,
            maxTokens: 900
        )
        return Self.parseLLMDarkPatternJSON(response.content)
    }

    public static func parseLLMRadarJSON(
        _ raw: String,
        tabs: [TabDocumentSnapshot]
    ) -> ([CrossTabContradictionFinding], String?) {
        let cleaned = IntelligenceJSONHelper.stripCodeFences(from: raw)
        guard let data = cleaned.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return ([], trimmed.isEmpty ? nil : trimmed)
        }
        let summary = (root["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawItems = root["findings"] as? [[String: Any]] ?? []
        var parsed: [CrossTabContradictionFinding] = []
        for item in rawItems {
            guard let topic = item["topic"] as? String,
                  let text = item["summary"] as? String,
                  !topic.isEmpty, !text.isEmpty
            else { continue }
            let sevStr = (item["severity"] as? String)?.lowercased() ?? "medium"
            let severity = RadarRiskSeverity(rawValue: sevStr) ?? .medium
            let indices = item["tabIndices"] as? [Int] ?? []
            var refs: [CrossTabSourceRef] = []
            for idx in indices where idx >= 1 && idx <= tabs.count {
                let tab = tabs[idx - 1]
                refs.append(
                    CrossTabSourceRef(
                        targetID: tab.targetID,
                        targetKind: tab.targetKind,
                        title: tab.title,
                        url: tab.url,
                        excerpt: String(tab.content.prefix(120))
                    )
                )
            }
            if refs.isEmpty {
                refs = tabs.prefix(2).map {
                    CrossTabSourceRef(
                        targetID: $0.targetID,
                        targetKind: $0.targetKind,
                        title: $0.title,
                        url: $0.url,
                        excerpt: String($0.content.prefix(120))
                    )
                }
            }
            parsed.append(
                CrossTabContradictionFinding(
                    category: .claim,
                    topic: topic,
                    severity: severity,
                    summary: text,
                    sources: refs,
                    fromLLM: true
                )
            )
        }
        return (parsed, summary)
    }

    public static func parseLLMDarkPatternJSON(_ raw: String) -> [DarkPatternFinding] {
        let cleaned = IntelligenceJSONHelper.stripCodeFences(from: raw)
        guard let data = cleaned.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawItems = root["findings"] as? [[String: Any]]
        else { return [] }

        var parsed: [DarkPatternFinding] = []
        for item in rawItems {
            guard let title = item["title"] as? String,
                  let detail = item["detail"] as? String,
                  !title.isEmpty
            else { continue }
            let catRaw = (item["category"] as? String) ?? "hiddenFees"
            let category = DarkPatternCategory(rawValue: catRaw) ?? .hiddenFees
            let sevRaw = (item["severity"] as? String)?.lowercased() ?? "medium"
            let severity = RadarRiskSeverity(rawValue: sevRaw) ?? .medium
            let excerpt = (item["excerpt"] as? String) ?? title
            parsed.append(
                DarkPatternFinding(
                    category: category,
                    severity: severity,
                    title: title,
                    evidenceExcerpt: excerpt,
                    detail: detail,
                    fromLLM: true
                )
            )
        }
        return parsed
    }
}
