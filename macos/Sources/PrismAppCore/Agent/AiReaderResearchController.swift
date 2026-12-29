import Foundation
import PrismCoreService

// MARK: - Citation & Research Report Models

/// Structured citation linking a `[來源 N]` inline marker back to its exact source pane and excerpt.
public struct ResearchCitation: Identifiable, Sendable, Equatable, Hashable {
    public var id: Int { index }

    public let index: Int
    public let targetId: String
    public let targetKind: TargetKind
    public let url: String
    public let title: String
    public let excerpt: String
    public let snippetAnchor: String

    public init(
        index: Int,
        targetId: String,
        targetKind: TargetKind,
        url: String,
        title: String,
        excerpt: String,
        snippetAnchor: String
    ) {
        self.index = index
        self.targetId = targetId
        self.targetKind = targetKind
        self.url = url
        self.title = title
        self.excerpt = excerpt
        self.snippetAnchor = snippetAnchor
    }

    /// Display pill label rendered in Markdown and SwiftUI Popover buttons.
    public var markerText: String {
        "[來源 \(index)]"
    }
}

/// Distilled source page snapshot participating in single-page or cross-pane research.
public struct ResearchSourcePage: Sendable, Equatable {
    public let targetId: String
    public let kind: TargetKind
    public let url: String
    public let title: String
    public let axtreeRev: UInt64
    public let estimatedTokens: UInt32
    public let markdown: String

    public init(
        targetId: String,
        kind: TargetKind,
        url: String,
        title: String,
        axtreeRev: UInt64,
        estimatedTokens: UInt32,
        markdown: String
    ) {
        self.targetId = targetId
        self.kind = kind
        self.url = url
        self.title = title
        self.axtreeRev = axtreeRev
        self.estimatedTokens = estimatedTokens
        self.markdown = markdown
    }
}

/// One row of a cross-pane comparison table contrasting `@active_tab` against `@sidepanel`.
public struct ResearchComparisonRow: Identifiable, Sendable, Equatable {
    public let id: String
    public let dimension: String
    public let activeTabValue: String
    public let sidePanelValue: String
    public let activeTabCitationIndex: Int
    public let sidePanelCitationIndex: Int

    public init(
        id: String = UUID().uuidString,
        dimension: String,
        activeTabValue: String,
        sidePanelValue: String,
        activeTabCitationIndex: Int,
        sidePanelCitationIndex: Int
    ) {
        self.id = id
        self.dimension = dimension
        self.activeTabValue = activeTabValue
        self.sidePanelValue = sidePanelValue
        self.activeTabCitationIndex = activeTabCitationIndex
        self.sidePanelCitationIndex = sidePanelCitationIndex
    }
}

public enum ResearchReportKind: String, Sendable, Equatable {
    case singlePageSummary
    case crossPaneComparison
    case singlePageQA
    case crossTabQA
}

/// Complete AI Reader / Cross-Pane / Cross-Tab Deep Research deliverable rendered in `AiResearchPopoverView`.
public struct ResearchReport: Sendable, Equatable {
    public let kind: ResearchReportKind
    public let title: String
    public let summaryMarkdown: String
    public let comparisonRows: [ResearchComparisonRow]
    public let citations: [ResearchCitation]
    public let sources: [ResearchSourcePage]
    public let generatedAt: Date

    public init(
        kind: ResearchReportKind,
        title: String,
        summaryMarkdown: String,
        comparisonRows: [ResearchComparisonRow],
        citations: [ResearchCitation],
        sources: [ResearchSourcePage],
        generatedAt: Date = Date()
    ) {
        self.kind = kind
        self.title = title
        self.summaryMarkdown = summaryMarkdown
        self.comparisonRows = comparisonRows
        self.citations = citations
        self.sources = sources
        self.generatedAt = generatedAt
    }
}

/// Audit event produced when clicking a `[來源 N]` citation switches targets and highlights text.
public struct CitationNavigationEvent: Sendable, Equatable {
    public let citation: ResearchCitation
    public let targetActivated: Bool
    public let highlightEvent: SourceHighlightEvent
    public let timestamp: Date

