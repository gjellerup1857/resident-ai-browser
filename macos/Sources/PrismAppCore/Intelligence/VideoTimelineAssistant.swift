import Combine
import Foundation
import PrismCoreService

// ============================================================================
// Project Prism for macOS — Silent Video Timeline Assistant & Fact Verification
// ============================================================================
// Accepts in-page `<video>` metadata, chapter markers, and subtitle/caption
// tracks so users can locate exact timestamps without playing audio, jump
// directly via `[MM:SS]` clickable pills (`onSeekToSeconds`), and trigger
// one-click verification of quantitative claims mentioned in the video.

/// One named chapter marker inside a video timeline.
public struct VideoChapter: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let startSeconds: Double

    public init(
        id: String = UUID().uuidString,
        title: String,
        startSeconds: Double
    ) {
        self.id = id
        self.title = title
        self.startSeconds = max(0, startSeconds)
    }
}

/// One timed caption / subtitle segment extracted from a `<video>` text track.
public struct VideoCaptionCue: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let startSeconds: Double
    public let endSeconds: Double
    public let text: String

    public init(
        id: String = UUID().uuidString,
        startSeconds: Double,
        endSeconds: Double,
        text: String
    ) {
        self.id = id
        self.startSeconds = max(0, startSeconds)
        self.endSeconds = max(self.startSeconds, endSeconds)
        self.text = text
    }
}

/// Snapshot of an active webpage's `<video>` metadata, chapters, and caption cues.
public struct VideoPageMetadata: Equatable, Sendable {
    public let targetID: String
    public let url: String
    public let title: String
    public let durationSeconds: Double
    public let currentSeconds: Double
    public let chapters: [VideoChapter]
    public let captions: [VideoCaptionCue]

    public init(
        targetID: String = DualTargetConstants.activeTabTargetID,
        url: String,
        title: String,
        durationSeconds: Double = 0,
        currentSeconds: Double = 0,
        chapters: [VideoChapter] = [],
        captions: [VideoCaptionCue] = []
    ) {
        self.targetID = targetID
        self.url = url
        self.title = title
        self.durationSeconds = max(0, durationSeconds)
        self.currentSeconds = max(0, currentSeconds)
        self.chapters = chapters
        self.captions = captions
    }

    public var hasTimelineContent: Bool {
        !chapters.isEmpty || !captions.isEmpty
    }
}

/// Clickable `[MM:SS]` / `[H:MM:SS]` timestamp jump target parsed from answers or captions.
public struct VideoTimestampReference: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let seconds: Double
    public let excerpt: String

    public init(
        id: String = UUID().uuidString,
        label: String,
        seconds: Double,
        excerpt: String
    ) {
        self.id = id
        self.label = label
        self.seconds = max(0, seconds)
        self.excerpt = excerpt
    }
}

/// Answer returned for a timeline question with clickable timestamp jump pills.
public struct VideoTimelineAnswer: Equatable, Sendable {
    public let question: String
    public let answerMarkdown: String
    public let timestamps: [VideoTimestampReference]
    public let usedLLM: Bool
    public let generatedAt: Date

    public init(
        question: String,
        answerMarkdown: String,
        timestamps: [VideoTimestampReference],
        usedLLM: Bool,
        generatedAt: Date = Date()
    ) {
        self.question = question
        self.answerMarkdown = answerMarkdown
        self.timestamps = timestamps
        self.usedLLM = usedLLM
        self.generatedAt = generatedAt
    }
}

/// Quantitative or factual claim extracted from video captions and verified via `OraAIClient`.
public struct VideoClaimCheckItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let claimText: String
    public let timestampSeconds: Double
    public let verdict: String
    public let explanation: String

    public init(
        id: String = UUID().uuidString,
        claimText: String,
        timestampSeconds: Double,
        verdict: String,
        explanation: String
    ) {
        self.id = id
        self.claimText = claimText
        self.timestampSeconds = max(0, timestampSeconds)
        self.verdict = verdict
        self.explanation = explanation
    }

    public var timestampLabel: String {
        VideoTimestampParser.formatTimestamp(timestampSeconds)
    }
}

public struct VideoClaimVerificationReport: Equatable, Sendable {
    public let url: String
    public let videoTitle: String
    public let items: [VideoClaimCheckItem]
    public let summaryMarkdown: String
    public let generatedAt: Date

