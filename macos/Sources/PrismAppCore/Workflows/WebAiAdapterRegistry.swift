import Combine
import Darwin
import Foundation

// ============================================================================
// Project Prism for macOS — Web AI DOM Adapter Registry
// ============================================================================
// Provides resilient built-in DOM selector profiles for Gemini Web, ChatGPT
// Web, DeepSeek Web, Claude Web, and Muse Web, plus a Zero-Code 3-point custom
// adapter persistence layer (`O_NOFOLLOW + 0600` atomic JSON) so users can
// adapt any web chat UI immediately if selectors change.

/// Selector profile telling `MultiAiRelayEngine` how to type, submit, detect
/// streaming completion, and extract the latest assistant message on a web AI tab.
public struct WebAiDomAdapter: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let provider: WebAiProviderKind
    public let displayName: String
    /// Lowercase host suffixes matched against `URL.host` (e.g., `"chatgpt.com"`).
    public let hostPatterns: [String]
    /// Ordered fallback CSS selectors for the prompt input box (`textarea` or `[contenteditable="true"]`).
    public let inputSelectors: [String]
    /// Ordered fallback CSS selectors for the submit/send button.
    public let sendButtonSelectors: [String]
    /// Ordered fallback CSS selectors indicating the model is still streaming a response.
    public let streamingIndicatorSelectors: [String]
    /// Ordered fallback CSS selectors matching assistant response message blocks (last match = latest reply).
    public let responseContainerSelectors: [String]
    /// Whether pressing `Enter` (without Shift) submits the prompt if no send button is clickable.
    public let submitWithEnterKey: Bool

    /// Whether `buildObserveResponseScript` may fall back to generic main-container block scanning
    /// when `responseContainerSelectors` match nothing.
    ///
    /// Strictly `false` for known first-party platforms (Gemini, ChatGPT, Claude, DeepSeek) so
    /// an empty thinking state NEVER falls back to scraping left history sidebars, full multi-turn
    /// scroll wrappers, or footer disclaimers. Enabled only for Muse / custom adapters whose DOM
    /// class names vary dynamically.
    public var allowGenericDomFallback: Bool {
        switch provider {
        case .museWeb, .customRecorded:
            return true
        case .geminiWeb, .chatgptWeb, .claudeWeb, .deepseekWeb:
            return false
        }
    }

    public init(
        id: String,
        provider: WebAiProviderKind,
        displayName: String,
        hostPatterns: [String],
        inputSelectors: [String],
        sendButtonSelectors: [String],
        streamingIndicatorSelectors: [String],
        responseContainerSelectors: [String],
        submitWithEnterKey: Bool = true
    ) {
        self.id = id
        self.provider = provider
        self.displayName = displayName
        self.hostPatterns = hostPatterns
        self.inputSelectors = inputSelectors
        self.sendButtonSelectors = sendButtonSelectors
        self.streamingIndicatorSelectors = streamingIndicatorSelectors
        self.responseContainerSelectors = responseContainerSelectors
        self.submitWithEnterKey = submitWithEnterKey
    }

    public func matchesHost(_ rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else { return false }
        return hostPatterns.contains { pattern in
            let p = pattern.lowercased()
            return host == p || host.hasSuffix(".\(p)")
        }
    }
}

private struct CustomAdapterStorageEnvelope: Codable, Sendable {
    static let currentVersion = 1
    let version: Int
    let adapters: [WebAiDomAdapter]
}

/// `@MainActor` registry combining built-in provider adapters and user-recorded 3-point custom adapters.
@MainActor
public final class WebAiAdapterRegistry: ObservableObject {
    public static let shared = WebAiAdapterRegistry()
    public static let defaultFileName = "web_ai_adapters.json"