    public init(
        citation: ResearchCitation,
        targetActivated: Bool,
        highlightEvent: SourceHighlightEvent,
        timestamp: Date = Date()
    ) {
        self.citation = citation
        self.targetActivated = targetActivated
        self.highlightEvent = highlightEvent
        self.timestamp = timestamp
    }
}

// MARK: - `[來源 N]` Markdown Citation Parser

/// Deterministic parser extracting `[來源 1]`, `[來源 2]`, ... markers from Markdown and binding
/// each citation index to its source target, URL, verbatim excerpt, and stable snippet anchor.
public enum ResearchCitationParser {
    /// Extracts ordered unique 1-based citation numbers found in `markdown` (matches `[來源 1]` and `[來源1]`).
    public static func extractCitationIndices(from markdown: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #"\[來源\s*([1-9][0-9]*)\]"#) else {
            return []
        }
        let nsRange = NSRange(markdown.startIndex..<markdown.endIndex, in: markdown)
        let matches = regex.matches(in: markdown, options: [], range: nsRange)

        var seen: Set<Int> = []
        var ordered: [Int] = []
        for match in matches {
            guard match.numberOfRanges >= 2,
                  let digitRange = Range(match.range(at: 1), in: markdown),
                  let idx = Int(markdown[digitRange]),
                  !seen.contains(idx)
            else {
                continue
            }
            seen.insert(idx)
            ordered.append(idx)
        }
        return ordered
    }

    /// Parses all `[來源 N]` anchors in `markdown` into `[ResearchCitation]` using an explicit
    /// index-to-source/excerpt registry or automatic source-page mapping fallback.
    public static func parse(
        markdown: String,
        sources: [ResearchSourcePage],
        explicitBindings: [Int: (source: ResearchSourcePage, excerpt: String)] = [:]
    ) -> [ResearchCitation] {
        let indices = extractCitationIndices(from: markdown)
        guard !indices.isEmpty else { return [] }

        var citations: [ResearchCitation] = []
        for idx in indices {
            if let binding = explicitBindings[idx] {
                let cleanExcerpt = sanitizeExcerpt(binding.excerpt, fallbackTitle: binding.source.title)
                citations.append(
                    ResearchCitation(
                        index: idx,
                        targetId: binding.source.targetId,
                        targetKind: binding.source.kind,
                        url: binding.source.url,
                        title: binding.source.title,
                        excerpt: cleanExcerpt,
                        snippetAnchor: makeSnippetAnchor(for: cleanExcerpt)
                    )
                )
                continue
            }

            guard !sources.isEmpty else { continue }
            let source = sources[(idx - 1) % sources.count]
            let sourceExcerpts = extractKeySentences(from: source.markdown)
            let fallbackExcerpt = sourceExcerpts.first
                ?? extractSurroundingClause(in: markdown, forCitationIndex: idx)
                ?? source.title
            let cleanExcerpt = sanitizeExcerpt(fallbackExcerpt, fallbackTitle: source.title)

            citations.append(
                ResearchCitation(
                    index: idx,
                    targetId: source.targetId,
                    targetKind: source.kind,
                    url: source.url,
                    title: source.title,
                    excerpt: cleanExcerpt,
                    snippetAnchor: makeSnippetAnchor(for: cleanExcerpt)
                )
            )
        }

        return citations.sorted { $0.index < $1.index }
    }

    /// Extracts meaningful text blocks (headings, bullets, paragraphs) from distilled Reader Markdown.
    public static func extractKeySentences(from markdown: String) -> [String] {
        let rawLines = markdown
            .components(separatedBy: .newlines)
            .map { line -> String in
                var trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                while trimmed.hasPrefix("#") || trimmed.hasPrefix("-") || trimmed.hasPrefix("*") || trimmed.hasPrefix(">") {
                    trimmed.removeFirst()
                    trimmed = trimmed.trimmingCharacters(in: .whitespaces)
                }
                return trimmed
            }
            .filter { line in
                !line.isEmpty
                    && !line.hasPrefix("|")
                    && !line.lowercased().hasPrefix("url:")
            }

        var unique: [String] = []
        var seen: Set<String> = []
        for line in rawLines {
            if seen.insert(line).inserted {
                unique.append(line)
            }
        }
        return unique
    }

    /// Selects the sentence from `markdown` with highest token overlap against `query`.
    public static func bestMatchingExcerpt(in markdown: String, for query: String) -> String? {
        let sentences = extractKeySentences(from: markdown)
        guard !sentences.isEmpty else { return nil }
        let tokens = queryTokens(for: query)
        guard !tokens.isEmpty else { return sentences.first }

        var bestSentence = sentences[0]
        var bestScore = -1
        for sentence in sentences {
            let lower = sentence.lowercased()
            let score = tokens.reduce(0) { acc, token in
                acc + (lower.contains(token) ? 1 : 0)
            }
            if score > bestScore {
                bestScore = score
                bestSentence = sentence
            }
        }
        return bestSentence
    }

    public static func makeSnippetAnchor(for excerpt: String) -> String {
        let normalized = excerpt
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let prefix = String(normalized.prefix(64))
        let encoded = prefix.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? prefix
        return "#:~:text=\(encoded)"
    }

    private static func sanitizeExcerpt(_ text: String, fallbackTitle: String) -> String {
        let cleaned = text
            .replacingOccurrences(of: #"\[來源\s*[1-9][0-9]*\]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            return fallbackTitle
        }
        return String(cleaned.prefix(160))
    }

    private static func extractSurroundingClause(in markdown: String, forCitationIndex index: Int) -> String? {
        let marker = "[來源 \(index)]"
        for line in markdown.components(separatedBy: .newlines) where line.contains(marker) {
            let trimmed = line
                .replacingOccurrences(of: marker, with: "")
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "|*-#>")))
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func queryTokens(for query: String) -> [String] {
        let lower = query.lowercased()
        var tokens = lower
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
        let cjk = Array(lower).filter { ch in
            guard let scalar = ch.unicodeScalars.first else { return false }
            return (0x4E00...0x9FFF).contains(scalar.value)
        }
        if cjk.count >= 2 {
            for i in 0..<(cjk.count - 1) {
                tokens.append(String([cjk[i], cjk[i + 1]]))
            }
        }
        return Array(Set(tokens))
    }
}

