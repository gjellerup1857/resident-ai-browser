import Combine
import Foundation
import PrismCoreService

// ============================================================================
// Project Prism for macOS — Multi-AI Tab Relay Orchestrator Engine
// ============================================================================
// `@MainActor` state machine that orchestrates multi-turn automated dialogues
// across live non-incognito web AI tabs (Gemini, ChatGPT, DeepSeek, Claude,
// Muse, or custom recorded web chat tabs) without requiring external API keys.
//
// Security invariants:
// - Enforces `OraAIZeroAIDomainGuard` before start and before every single turn.
// - Rejects Incognito tabs and immediately aborts on mid-session origin drift.
// - Scrubs invisible control/zero-width characters and wraps forwarded messages
//   in explicit relay data delimiters to mitigate cross-tab prompt injection.
// - Enforces hard upper bounds on rounds (<= 20), per-turn timeout (<= 300s),
//   and forwarded character length (<= 16,000 chars), plus instant Emergency Stop.

/// Live metadata snapshot of a browser tab inspected by `MultiAiRelayEngine`.
public struct RelayTabInspectionSnapshot: Sendable, Equatable {
    public let targetID: String
    public let url: String
    public let title: String
    public let isIncognito: Bool

    public init(targetID: String, url: String, title: String, isIncognito: Bool = false) {
        self.targetID = targetID
        self.url = url
        self.title = title
        self.isIncognito = isIncognito
    }
}

/// Snapshot of a web AI tab's latest assistant message and streaming indicator.
public struct RelayResponseObservation: Sendable, Equatable {
    public let latestMessageText: String
    public let messageCount: Int
    public let isStreaming: Bool

    public init(latestMessageText: String, messageCount: Int, isStreaming: Bool) {
        self.latestMessageText = latestMessageText
        self.messageCount = messageCount
        self.isStreaming = isStreaming
    }
}

/// Abstract tab transport allowing `MultiAiRelayEngine` to drive live CEF tabs
/// or deterministic test doubles.
@MainActor
public protocol MultiAiRelayTabTransport: AnyObject {
    func inspectTab(targetID: String) async throws -> RelayTabInspectionSnapshot?
    func listAvailableTabs() async throws -> [RelayTabInspectionSnapshot]
    func sendPrompt(
        to targetID: String,
        text: String,
        adapter: WebAiDomAdapter
    ) async throws
    func observeLatestResponse(
        on targetID: String,
        adapter: WebAiDomAdapter
    ) async throws -> RelayResponseObservation
}

/// Live transport backed by `DualTargetCdpBridge` (reading/acting on real non-incognito tabs).
@MainActor
public final class LiveBrowserRelayTransport: MultiAiRelayTabTransport {
    private let bridgeProvider: @MainActor () -> DualTargetCdpBridge?

    public init(bridgeProvider: @escaping @MainActor () -> DualTargetCdpBridge?) {
        self.bridgeProvider = bridgeProvider
    }

    public func inspectTab(targetID: String) async throws -> RelayTabInspectionSnapshot? {
        guard let bridge = bridgeProvider(),
              let snapshot = bridge.resolveTargetSnapshot(for: targetID)
        else {
            return nil
        }
        return RelayTabInspectionSnapshot(
            targetID: snapshot.targetID,
            url: snapshot.url,
            title: snapshot.title,
            isIncognito: false
        )
    }

    public func listAvailableTabs() async throws -> [RelayTabInspectionSnapshot] {
        guard let bridge = bridgeProvider() else { return [] }
        let targets = try bridge.listTargets()
        return targets
            .filter { $0.kind == .mainTab && !$0.isZeroAiBlocked }
            .map {
                RelayTabInspectionSnapshot(
                    targetID: $0.targetId,
                    url: $0.url,
                    title: $0.title,
                    isIncognito: false
                )
            }
    }