    /// Built-in resilient DOM profiles for the 5 primary web AI platforms.
    public static let builtInAdapters: [WebAiDomAdapter] = [
        WebAiDomAdapter(
            id: "builtin.gemini_web",
            provider: .geminiWeb,
            displayName: "Gemini 網頁版",
            hostPatterns: ["gemini.google.com"],
            inputSelectors: [
                "rich-textarea div[contenteditable='true']",
                "div.ql-editor[contenteditable='true']",
                "div[role='textbox'][contenteditable='true']",
                "textarea",
            ],
            sendButtonSelectors: [
                "button.send-button",
                "button.submit",
                "button[aria-label*='Send message']",
                "button[aria-label*='Send']",
                "button[aria-label*='傳送']",
                "button[aria-label*='提交']",
                "button[aria-label*='送出']",
            ],
            streamingIndicatorSelectors: [
                "button[aria-label*='Stop response']",
                "button[aria-label*='Stop']",
                "button[aria-label*='停止']",
                "model-response mat-progress-bar",
                "model-response .avatar_spinner_animation",
                ".pending-response",
            ],
            responseContainerSelectors: [
                "model-response message-content .markdown",
                "model-response .model-response-text .markdown",
                "model-response message-content",
                "model-response .model-response-text",
                ".response-container-content message-content",
                "structured-content-container .markdown",
                "message-content .markdown",
                "message-content",
            ],
            submitWithEnterKey: true
        ),
        WebAiDomAdapter(
            id: "builtin.chatgpt_web",
            provider: .chatgptWeb,
            displayName: "ChatGPT 網頁版",
            hostPatterns: ["chatgpt.com", "chat.openai.com"],
            inputSelectors: [
                "div#prompt-textarea[contenteditable='true']",
                "#prompt-textarea",
                "div.ProseMirror[contenteditable='true']",
                "textarea[name='prompt-textarea']",
                "textarea[data-id='root']",
                "div[role='textbox'][contenteditable='true']",
            ],
            sendButtonSelectors: [
                "button#composer-submit-button",
                "button[data-testid='send-button']",
                "button[aria-label*='Send prompt']",
                "button[aria-label*='Send']",
                "button[aria-label*='傳送']",
                "button[type='submit']",
            ],
            streamingIndicatorSelectors: [
                "button[data-testid='stop-button']",
                "button[aria-label*='Stop streaming']",
                "button[aria-label*='Stop generating']",
                "button[aria-label*='停止']",
            ],
            responseContainerSelectors: [
                "[data-message-author-role='assistant'] .markdown",
                "article[data-testid^='conversation-turn-'] [data-message-author-role='assistant'] .markdown",
                "[data-message-author-role='assistant']",
                "article[data-testid^='conversation-turn-'] [data-message-author-role='assistant']",
            ],
            submitWithEnterKey: true
        ),
        WebAiDomAdapter(
            id: "builtin.deepseek_web",
            provider: .deepseekWeb,
            displayName: "DeepSeek 網頁版",
            hostPatterns: ["chat.deepseek.com"],
            inputSelectors: [
                "textarea#chat-input",
                "textarea[placeholder*='DeepSeek']",
                "textarea",
                "div[role='textbox'][contenteditable='true']",
            ],
            sendButtonSelectors: [
                "div[role='button'][aria-disabled='false']",
                "button[aria-label*='Send']",
                "button[aria-label*='發送']",
                "button[type='submit']",
            ],
            streamingIndicatorSelectors: [
                "button[aria-label*='Stop']",
                "button[aria-label*='停止']",
                ".ds-loading",
            ],
            responseContainerSelectors: [
                ".ds-markdown",
                "[class*='assistant'] .markdown",
                ".message-content",
            ],
            submitWithEnterKey: true
        ),
        WebAiDomAdapter(
            id: "builtin.claude_web",
            provider: .claudeWeb,
            displayName: "Claude 網頁版",
            hostPatterns: ["claude.ai"],
            inputSelectors: [
                "div.ProseMirror[contenteditable='true']",
                "fieldset div[contenteditable='true']",
                "div[role='textbox'][contenteditable='true']",
            ],
            sendButtonSelectors: [
                "button[aria-label*='Send Message']",
                "button[aria-label*='Send message']",
                "button[aria-label*='傳送']",
            ],
            streamingIndicatorSelectors: [
                "button[aria-label*='Stop Response']",
                "button[aria-label*='Stop']",
                "[data-is-streaming='true']",
            ],
            responseContainerSelectors: [
                "[data-is-streaming='false'] .font-claude-message",
                ".font-claude-message",
                "[data-testid='chat-message-text']",
            ],
            submitWithEnterKey: true
        ),
        WebAiDomAdapter(
            id: "builtin.muse_web",
            provider: .museWeb,
            displayName: "Muse 網頁版",
            hostPatterns: ["muse.ai", "chat.muse.ai"],
            inputSelectors: [
                "textarea",
                "div[contenteditable='true']",
                "div[role='textbox'][contenteditable='true']",
                "div[role='textbox']",
                "input[type='text']",
            ],
            sendButtonSelectors: [
                "button[aria-label*='傳送']",
                "button[aria-label*='送出']",
                "button[aria-label*='Send']",
                "button[data-testid*='send']",
                "button[type='submit']",
            ],
            streamingIndicatorSelectors: [
                "button[aria-label*='Stop']",
                "button[aria-label*='停止']",
                "button[aria-label*='中斷']",
                "button[data-testid*='stop']",
                "[data-streaming='true']",
                "[data-is-streaming='true']",
            ],
            responseContainerSelectors: [
                "[data-role='assistant']",
                "[data-message-author-role='assistant']",
                "[data-author='assistant']",
                ".assistant-message",
                ".prose",
                "[class*='prose']",
                ".markdown",
                "[class*='markdown']",
                "[class*='assistant']",
                "[class*='response']",
                "[class*='message-content']",
                "article",
            ],
            submitWithEnterKey: true
        ),
    ]