// MARK: - AiReaderResearchController

/// Drives single-page Semantic Reader distillation, `@active_tab` + `@sidepanel` cross-pane deep
/// comparison tables, single-page & multi-tab AI Q&A with real `OraAIClient`, Zero-AI /
/// `Allow AI Read` enforcement, and clickable `[來源 N]` citation jumps with excerpt highlighting.
@MainActor
public final class AiReaderResearchController: ObservableObject {
    public let bridge: DualTargetCdpBridge
    private let llmDispatcher: IntelligenceLLMDispatcher

    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var currentReport: ResearchReport?
    @Published public private(set) var activeCitation: ResearchCitation?
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var lastPrismError: PrismError?
    @Published public private(set) var lastQuestion: String = ""
    @Published public private(set) var skippedZeroAiURLs: [String] = []
    @Published public private(set) var navigationHistory: [CitationNavigationEvent] = []

    public init(
        bridge: DualTargetCdpBridge,
        aiClient: OraAIClient = OraAIClient(),
        configStore: OraAIConfigStore = .shared
    ) {
        self.bridge = bridge
        self.llmDispatcher = IntelligenceLLMDispatcher(client: aiClient, configStore: configStore)
    }

    /// Runs Semantic Reader distillation on a single page (defaults to `@active_tab`),
    /// emitting a concise Markdown summary annotated with `[來源 N]` citations.
    @discardableResult
    public func summarizePage(
        targetID: String = DualTargetConstants.activeTabTargetID,
        maxTokens: UInt32 = 2048
    ) throws -> ResearchReport {
        isLoading = true
        lastErrorMessage = nil
        lastPrismError = nil
        skippedZeroAiURLs = []
        defer { isLoading = false }

        do {
            let source = try readSourcePage(targetID: targetID, maxTokens: maxTokens)
            let sentences = ResearchCitationParser.extractKeySentences(from: source.markdown)
            let lead = sentences.first ?? source.title
            let highlights = Array(sentences.prefix(3))

            var bindings: [Int: (source: ResearchSourcePage, excerpt: String)] = [:]
            var lines: [String] = []
            lines.append("## \(source.title)")
            lines.append("")
            lines.append("核心摘要：\(lead) [來源 1]")
            bindings[1] = (source, lead)

            if highlights.count > 1 {
                lines.append("")
                lines.append("### 重點摘錄")
                for (offset, sentence) in highlights.dropFirst().enumerated() {
                    let citationIdx = offset + 2
                    bindings[citationIdx] = (source, sentence)
                    lines.append("- \(sentence) [來源 \(citationIdx)]")
                }
            }

            let markdown = lines.joined(separator: "\n")
            let citations = ResearchCitationParser.parse(
                markdown: markdown,
                sources: [source],
                explicitBindings: bindings
            )

            let report = ResearchReport(
                kind: .singlePageSummary,
                title: "AI 閱讀摘要：\(source.title)",
                summaryMarkdown: markdown,
                comparisonRows: [],
                citations: citations,
                sources: [source]
            )
            currentReport = report
            return report
        } catch let error as PrismError {
            recordBlockedError(error)
            throw error
        } catch {
            lastErrorMessage = error.localizedDescription
            currentReport = nil
            throw error
        }
    }