    public func sendPrompt(
        to targetID: String,
        text: String,
        adapter: WebAiDomAdapter
    ) async throws {
        guard let bridge = bridgeProvider() else {
            throw MultiAiRelayError.transportFailure(targetID: targetID, detail: "無使用中的瀏覽器視窗")
        }
        let page = try bridge.readPage(targetID: targetID, mode: .axTree, deltaSinceRev: nil, maxTokens: 2048)
        _ = try bridge.executeAction(
            ActionRequest(
                targetId: targetID,
                axtreeRev: page.axtreeRev,
                action: .type,
                nodeId: nil,
                value: text,
                sourceOrigin: adapter.hostPatterns.first.map { "https://\($0)" }
            )
        )
        if adapter.submitWithEnterKey {
            let postType = try bridge.readPage(targetID: targetID, mode: .axTree, deltaSinceRev: nil, maxTokens: 512)
            _ = try bridge.executeAction(
                ActionRequest(
                    targetId: targetID,
                    axtreeRev: postType.axtreeRev,
                    action: .pressKey,
                    nodeId: nil,
                    value: "Enter",
                    sourceOrigin: nil
                )
            )
        }
    }

    public func observeLatestResponse(
        on targetID: String,
        adapter: WebAiDomAdapter
    ) async throws -> RelayResponseObservation {
        guard let bridge = bridgeProvider() else {
            throw MultiAiRelayError.transportFailure(targetID: targetID, detail: "無使用中的瀏覽器視窗")
        }
        let page = try bridge.readPage(targetID: targetID, mode: .reader, deltaSinceRev: nil, maxTokens: 4096)
        let content = page.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let paragraphs = content
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let latest = paragraphs.last ?? content
        let streamingMarkers = ["Stop generating", "Stop response", "停止生成", "停止回應"]
        let isStreaming = streamingMarkers.contains { content.localizedCaseInsensitiveContains($0) }
        return RelayResponseObservation(
            latestMessageText: latest,
            messageCount: paragraphs.count,
            isStreaming: isStreaming
        )
    }
}

/// Core `@MainActor` Multi-AI Tab Relay state machine.
@MainActor
public final class MultiAiRelayEngine: ObservableObject {
    public static let minParticipants = 2
    public static let maxParticipants = 5

    @Published public private(set) var state: MultiAiRelayState = .idle
    @Published public private(set) var transcript: [MultiAiRelayTranscriptEntry] = []
    @Published public private(set) var participants: [MultiAiRelayParticipant] = []
    @Published public var mode: MultiAiRelayMode = .pingPong
    @Published public var guardrails: MultiAiRelayGuardrails = MultiAiRelayGuardrails()
    @Published public var initialPrompt: String = ""

    public let adapterRegistry: WebAiAdapterRegistry
    public let zeroAiGuard: OraAIZeroAIDomainGuard
    public var pollIntervalMs: Int = 250

    private var activeTask: Task<Void, Never>?
    private var isPausedFlag: Bool = false
    private var pauseContinuation: CheckedContinuation<Void, Never>?
    private var approvalContinuation: CheckedContinuation<String?, Never>?

    public init(
        adapterRegistry: WebAiAdapterRegistry = .shared,
        zeroAiGuard: OraAIZeroAIDomainGuard = OraAIZeroAIDomainGuard()
    ) {
        self.adapterRegistry = adapterRegistry
        self.zeroAiGuard = zeroAiGuard
    }

    deinit {
        activeTask?.cancel()
    }

    // MARK: - Participant & Prompt Sanitization Helpers

    public func setParticipants(_ newParticipants: [MultiAiRelayParticipant]) {
        guard !state.isActive else { return }
        participants = newParticipants
    }