    public init(
        url: String,
        videoTitle: String,
        items: [VideoClaimCheckItem],
        summaryMarkdown: String,
        generatedAt: Date = Date()
    ) {
        self.url = url
        self.videoTitle = videoTitle
        self.items = items
        self.summaryMarkdown = summaryMarkdown
        self.generatedAt = generatedAt
    }
}

// MARK: - Deterministic Timestamp Parser & Script Builder

/// Parses `[MM:SS]` and `[HH:MM:SS]` timestamp annotations into exact seconds and builds
/// safe HTML5 `<video>` seek scripts.
public enum VideoTimestampParser {
    /// Formats a duration in seconds as `[MM:SS]` (or `[H:MM:SS]` when >= 1 hour).
    public static func formatTimestamp(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "[%d:%02d:%02d]", hours, minutes, secs)
        }
        return String(format: "[%02d:%02d]", minutes, secs)
    }

    /// Parses all `[MM:SS]` and `[HH:MM:SS]` markers from `text` into ordered unique references.
    public static func parseTimestamps(in text: String) -> [VideoTimestampReference] {
        guard let regex = try? NSRegularExpression(
            pattern: #"\[(?:([0-9]{1,2}):)?([0-9]{1,2}):([0-5][0-9])\]"#
        ) else {
            return []
        }

        let lines = text.components(separatedBy: .newlines)
        var seenSeconds: Set<Int> = []
        var results: [VideoTimestampReference] = []

        for line in lines {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            let matches = regex.matches(in: line, options: [], range: range)
            for match in matches where match.numberOfRanges >= 4 {
                guard let fullRange = Range(match.range(at: 0), in: line),
                      let minRange = Range(match.range(at: 2), in: line),
                      let secRange = Range(match.range(at: 3), in: line),
                      let minutes = Int(line[minRange]),
                      let secs = Int(line[secRange])
                else { continue }

                var hours = 0
                if match.range(at: 1).location != NSNotFound,
                   let hourRange = Range(match.range(at: 1), in: line),
                   let parsedHours = Int(line[hourRange])
                {
                    hours = parsedHours
                }

                let totalSeconds = hours * 3600 + minutes * 60 + secs
                guard seenSeconds.insert(totalSeconds).inserted else { continue }

                let label = String(line[fullRange])
                let excerpt = line
                    .replacingOccurrences(of: label, with: "")
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-•:：")))

                results.append(
                    VideoTimestampReference(
                        label: label,
                        seconds: Double(totalSeconds),
                        excerpt: excerpt.isEmpty ? label : String(excerpt.prefix(120))
                    )
                )
            }
        }

        return results
    }

    /// Extracts caption cues containing quantitative numbers, percentages, currencies, or statistics
    /// for one-click fact verification.
    public static func extractQuantitativeClaimCues(from captions: [VideoCaptionCue]) -> [VideoCaptionCue] {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?:[0-9]+(?:\.[0-9]+)?\s*(?:%|％|倍|萬|億|千|GB|TB|ms|fps|美元|元|年|million|billion|percent)|(?:NT\$|US\$|\$)[0-9])"#,
            options: [.caseInsensitive]
        ) else {
            return []
        }

        return captions.filter { cue in
            let range = NSRange(cue.text.startIndex..<cue.text.endIndex, in: cue.text)
            return regex.firstMatch(in: cue.text, options: [], range: range) != nil
        }
    }

    /// Builds a safe JS snippet seeking the active HTML5 `<video>` element to `seconds`.
    public static func makeSeekScript(seconds: Double) -> String {
        let clamped = max(0, seconds)
        let literal = IntelligenceJSONHelper.encodeJSONLiteral(["seconds": clamped])
        return """
        (function(payload){
          if (typeof document === "undefined") { return { seeked: false }; }
          var videos = document.querySelectorAll('video');
          if (!videos || videos.length === 0) { return { seeked: false }; }
          var target = videos[0];
          for (var i = 0; i < videos.length; i++) {
            if (!videos[i].paused || videos[i].readyState >= 2) { target = videos[i]; break; }
          }
          var sec = Number(payload.seconds) || 0;
          if (isFinite(target.duration) && target.duration > 0) {
            sec = Math.min(Math.max(0, sec), target.duration);
          }
          target.currentTime = sec;
          return { seeked: true, currentTime: target.currentTime };
        })(\(literal));
        """
    }
}