    /// Reads both `@active_tab` and `@sidepanel` in `.reader` mode and builds a structured
    /// cross-pane comparison table with clickable `[來源 1]` / `[來源 2]`... citations.
    ///
    /// Strictly aborts (zero bytes retained) if either target is on a Zero-AI domain or if
    /// `@sidepanel` has `Allow AI Read == false`.
    @discardableResult
    public func compareActiveTabAndSidePanel(
        maxTokensPerPage: UInt32 = 2048
    ) throws -> ResearchReport {
        isLoading = true
        lastErrorMessage = nil
        lastPrismError = nil
        skippedZeroAiURLs = []
        defer { isLoading = false }

        do {
            let activeSource = try readSourcePage(
                targetID: DualTargetConstants.activeTabTargetID,
                maxTokens: maxTokensPerPage
            )
            let sideSource = try readSourcePage(
                targetID: DualTargetConstants.sidePanelTargetID,
                maxTokens: maxTokensPerPage
            )

            let activeSentences = ResearchCitationParser.extractKeySentences(from: activeSource.markdown)
            let sideSentences = ResearchCitationParser.extractKeySentences(from: sideSource.markdown)

            let activeLead = activeSentences.first ?? activeSource.title
            let sideLead = sideSentences.first ?? sideSource.title

            let activeDetail = activeSentences.dropFirst().first ?? activeLead
            let sideDetail = sideSentences.dropFirst().first ?? sideLead

            let activeExtra = activeSentences.dropFirst(2).first
                ?? "URL: \(activeSource.url)（約 \(activeSource.estimatedTokens) tokens）"
            let sideExtra = sideSentences.dropFirst(2).first
                ?? "URL: \(sideSource.url)（約 \(sideSource.estimatedTokens) tokens）"

            var bindings: [Int: (source: ResearchSourcePage, excerpt: String)] = [
                1: (activeSource, activeLead),
                2: (sideSource, sideLead),
            ]

            var rows: [ResearchComparisonRow] = [
                ResearchComparisonRow(
                    id: "row-topic",
                    dimension: "核心主題",
                    activeTabValue: activeLead,
                    sidePanelValue: sideLead,
                    activeTabCitationIndex: 1,
                    sidePanelCitationIndex: 2
                ),
            ]

            let detailActiveIdx: Int
            let detailSideIdx: Int
            if activeDetail != activeLead {
                detailActiveIdx = 3
                bindings[3] = (activeSource, activeDetail)
            } else {
                detailActiveIdx = 1
            }

            if sideDetail != sideLead {
                detailSideIdx = bindings.keys.contains(3) ? 4 : 3
                bindings[detailSideIdx] = (sideSource, sideDetail)
            } else {
                detailSideIdx = 2
            }

            rows.append(
                ResearchComparisonRow(
                    id: "row-key-point",
                    dimension: "關鍵論點",
                    activeTabValue: activeDetail,
                    sidePanelValue: sideDetail,
                    activeTabCitationIndex: detailActiveIdx,
                    sidePanelCitationIndex: detailSideIdx
                )
            )

            rows.append(
                ResearchComparisonRow(
                    id: "row-context",
                    dimension: "補充脈絡",
                    activeTabValue: activeExtra,
                    sidePanelValue: sideExtra,
                    activeTabCitationIndex: 1,
                    sidePanelCitationIndex: 2
                )
            )

            var mdLines: [String] = []
            mdLines.append("## 跨頁深度研究比對：`@active_tab` vs `@sidepanel`")
            mdLines.append("")
            mdLines.append("- 主分頁（`\(activeSource.title)`）：\(activeLead) [來源 1]")
            mdLines.append("- 側邊欄（`\(sideSource.title)`）：\(sideLead) [來源 2]")
            mdLines.append("")
            mdLines.append("| 比較維度 | 主分頁（@active_tab） | 側邊欄（@sidepanel） |")
            mdLines.append("| :--- | :--- | :--- |")
            for row in rows {
                let leftCell = Self.escapeMarkdownTableCell(
                    "\(row.activeTabValue) [來源 \(row.activeTabCitationIndex)]"
                )
                let rightCell = Self.escapeMarkdownTableCell(
                    "\(row.sidePanelValue) [來源 \(row.sidePanelCitationIndex)]"
                )
                mdLines.append("| \(row.dimension) | \(leftCell) | \(rightCell) |")
            }

            let markdown = mdLines.joined(separator: "\n")
            let citations = ResearchCitationParser.parse(
                markdown: markdown,
                sources: [activeSource, sideSource],
                explicitBindings: bindings
            )

            let report = ResearchReport(
                kind: .crossPaneComparison,
                title: "跨頁深度比對：\(activeSource.title) × \(sideSource.title)",
                summaryMarkdown: markdown,
                comparisonRows: rows,
                citations: citations,
                sources: [activeSource, sideSource]
            )
            currentReport = report
            return report
        } catch let error as PrismError {
            recordBlockedError(error)
            throw error
        } catch {
            lastErrorMessage = error.localizedDescription
            currentReport = nil
            throw error
        }
    }