    /// Strips invisible zero-width and dangerous ASCII control characters, caps length, and wraps
    /// the forwarded message in explicit Prism relay delimiters to resist prompt injection.
    public static func sanitizeAndWrapRelayMessage(
        rawText: String,
        senderDisplayName: String,
        round: Int,
        maxRounds: Int,
        receiverRolePrompt: String,
        maxChars: Int
    ) -> String {
        let forbiddenScalars: Set<UInt32> = [
            0x200B, // ZERO WIDTH SPACE
            0x200C, // ZERO WIDTH NON-JOINER
            0x200D, // ZERO WIDTH JOINER
            0x200E, // LEFT-TO-RIGHT MARK
            0x200F, // RIGHT-TO-LEFT MARK
            0x202A, 0x202B, 0x202C, 0x202D, 0x202E, // Bidi overrides
            0xFEFF, // BOM
        ]

        var cleaned = String()
        cleaned.reserveCapacity(min(rawText.count, maxChars))
        for scalar in rawText.unicodeScalars {
            if forbiddenScalars.contains(scalar.value) {
                continue
            }
            if scalar.value < 0x20 && scalar.value != 0x0A && scalar.value != 0x09 {
                continue
            }
            cleaned.unicodeScalars.append(scalar)
        }

        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedMax = MultiAiRelayGuardrails.clampForwardedChars(maxChars)
        if cleaned.count > boundedMax {
            let prefixEnd = cleaned.index(cleaned.startIndex, offsetBy: boundedMax)
            cleaned = String(cleaned[..<prefixEnd]) + "\n[...已達 Prism 安全字數上限截斷]"
        }

        let cleanSender = senderDisplayName
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let cleanRole = receiverRolePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = [
            "[Prism Multi-AI Relay | Round \(round)/\(maxRounds) | From: \(cleanSender)]",
            "---",
            cleaned,
            "---",
        ]
        if !cleanRole.isEmpty {
            lines.append(cleanRole)
        }
        return lines.joined(separator: "\n")
    }