    public static func defaultStorageFileURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent(".prism", isDirectory: true)
            .appendingPathComponent(defaultFileName)
    }

    @Published public private(set) var customAdapters: [WebAiDomAdapter] = []

    public let storageFileURL: URL?
    public let zeroAiGuard: OraAIZeroAIDomainGuard

    public init(
        storageFileURL: URL? = WebAiAdapterRegistry.defaultStorageFileURL(),
        zeroAiGuard: OraAIZeroAIDomainGuard = OraAIZeroAIDomainGuard()
    ) {
        self.storageFileURL = storageFileURL
        self.zeroAiGuard = zeroAiGuard
        try? reloadFromDisk()
    }

    /// All adapters, prioritizing user-defined custom adapters over built-ins.
    public var allAdapters: [WebAiDomAdapter] {
        customAdapters + Self.builtInAdapters
    }

    /// Resolves the best matching adapter for a live tab URL.
    public func adapter(forURL rawURL: String, preferredProvider: WebAiProviderKind? = nil) -> WebAiDomAdapter? {
        if let components = URLComponents(string: rawURL),
           let host = components.host?.lowercased(),
           !host.isEmpty
        {
            if let custom = customAdapters.first(where: { $0.matchesHost(host) }) {
                return custom
            }
            if let builtIn = Self.builtInAdapters.first(where: { $0.matchesHost(host) }) {
                return builtIn
            }
        }
        if let preferredProvider {
            return allAdapters.first(where: { $0.provider == preferredProvider })
        }
        return nil
    }

    /// Detects the likely `WebAiProviderKind` from a live tab URL.
    public func detectProvider(forURL rawURL: String) -> WebAiProviderKind {
        adapter(forURL: rawURL)?.provider ?? .customRecorded
    }

    /// Registers or updates a 3-point custom web AI adapter (input, send button, response container)
    /// and persists atomically with `O_NOFOLLOW + 0600`.
    @discardableResult
    public func registerCustomAdapter(
        hostPattern rawHost: String,
        displayName rawDisplayName: String,
        inputSelector rawInput: String,
        sendButtonSelector rawSend: String,
        responseContainerSelector rawResponse: String,
        streamingIndicatorSelector rawStreaming: String? = nil,
        provider: WebAiProviderKind = .customRecorded
    ) throws -> WebAiDomAdapter {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty,
              !host.contains("/"),
              !host.contains("*"),
              !host.contains(where: { $0.isWhitespace })
        else {
            throw MultiAiRelayError.invalidCustomAdapter("網域名稱無效（請提供精確主機名，不可含萬用字元或路徑）：\(rawHost)")
        }

        let syntheticOrigin = "https://\(host)"
        if zeroAiGuard.isBlocked(url: syntheticOrigin, policy: .safeDefault) {
            throw MultiAiRelayError.zeroAiDomainBlocked(targetID: host, url: syntheticOrigin)
        }

        let inputSel = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let sendSel = rawSend.trimmingCharacters(in: .whitespacesAndNewlines)
        let respSel = rawResponse.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inputSel.isEmpty, !sendSel.isEmpty, !respSel.isEmpty else {
            throw MultiAiRelayError.invalidCustomAdapter("輸入框、送出按鈕與回覆區選擇器皆不可為空。")
        }

        let cleanName = rawDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let streamingList: [String]
        if let rawStreaming, !rawStreaming.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            streamingList = [rawStreaming.trimmingCharacters(in: .whitespacesAndNewlines)]
        } else {
            streamingList = ["button[aria-label*='Stop']", "button[aria-label*='停止']", "[data-is-streaming='true']", "[data-streaming='true']"]
        }

        let adapter = WebAiDomAdapter(
            id: "custom.\(host)",
            provider: provider,
            displayName: cleanName.isEmpty ? host : cleanName,
            hostPatterns: [host],
            inputSelectors: [inputSel],
            sendButtonSelectors: [sendSel],
            streamingIndicatorSelectors: streamingList,
            responseContainerSelectors: [respSel],
            submitWithEnterKey: true
        )

        var next = customAdapters
        if let idx = next.firstIndex(where: { $0.id == adapter.id }) {
            next[idx] = adapter
        } else {
            next.append(adapter)
        }

        try persistCustomAdapters(next)
        customAdapters = next
        return adapter
    }

    @discardableResult
    public func removeCustomAdapter(id: String) throws -> Bool {
        guard let idx = customAdapters.firstIndex(where: { $0.id == id }) else {
            return false
        }
        var next = customAdapters
        next.remove(at: idx)
        try persistCustomAdapters(next)
        customAdapters = next
        return true
    }

    public func reloadFromDisk() throws {
        guard let url = storageFileURL, FileManager.default.fileExists(atPath: url.path) else {
            customAdapters = []
            return
        }
        let data = try Self.readNoFollow(at: url)
        guard !data.isEmpty else {
            customAdapters = []
            return
        }
        let decoded = try JSONDecoder().decode(CustomAdapterStorageEnvelope.self, from: data)
        customAdapters = decoded.adapters.filter { entry in
            guard !entry.hostPatterns.isEmpty,
                  !entry.inputSelectors.isEmpty,
                  !entry.responseContainerSelectors.isEmpty
            else {
                return false
            }
            return entry.hostPatterns.allSatisfy { host in
                !zeroAiGuard.isBlocked(url: "https://\(host)", policy: .safeDefault)
            }
        }
    }

    // MARK: - Atomic `O_NOFOLLOW + 0600` Persistence

    private func persistCustomAdapters(_ list: [WebAiDomAdapter]) throws {
        guard let destinationURL = storageFileURL else { return }
        let envelope = CustomAdapterStorageEnvelope(
            version: CustomAdapterStorageEnvelope.currentVersion,
            adapters: list
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = try encoder.encode(envelope)
        try Self.writeAtomically0600(data: payload, to: destinationURL)
    }

    private static func readNoFollow(at url: URL) throws -> Data {
        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW) }
        guard fd >= 0 else {
            throw MultiAiRelayError.storageFailure(path: url.path, detail: "open failed (errno=\(errno))")
        }
        defer { Darwin.close(fd) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw MultiAiRelayError.storageFailure(path: url.path, detail: "read failed (errno=\(errno))")
            }
            if n == 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }

    private static func writeAtomically0600(data: Data, to destinationURL: URL) throws {
        let fm = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        }
        let tempURL = parentDir.appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = tempURL.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(0o600)) }
        guard fd >= 0 else {
            throw MultiAiRelayError.storageFailure(path: tempURL.path, detail: "open temp failed (errno=\(errno))")
        }
        var shouldUnlink = true
        defer {
            Darwin.close(fd)
            if shouldUnlink {
                tempURL.path.withCString { _ = Darwin.unlink($0) }
            }
        }
        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
            throw MultiAiRelayError.storageFailure(path: tempURL.path, detail: "fchmod 0600 failed")
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var total = 0
            while total < raw.count {
                let n = Darwin.write(fd, base.advanced(by: total), raw.count - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw MultiAiRelayError.storageFailure(path: tempURL.path, detail: "write failed (errno=\(errno))")
                }
                total += n
            }
        }
        guard Darwin.fsync(fd) == 0 else {
            throw MultiAiRelayError.storageFailure(path: tempURL.path, detail: "fsync failed")
        }
        let renamed = tempURL.path.withCString { src in
            destinationURL.path.withCString { dst in Darwin.rename(src, dst) }
        }
        guard renamed == 0 else {
            throw MultiAiRelayError.storageFailure(path: destinationURL.path, detail: "rename failed (errno=\(errno))")
        }
        shouldUnlink = false
        _ = destinationURL.path.withCString { Darwin.chmod($0, mode_t(0o600)) }
    }
}