// MARK: - VideoTimelineAssistant Controller

/// Silent video timeline Q&A, clickable `[MM:SS]` seeking, and quantitative claim fact-checker.
@MainActor
public final class VideoTimelineAssistant: ObservableObject {
    @Published public private(set) var currentVideo: VideoPageMetadata?
    @Published public private(set) var isWorking: Bool = false
    @Published public private(set) var latestAnswer: VideoTimelineAnswer?
    @Published public private(set) var latestVerificationReport: VideoClaimVerificationReport?
    @Published public private(set) var lastSeekSeconds: Double?
    @Published public private(set) var lastErrorMessage: String?

    /// Primary Phase B seek callback: receives exact target timestamp in seconds.
    public var onSeekToSeconds: (@MainActor (_ seconds: Double) -> Void)?

    /// Optional script execution hook for Phase B `CefLiveDebugBridge` `<video>.currentTime` seek.
    public var onExecuteSeekScript: (@MainActor (_ targetID: String, _ script: String) async throws -> Bool)?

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

    /// Loads or updates active webpage video metadata (blocked immediately on Zero-AI domains).
    @discardableResult
    public func updateVideoContext(_ metadata: VideoPageMetadata) -> Bool {
        if securityGate.isZeroAiBlocked(url: metadata.url) {
            currentVideo = nil
            lastErrorMessage = IntelligenceError.zeroAiBlocked(url: metadata.url).localizedDescription
            return false
        }
        currentVideo = metadata
        lastErrorMessage = nil
        return true
    }