    /// Canonicalizes an HTTP(S) URL to `scheme://host[:port]` for origin-drift enforcement.
    public static func canonicalOrigin(for rawURL: String) -> String? {
        guard let components = URLComponents(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return nil
        }
        if let port = components.port {
            let isDefault = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            return isDefault ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    // MARK: - Orchestration Lifecycle

    /// Starts a Multi-AI Tab Relay session asynchronously and returns once the loop finishes or stops.
    public func start(
        participants inputParticipants: [MultiAiRelayParticipant],
        initialPrompt rawPrompt: String,
        mode: MultiAiRelayMode,
        guardrails inputGuardrails: MultiAiRelayGuardrails = MultiAiRelayGuardrails(),
        transport: MultiAiRelayTabTransport,
        policy: SecurityPolicyConfig = .safeDefault
    ) async throws {
        guard !state.isActive else {
            throw MultiAiRelayError.alreadyRunning
        }

        guard inputParticipants.count >= Self.minParticipants else {
            throw MultiAiRelayError.insufficientParticipants(minimumRequired: Self.minParticipants)
        }
        guard inputParticipants.count <= Self.maxParticipants else {
            throw MultiAiRelayError.tooManyParticipants(maximumAllowed: Self.maxParticipants)
        }

        let trimmedPrompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            throw MultiAiRelayError.emptyInitialPrompt
        }

        let safeGuardrails = MultiAiRelayGuardrails(
            maxRounds: inputGuardrails.maxRounds,
            perTurnTimeoutSeconds: inputGuardrails.perTurnTimeoutSeconds,
            domStabilityWindowMs: inputGuardrails.domStabilityWindowMs,
            maxForwardedChars: inputGuardrails.maxForwardedChars,
            requireHumanApprovalPerTurn: inputGuardrails.requireHumanApprovalPerTurn
        )

        self.participants = inputParticipants
        self.initialPrompt = trimmedPrompt
        self.mode = mode
        self.guardrails = safeGuardrails
        self.transcript = []
        self.isPausedFlag = false
        self.state = .validating

        // Pre-flight validation across all participating tabs (Fail-Closed).
        do {
            for participant in inputParticipants {
                try await validateParticipantTab(participant, transport: transport, policy: policy)
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            self.state = .failed(message)
            throw error
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runRelayLoop(
                participants: inputParticipants,
                initialPrompt: trimmedPrompt,
                mode: mode,
                guardrails: safeGuardrails,
                transport: transport,
                policy: policy
            )
        }
        self.activeTask = task
        await task.value
    }

    /// Launches the relay in a background `@MainActor` Task (convenient for SwiftUI button actions).
    public func startInBackground(
        participants inputParticipants: [MultiAiRelayParticipant],
        initialPrompt rawPrompt: String,
        mode: MultiAiRelayMode,
        guardrails inputGuardrails: MultiAiRelayGuardrails = MultiAiRelayGuardrails(),
        transport: MultiAiRelayTabTransport,
        policy: SecurityPolicyConfig = .safeDefault
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.start(
                participants: inputParticipants,
                initialPrompt: rawPrompt,
                mode: mode,
                guardrails: inputGuardrails,
                transport: transport,
                policy: policy
            )
        }
    }

    /// Pauses before the next turn dispatch.
    public func pause() {
        guard case .running(let round, _, _) = state else { return }
        isPausedFlag = true
        state = .paused(round: round)
    }

    /// Resumes a paused relay session.
    public func resume() {
        guard isPausedFlag else { return }
        isPausedFlag = false
        let cont = pauseContinuation
        pauseContinuation = nil
        cont?.resume()
    }

    /// Approves the currently pending turn forward (optionally with user-edited text).
    public func approvePendingForward(editedText: String? = nil) {
        guard case .awaitingHumanApproval(let pending) = state else { return }
        let payload = editedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalPayload = (payload?.isEmpty == false) ? payload! : pending.proposedPayload
        let cont = approvalContinuation
        approvalContinuation = nil
        cont?.resume(returning: finalPayload)
    }

    /// Rejects the pending turn forward and halts the relay cleanly.
    public func rejectPendingForward() {
        guard case .awaitingHumanApproval = state else { return }
        let cont = approvalContinuation
        approvalContinuation = nil
        cont?.resume(returning: nil)
    }

    /// Immediate Kill Switch: cancels active loop, unblocks any pause/approval wait, and sets `.stopped`.
    public func emergencyStop() {
        isPausedFlag = false
        if let cont = pauseContinuation {
            pauseContinuation = nil
            cont.resume()
        }
        if let cont = approvalContinuation {
            approvalContinuation = nil
            cont.resume(returning: nil)
        }
        activeTask?.cancel()
        activeTask = nil
        if state.isActive {
            state = .stopped
        }
    }

    /// Exports the full relay transcript as clean Markdown for sharing or sending to Ora AI.
    public func exportTranscriptMarkdown() -> String {
        var lines: [String] = [
            "# Project Prism Multi-AI Relay 對話紀錄",
            "",
            "- **模式**：\(mode.displayName)",
            "- **參與者**：\(participants.map(\.displayName).joined(separator: "、"))",
            "- **初始主題**：\(initialPrompt)",
            "",
        ]
        for entry in transcript {
            lines.append("## Round \(entry.round) — \(entry.senderDisplayName)（\(entry.senderProvider.badgeShortName)）")
            if let receiver = entry.receiverDisplayName {
                lines.append("_轉發對象：\(receiver) · 耗時：\(entry.durationMs) ms_")
            }
            lines.append("")
            lines.append(entry.messageText)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Internal State Machine

    private func runRelayLoop(
        participants: [MultiAiRelayParticipant],
        initialPrompt: String,
        mode: MultiAiRelayMode,
        guardrails: MultiAiRelayGuardrails,
        transport: MultiAiRelayTabTransport,
        policy: SecurityPolicyConfig
    ) async {
        defer { activeTask = nil }

        let turnSchedule = buildTurnSchedule(
            participants: participants,
            mode: mode,
            maxRounds: guardrails.maxRounds
        )

        var pendingPayload = initialPrompt
        var previousSender: MultiAiRelayParticipant?

        for (stepIndex, turn) in turnSchedule.enumerated() {
            if Task.isCancelled {
                state = .stopped
                return
            }

            if isPausedFlag {
                state = .paused(round: turn.round)
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    self.pauseContinuation = cont
                }
                if Task.isCancelled {
                    state = .stopped
                    return
                }
            }

            let target = turn.participant

            // Step-by-step human approval gate (after the initial prompt or before every forward).
            if guardrails.requireHumanApprovalPerTurn, let prev = previousSender {
                let pending = MultiAiRelayPendingApproval(
                    round: turn.round,
                    fromParticipant: prev,
                    toParticipant: target,
                    proposedPayload: pendingPayload
                )
                state = .awaitingHumanApproval(pending)
                let decision = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                    self.approvalContinuation = cont
                }
                guard let approvedText = decision, !Task.isCancelled else {
                    transcript.append(
                        MultiAiRelayTranscriptEntry(
                            round: turn.round,
                            senderTargetID: prev.targetID,
                            senderDisplayName: prev.displayName,
                            senderProvider: prev.provider,
                            receiverTargetID: target.targetID,
                            receiverDisplayName: target.displayName,
                            messageText: "使用者取消本輪轉發",
                            status: .rejected
                        )
                    )
                    state = .stopped
                    return
                }
                pendingPayload = approvedText
            }

            let turnStart = DispatchTime.now().uptimeNanoseconds

            do {
                // Re-validate origin & Zero-AI before touching the tab on every single turn.
                try await validateParticipantTab(target, transport: transport, policy: policy)

                let adapter = adapterRegistry.adapter(
                    forURL: target.allowedOrigin,
                    preferredProvider: target.provider
                ) ?? WebAiAdapterRegistry.builtInAdapters[0]

                // Snapshot baseline response before sending so we detect genuinely new output.
                let baseline = try await transport.observeLatestResponse(on: target.targetID, adapter: adapter)

                state = .running(round: turn.round, activeTargetID: target.targetID, phase: "送出訊息給 \(target.displayName)")
                try await transport.sendPrompt(to: target.targetID, text: pendingPayload, adapter: adapter)

                state = .running(round: turn.round, activeTargetID: target.targetID, phase: "等待 \(target.displayName) 生成回覆")
                let replyText = try await waitForStableResponse(
                    target: target,
                    adapter: adapter,
                    baseline: baseline,
                    guardrails: guardrails,
                    transport: transport,
                    policy: policy
                )

                let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - turnStart) / 1_000_000)
                let nextParticipant = (stepIndex + 1 < turnSchedule.count) ? turnSchedule[stepIndex + 1].participant : nil

                transcript.append(
                    MultiAiRelayTranscriptEntry(
                        round: turn.round,
                        senderTargetID: target.targetID,
                        senderDisplayName: target.displayName,
                        senderProvider: target.provider,
                        receiverTargetID: nextParticipant?.targetID,
                        receiverDisplayName: nextParticipant?.displayName,
                        messageText: replyText,
                        status: .completed,
                        durationMs: elapsedMs
                    )
                )

                if let next = nextParticipant {
                    pendingPayload = Self.sanitizeAndWrapRelayMessage(
                        rawText: replyText,
                        senderDisplayName: target.displayName,
                        round: turn.round,
                        maxRounds: guardrails.maxRounds,
                        receiverRolePrompt: next.rolePrompt,
                        maxChars: guardrails.maxForwardedChars
                    )
                }
                previousSender = target
            } catch is CancellationError {
                state = .stopped
                return
            } catch {
                let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                transcript.append(
                    MultiAiRelayTranscriptEntry(
                        round: turn.round,
                        senderTargetID: target.targetID,
                        senderDisplayName: target.displayName,
                        senderProvider: target.provider,
                        messageText: detail,
                        status: .failed
                    )
                )
                state = .failed(detail)
                return
            }
        }