    /// Runs single-page grounded Q&A via real `OraAIClient`, producing clickable `[來源 N]` citations
    /// bound to exact excerpts on the page. Strictly enforces Zero-AI & SidePanel `Allow AI Read`.
    @discardableResult
    public func askSinglePage(
        question rawQuestion: String,
        targetID: String = DualTargetConstants.activeTabTargetID,
        maxTokens: UInt32 = 2048,
        useLLM: Bool = true
    ) async throws -> ResearchReport {
        let question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else {
            let err = IntelligenceError.emptyInput("請輸入問題。")
            lastErrorMessage = err.localizedDescription
            throw err
        }

        isLoading = true
        lastErrorMessage = nil
        lastPrismError = nil
        lastQuestion = question
        skippedZeroAiURLs = []
        defer { isLoading = false }

        do {
            let source = try readSourcePage(targetID: targetID, maxTokens: maxTokens)
            return try await buildGroundedQAReport(
                kind: .singlePageQA,
                question: question,
                sources: [source],
                useLLM: useLLM
            )
        } catch let error as PrismError {
            recordBlockedError(error)
            throw error
        } catch {
            lastErrorMessage = error.localizedDescription
            currentReport = nil
            throw error
        }
    }

    /// Runs multi-tab grounded Q&A across all open non-Zero-AI main tabs (plus `@sidepanel` when
    /// `Allow AI Read` is enabled), annotating each claim with clickable `[來源 N]` markers that
    /// jump directly to the owning tab and highlight the source excerpt.
    @discardableResult
    public func askAcrossTabs(
        question rawQuestion: String,
        includeSidePanel: Bool = true,
        maxTokensPerTab: UInt32 = 1536,
        useLLM: Bool = true
    ) async throws -> ResearchReport {
        let question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else {
            let err = IntelligenceError.emptyInput("請輸入跨分頁問題。")
            lastErrorMessage = err.localizedDescription
            throw err
        }

        isLoading = true
        lastErrorMessage = nil
        lastPrismError = nil
        lastQuestion = question
        skippedZeroAiURLs = []
        defer { isLoading = false }

        var candidateTargets: [DualTargetHostSnapshot] = bridge.hostProvider?.allMainTabTargets
            .filter { !$0.isTornDown } ?? []
        if includeSidePanel,
           let side = bridge.hostProvider?.sidePanelTarget,
           !side.isTornDown,
           side.aiReadEnabled
        {
            candidateTargets.append(side)
        }

        var readableSources: [ResearchSourcePage] = []
        var blockedURLs: [String] = []

        for target in candidateTargets {
            if bridge.isZeroAiBlocked(url: target.url) {
                blockedURLs.append(target.url)
                continue
            }
            if let page = try? readSourcePage(targetID: target.targetID, maxTokens: maxTokensPerTab) {
                readableSources.append(page)
            }
        }
        skippedZeroAiURLs = blockedURLs

        if readableSources.isEmpty {
            let err: PrismError = blockedURLs.isEmpty
                ? .TargetNotFound(message: "沒有可供問答的開啟分頁")
                : .ZeroAiDomain(message: "所有候選分頁均受 Zero-AI 保護，已拒絕讀取")
            recordBlockedError(err)
            throw err
        }

        do {
            return try await buildGroundedQAReport(
                kind: .crossTabQA,
                question: question,
                sources: readableSources,
                useLLM: useLLM
            )
        } catch let error as PrismError {
            recordBlockedError(error)
            throw error
        } catch {
            lastErrorMessage = error.localizedDescription
            currentReport = nil
            throw error
        }
    }