    /// Asks where a specific topic appears in the video and returns clickable `[MM:SS]` timestamps.
    /// Set `useLLM = true` for real `OraAIClient` synthesis or `false` for fast offline caption/chapter search.
    @discardableResult
    public func ask(
        question rawQuestion: String,
        video explicitVideo: VideoPageMetadata? = nil,
        useLLM: Bool = true
    ) async throws -> VideoTimelineAnswer {
        let question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else {
            throw IntelligenceError.emptyInput("請輸入想查詢的影片主題或問題。")
        }

        guard let video = explicitVideo ?? currentVideo else {
            throw IntelligenceError.noVideoContext
        }

        isWorking = true
        lastErrorMessage = nil
        defer { isWorking = false }

        do {
            try securityGate.assertAllowed(url: video.url)
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }

        guard video.hasTimelineContent else {
            let err = IntelligenceError.noVideoContext
            lastErrorMessage = err.localizedDescription
            throw err
        }
        currentVideo = video

        let matchedRefs = locateRelevantTimestamps(question: question, in: video)

        if !useLLM {
            let markdown: String
            if matchedRefs.isEmpty {
                markdown = "在字幕與章節中未找到與「\(question)」直接相符的時間點。"
            } else {
                let lines = matchedRefs.map { "- \($0.label) \($0.excerpt)" }
                markdown = "找到 \(matchedRefs.count) 個相關片段：\n" + lines.joined(separator: "\n")
            }
            let answer = VideoTimelineAnswer(
                question: question,
                answerMarkdown: markdown,
                timestamps: matchedRefs,
                usedLLM: false
            )
            latestAnswer = answer
            return answer
        }

        let timelineContext = formatTimelinePromptContext(for: video)
        let systemPrompt = """
        你是影片無聲時間軸定位助理。請嚴格根據提供的章節與字幕時間軸回答使用者的問題。
        規則：
        1. 每個提及的段落務必加上可點擊的 [MM:SS]（超過一小時用 [H:MM:SS]）時間戳。
        2. 回答精簡直接，不編造字幕中未出現的秒數或內容。
        """
        let userPrompt = """
        影片標題：\(video.title)
        網址：\(video.url)
        問題：\(question)

        時間軸資料：
        \(timelineContext)
        """

        do {
            let response = try await dispatcher.send(
                messages: [
                    OraAIMessage(role: .system, content: systemPrompt),
                    OraAIMessage(role: .user, content: userPrompt),
                ],
                temperature: 0.2,
                maxTokens: 900
            )
            let parsedTimestamps = VideoTimestampParser.parseTimestamps(in: response.content)
            let answer = VideoTimelineAnswer(
                question: question,
                answerMarkdown: response.content,
                timestamps: parsedTimestamps.isEmpty ? matchedRefs : parsedTimestamps,
                usedLLM: true
            )
            latestAnswer = answer
            return answer
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    /// Jumps the active `<video>` playback position to `seconds`.
    public func seek(to seconds: Double, targetID: String? = nil) {
        let duration = currentVideo?.durationSeconds ?? 0
        let clamped: Double
        if duration > 0 {
            clamped = min(max(0, seconds), duration)
        } else {
            clamped = max(0, seconds)
        }
        lastSeekSeconds = clamped
        onSeekToSeconds?(clamped)

        if let onExecuteSeekScript {
            let resolvedTarget = targetID ?? currentVideo?.targetID ?? DualTargetConstants.activeTabTargetID
            let script = VideoTimestampParser.makeSeekScript(seconds: clamped)
            Task { @MainActor in
                _ = try? await onExecuteSeekScript(resolvedTarget, script)
            }
        }
    }

    /// Convenience jump handler for any clicked `VideoTimestampReference` pill.
    public func seek(to reference: VideoTimestampReference) {
        seek(to: reference.seconds)
    }

    /// Extracts quantitative claims from video captions and dispatches real `OraAIClient` fact-checking.
    @discardableResult
    public func verifyMentionedClaims(
        in explicitVideo: VideoPageMetadata? = nil
    ) async throws -> VideoClaimVerificationReport {
        guard let video = explicitVideo ?? currentVideo else {
            throw IntelligenceError.noVideoContext
        }

        isWorking = true
        lastErrorMessage = nil
        defer { isWorking = false }

        do {
            try securityGate.assertAllowed(url: video.url)
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }

        let claimCues = VideoTimestampParser.extractQuantitativeClaimCues(from: video.captions)
        let candidateCues = claimCues.isEmpty ? Array(video.captions.prefix(8)) : Array(claimCues.prefix(10))
        guard !candidateCues.isEmpty else {
            let err = IntelligenceError.noVideoContext
            lastErrorMessage = err.localizedDescription
            throw err
        }

        let formattedClaims = candidateCues.map { cue in
            "\(VideoTimestampParser.formatTimestamp(cue.startSeconds)) \(cue.text)"
        }.joined(separator: "\n")

        let systemPrompt = """
        你是客觀數據查核員。請針對影片字幕中提及的數據、統計、年份或效能宣稱進行查核評估。
        請嚴格以 JSON 回傳：
        {"summary":"一句總覽","items":[{"timestampSeconds":90,"claim":"原文宣稱","verdict":"合理|待查證|疑有誤","explanation":"簡短查核依據"}]}
        """
        let userPrompt = """
        影片：\(video.title) (\(video.url))
        待查核字幕片段：
        \(formattedClaims)
        """

        do {
            let response = try await dispatcher.send(
                messages: [
                    OraAIMessage(role: .system, content: systemPrompt),
                    OraAIMessage(role: .user, content: userPrompt),
                ],
                temperature: 0.2,
                maxTokens: 1024
            )
            let report = Self.parseVerificationResponse(
                response.content,
                video: video,
                fallbackCues: candidateCues
            )
            latestVerificationReport = report
            return report
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    public func dismissError() {
        lastErrorMessage = nil
    }

    // MARK: - Local Retrieval & Prompt Formatting

    /// Ranks chapters and caption cues by query keyword/bigram overlap for instant timestamp discovery.
    public func locateRelevantTimestamps(
        question: String,
        in video: VideoPageMetadata,
        limit: Int = 6
    ) -> [VideoTimestampReference] {
        let tokens = Self.extractSearchTokens(from: question)
        guard !tokens.isEmpty else { return [] }

        var scored: [(score: Int, seconds: Double, excerpt: String)] = []

        for chapter in video.chapters {
            let score = Self.matchScore(text: chapter.title, tokens: tokens) * 2
            if score > 0 {
                scored.append((score, chapter.startSeconds, "章節：\(chapter.title)"))
            }
        }

        for cue in video.captions {
            let score = Self.matchScore(text: cue.text, tokens: tokens)
            if score > 0 {
                scored.append((score, cue.startSeconds, cue.text))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.seconds < rhs.seconds
        }

        var seenBuckets: Set<Int> = []
        var refs: [VideoTimestampReference] = []
        for entry in scored {
            let bucket = Int(entry.seconds)
            guard seenBuckets.insert(bucket).inserted else { continue }
            refs.append(
                VideoTimestampReference(
                    label: VideoTimestampParser.formatTimestamp(entry.seconds),
                    seconds: entry.seconds,
                    excerpt: String(entry.excerpt.prefix(120))
                )
            )
            if refs.count >= limit {
                break
            }
        }
        return refs
    }

    private func formatTimelinePromptContext(for video: VideoPageMetadata) -> String {
        var lines: [String] = []
        if !video.chapters.isEmpty {
            lines.append("[章節]")
            for chapter in video.chapters.prefix(30) {
                lines.append("\(VideoTimestampParser.formatTimestamp(chapter.startSeconds)) \(chapter.title)")
            }
        }
        if !video.captions.isEmpty {
            lines.append("[字幕軌道]")
            var charBudget = 7_500
            for cue in video.captions {
                let row = "\(VideoTimestampParser.formatTimestamp(cue.startSeconds)) \(cue.text)"
                if row.count > charBudget { break }
                lines.append(row)
                charBudget -= row.count
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func extractSearchTokens(from query: String) -> [String] {
        let lower = query.lowercased()
        var tokens: [String] = []

        // Word-level ASCII tokens.
        let wordParts = lower.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
        tokens.append(contentsOf: wordParts)

        // CJK 2-char bigrams for Traditional Chinese / Japanese queries without whitespace.
        let cjkChars = Array(lower).filter { ch in
            guard let scalar = ch.unicodeScalars.first else { return false }
            return (0x4E00...0x9FFF).contains(scalar.value)
        }
        if cjkChars.count >= 2 {
            for i in 0..<(cjkChars.count - 1) {
                tokens.append(String([cjkChars[i], cjkChars[i + 1]]))
            }
        } else if let single = cjkChars.first {
            tokens.append(String(single))
        }

        return Array(Set(tokens))
    }

    private static func matchScore(text: String, tokens: [String]) -> Int {
        let lower = text.lowercased()
        var score = 0
        for token in tokens where lower.contains(token) {
            score += token.count >= 3 ? 2 : 1
        }
        return score
    }

    private static func parseVerificationResponse(
        _ raw: String,
        video: VideoPageMetadata,
        fallbackCues: [VideoCaptionCue]
    ) -> VideoClaimVerificationReport {
        let cleaned = IntelligenceJSONHelper.stripCodeFences(from: raw)
        if let data = cleaned.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            let summary = (root["summary"] as? String) ?? ""
            let rawItems = root["items"] as? [[String: Any]] ?? []
            var items: [VideoClaimCheckItem] = []
            for entry in rawItems {
                guard let claim = entry["claim"] as? String, !claim.isEmpty else { continue }
                let ts = (entry["timestampSeconds"] as? Double)
                    ?? (entry["timestampSeconds"] as? Int).map(Double.init)
                    ?? fallbackCues.first?.startSeconds
                    ?? 0
                let verdict = (entry["verdict"] as? String) ?? "待查證"
                let explanation = (entry["explanation"] as? String) ?? ""
                items.append(
                    VideoClaimCheckItem(
                        claimText: claim,
                        timestampSeconds: ts,
                        verdict: verdict,
                        explanation: explanation
                    )
                )
            }
            return VideoClaimVerificationReport(
                url: video.url,
                videoTitle: video.title,
                items: items,
                summaryMarkdown: summary.isEmpty ? cleaned : summary
            )
        }

        let parsedTimestamps = VideoTimestampParser.parseTimestamps(in: raw)
        let fallbackItems: [VideoClaimCheckItem] = parsedTimestamps.map { ref in
            VideoClaimCheckItem(
                claimText: ref.excerpt,
                timestampSeconds: ref.seconds,
                verdict: "查核摘要",
                explanation: ref.excerpt
            )
        }
        return VideoClaimVerificationReport(
            url: video.url,
            videoTitle: video.title,
            items: fallbackItems,
            summaryMarkdown: raw.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