        state = .completed(totalRounds: guardrails.maxRounds)
    }

    private struct ScheduledTurn {
        let round: Int
        let participant: MultiAiRelayParticipant
    }

    private func buildTurnSchedule(
        participants: [MultiAiRelayParticipant],
        mode: MultiAiRelayMode,
        maxRounds: Int
    ) -> [ScheduledTurn] {
        var schedule: [ScheduledTurn] = []
        switch mode {
        case .pingPong:
            let pair = Array(participants.prefix(2))
            for r in 1...maxRounds {
                for p in pair {
                    schedule.append(ScheduledTurn(round: r, participant: p))
                }
            }
        case .roundRobin:
            for r in 1...maxRounds {
                for p in participants {
                    schedule.append(ScheduledTurn(round: r, participant: p))
                }
            }
        case .moderatorPanel:
            let moderator = participants[0]
            let panelists = Array(participants.dropFirst())
            for r in 1...maxRounds {
                for panelist in panelists {
                    schedule.append(ScheduledTurn(round: r, participant: panelist))
                }
                schedule.append(ScheduledTurn(round: r, participant: moderator))
            }
        }
        return schedule
    }

    private func validateParticipantTab(
        _ participant: MultiAiRelayParticipant,
        transport: MultiAiRelayTabTransport,
        policy: SecurityPolicyConfig
    ) async throws {
        guard let snapshot = try await transport.inspectTab(targetID: participant.targetID) else {
            throw MultiAiRelayError.targetNotFound(targetID: participant.targetID)
        }
        if snapshot.isIncognito {
            throw MultiAiRelayError.incognitoTabForbidden(targetID: participant.targetID)
        }
        if zeroAiGuard.isBlocked(url: snapshot.url, policy: policy) {
            throw MultiAiRelayError.zeroAiDomainBlocked(targetID: participant.targetID, url: snapshot.url)
        }
        guard let expectedOrigin = Self.canonicalOrigin(for: participant.allowedOrigin),
              let actualOrigin = Self.canonicalOrigin(for: snapshot.url),
              expectedOrigin == actualOrigin
        else {
            throw MultiAiRelayError.originDriftDetected(
                targetID: participant.targetID,
                expectedOrigin: participant.allowedOrigin,
                actualOrigin: snapshot.url
            )
        }
    }

    /// Dual streaming-completion detector: requires new non-empty text, `isStreaming == false`,
    /// and continuous DOM text stability for `guardrails.domStabilityWindowMs`.
    private func waitForStableResponse(
        target: MultiAiRelayParticipant,
        adapter: WebAiDomAdapter,
        baseline: RelayResponseObservation,
        guardrails: MultiAiRelayGuardrails,
        transport: MultiAiRelayTabTransport,
        policy: SecurityPolicyConfig
    ) async throws -> String {
        let timeoutNanos = UInt64(guardrails.perTurnTimeoutSeconds) * 1_000_000_000
        let stabilityNanos = UInt64(guardrails.domStabilityWindowMs) * 1_000_000
        let pollMs = max(10, pollIntervalMs)
        let startNanos = DispatchTime.now().uptimeNanoseconds

        var lastObservedText = baseline.latestMessageText
        var sawNewContent = false
        var stableSinceNanos: UInt64?

        while true {
            try Task.checkCancellation()

            let now = DispatchTime.now().uptimeNanoseconds
            if now - startNanos > timeoutNanos {
                throw MultiAiRelayError.turnTimedOut(
                    targetID: target.targetID,
                    timeoutSeconds: guardrails.perTurnTimeoutSeconds
                )
            }

            // Re-check origin drift during long streaming turns.
            try await validateParticipantTab(target, transport: transport, policy: policy)

            let obs = try await transport.observeLatestResponse(on: target.targetID, adapter: adapter)
            let trimmed = obs.latestMessageText.trimmingCharacters(in: .whitespacesAndNewlines)

            let isDifferentFromBaseline =
                !trimmed.isEmpty
                && (obs.messageCount > baseline.messageCount || trimmed != baseline.latestMessageText)

            if isDifferentFromBaseline {
                sawNewContent = true
            }

            if sawNewContent {
                if obs.isStreaming {
                    lastObservedText = trimmed
                    stableSinceNanos = nil
                } else if trimmed != lastObservedText {
                    lastObservedText = trimmed
                    stableSinceNanos = now
                } else {
                    if let since = stableSinceNanos {
                        if now - since >= stabilityNanos {
                            guard !trimmed.isEmpty else {
                                throw MultiAiRelayError.emptyResponseExtracted(targetID: target.targetID)
                            }
                            return trimmed
                        }
                    } else {
                        stableSinceNanos = now
                    }
                }
            }

            try await Task.sleep(for: .milliseconds(pollMs))
        }
    }
}