    /// Click handler for any `[來源 N]` citation:
    /// 1. Automatically switches focus to the citation's owning target (MainTab or `@sidepanel`).
    /// 2. Dispatches a source-excerpt highlight directive via `DualTargetCdpBridge`.
    /// 3. Records a `CitationNavigationEvent` for UI visual feedback and test verification.
    @discardableResult
    public func navigateToCitation(_ citation: ResearchCitation) -> CitationNavigationEvent {
        let activated = bridge.activateTarget(targetID: citation.targetId)
        let highlightEvent = bridge.highlightSourceExcerpt(
            targetID: citation.targetId,
            excerpt: citation.excerpt,
            citationIndex: citation.index,
            snippetAnchor: citation.snippetAnchor
        )
        let event = CitationNavigationEvent(
            citation: citation,
            targetActivated: activated,
            highlightEvent: highlightEvent
        )
        activeCitation = citation
        navigationHistory.append(event)
        return event
    }

    /// Convenience jump by 1-based citation number (e.g., `1` for `[來源 1]`).
    @discardableResult
    public func navigateToCitation(index: Int) -> CitationNavigationEvent? {
        guard let citation = currentReport?.citations.first(where: { $0.index == index }) else {
            return nil
        }
        return navigateToCitation(citation)
    }

    public func clearReport() {
        currentReport = nil
        activeCitation = nil
        lastErrorMessage = nil
        lastPrismError = nil
        skippedZeroAiURLs = []
    }

    // MARK: - Private Helpers

    private func buildGroundedQAReport(
        kind: ResearchReportKind,
        question: String,
        sources: [ResearchSourcePage],
        useLLM: Bool
    ) async throws -> ResearchReport {
        var explicitBindings: [Int: (source: ResearchSourcePage, excerpt: String)] = [:]
        for (offset, source) in sources.enumerated() {
            let excerpt = ResearchCitationParser.bestMatchingExcerpt(in: source.markdown, for: question)
                ?? source.title
            explicitBindings[offset + 1] = (source, excerpt)
        }

        var answerMarkdown: String
        if useLLM {
            let sourceContext = sources.enumerated().map { idx, page in
                let clipped = String(page.markdown.prefix(2_400))
                return "[來源 \(idx + 1)] 標題：\(page.title)\n網址：\(page.url)\n內容：\n\(clipped)"
            }.joined(separator: "\n\n---\n\n")

            let systemPrompt = """
            你是精準的多頁研究助理。請嚴格依據附帶的來源內容回答問題，不編造未出現的資訊。
            引用規範：
            1. 凡引用任何來源的事實、數據或結論，務必於句尾標註對應的 [來源 1]、[來源 2]... 編號。
            2. 回答簡潔直白、條列重點，並明確指出不同來源間的差異。
            """
            let userPrompt = """
            問題：\(question)

            可用來源：
            \(sourceContext)
            """
            let response = try await llmDispatcher.send(
                messages: [
                    OraAIMessage(role: .system, content: systemPrompt),
                    OraAIMessage(role: .user, content: userPrompt),
                ],
                temperature: 0.25,
                maxTokens: 1200
            )
            answerMarkdown = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if ResearchCitationParser.extractCitationIndices(from: answerMarkdown).isEmpty {
                let markerTail = (1...sources.count).map { "[來源 \($0)]" }.joined(separator: " ")
                answerMarkdown += "\n\n參考依據：\(markerTail)"
            }
        } else {
            var lines: [String] = ["問題：\(question)", ""]
            for (offset, source) in sources.enumerated() {
                let idx = offset + 1
                let excerpt = explicitBindings[idx]?.excerpt ?? source.title
                lines.append("- **\(source.title)**：\(excerpt) [來源 \(idx)]")
            }
            answerMarkdown = lines.joined(separator: "\n")
        }

        let citations = ResearchCitationParser.parse(
            markdown: answerMarkdown,
            sources: sources,
            explicitBindings: explicitBindings
        )

        let titlePrefix = (kind == .crossTabQA)
            ? "跨分頁問答（\(sources.count) 頁）"
            : "單頁問答"
        let report = ResearchReport(
            kind: kind,
            title: "\(titlePrefix)：\(String(question.prefix(36)))",
            summaryMarkdown: answerMarkdown,
            comparisonRows: [],
            citations: citations,
            sources: sources
        )
        currentReport = report
        return report
    }

    private func readSourcePage(targetID: String, maxTokens: UInt32) throws -> ResearchSourcePage {
        let response = try bridge.readPage(
            targetID: targetID,
            mode: .reader,
            deltaSinceRev: nil,
            maxTokens: maxTokens
        )
        let snapshot = bridge.resolveTargetSnapshot(for: targetID)
        let resolvedKind: TargetKind =
            (targetID == DualTargetConstants.sidePanelTargetID || snapshot?.kind == .sidePanel)
            ? .sidePanel
            : .mainTab

        return ResearchSourcePage(
            targetId: snapshot?.targetID ?? response.targetId,
            kind: resolvedKind,
            url: snapshot?.url ?? "",
            title: snapshot?.title ?? response.targetId,
            axtreeRev: response.axtreeRev,
            estimatedTokens: response.estimatedTokens,
            markdown: response.content
        )
    }

    private func recordBlockedError(_ error: PrismError) {
        currentReport = nil
        activeCitation = nil
        lastPrismError = error

        switch error {
        case .ZeroAiDomain:
            lastErrorMessage = "已遭 Zero-AI 安全防線封鎖：敏感網域禁止任何 AI 讀取或跨頁研究。"
        case .SidePanelAiDisabled:
            lastErrorMessage = "側邊欄已停用 Allow AI Read，已阻止 AI 讀取 @sidepanel 內容。"
        case .TargetNotFound:
            lastErrorMessage = "找不到目標分頁或側邊欄尚未開啟。"
        default:
            lastErrorMessage = "AI 閱讀失敗：\(error)"
        }
    }

    private static func escapeMarkdownTableCell(_ text: String) -> String {
        text
            .replacingOccurrences(of: "|", with: "\\|")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
