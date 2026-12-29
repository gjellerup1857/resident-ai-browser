import Foundation
import Security

/// Strongly-typed identifiers for secrets persisted exclusively in macOS Keychain.
///
/// Never write any secret value associated with these identifiers to JSON, SQLite,
/// plist files, `UserDefaults`, or plaintext logs.
public enum SecretKeyIdentifier: Hashable, Sendable {
    case openRouterOAuthToken
    case openAiApiKey
    case anthropicApiKey
    case geminiApiKey
    case deepSeekApiKey
    case groqApiKey
    case localMcpBearerToken
    case cloudflareNamedTunnelToken
    case prismOfficialRelaySecret
    case customProvider(String)

    /// Built-in identifiers presented in macOS Settings -> AI Engine & Keys.
    public static let standardCases: [SecretKeyIdentifier] = [
        .openRouterOAuthToken,
        .openAiApiKey,
        .anthropicApiKey,
        .geminiApiKey,
        .deepSeekApiKey,
        .groqApiKey,
        .localMcpBearerToken,
    ]

    /// Stable Keychain `kSecAttrAccount` string for this identifier.
    public var accountName: String {
        switch self {
        case .openRouterOAuthToken:
            return "openrouter.oauth_token"
        case .openAiApiKey:
            return "provider.openai.api_key"
        case .anthropicApiKey:
            return "provider.anthropic.api_key"
        case .geminiApiKey:
            return "provider.gemini.api_key"
        case .deepSeekApiKey:
            return "provider.deepseek.api_key"
        case .groqApiKey:
            return "provider.groq.api_key"
        case .localMcpBearerToken:
            return "mcp.local.bearer_token"
        case .cloudflareNamedTunnelToken:
            return "mcp.remote.cloudflare_tunnel_token"
        case .prismOfficialRelaySecret:
            return "mcp.remote.prism_official_relay_secret"
        case .customProvider(let name):
            let normalized = Self.normalizeCustomProviderName(name)
            return "provider.custom.\(normalized)"
        }
    }

    /// Human-readable label safe to show in UI and diagnostics (contains no secret data).
    public var displayName: String {
        switch self {
        case .openRouterOAuthToken:
            return "OpenRouter OAuth Token"
        case .openAiApiKey:
            return "OpenAI API Key"
        case .anthropicApiKey:
            return "Anthropic API Key"
        case .geminiApiKey:
            return "Gemini API Key"
        case .deepSeekApiKey:
            return "DeepSeek API Key"
        case .groqApiKey:
            return "Groq API Key"
        case .localMcpBearerToken:
            return "Local MCP Bearer Token"
        case .cloudflareNamedTunnelToken:
            return "Cloudflare Named Tunnel Token"
        case .prismOfficialRelaySecret:
            return "Prism Official Relay Device Secret"
        case .customProvider(let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Custom Provider API Key" : "\(trimmed) API Key"
        }
    }

    /// Validates and returns the canonical Keychain account key, rejecting empty custom names.
    public func validatedAccountName() throws -> String {
        switch self {
        case .customProvider(let name):
            let normalized = Self.normalizeCustomProviderName(name)
            guard !normalized.isEmpty else {
                throw KeychainError.invalidIdentifier("Custom provider name must not be empty.")
            }
            return "provider.custom.\(normalized)"
        default:
            return accountName
        }
    }

    private static func normalizeCustomProviderName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(trimmed.unicodeScalars.count)
        for scalar in trimmed.unicodeScalars where allowed.contains(scalar) {
            scalars.append(scalar)
        }
        return String(String.UnicodeScalarView(scalars))
    }
}

/// Wrapper for secret values that prevents accidental plaintext leakage via string
/// interpolation, logging, or `Mirror`/`dump` inspection.
public struct RedactedSecretValue: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable, Sendable, Equatable {
    public static let redactedPlaceholder = "[REDACTED]"

    private let rawData: Data

    public init(data: Data) {
        self.rawData = data
    }

    public init(utf8String: String) {
        self.rawData = Data(utf8String.utf8)
    }

    public var description: String {
        Self.redactedPlaceholder
    }

    public var debugDescription: String {
        Self.redactedPlaceholder
    }

    public var customMirror: Mirror {
        Mirror(self, children: EmptyCollection())
    }

    public var isEmpty: Bool {
        rawData.isEmpty
    }

    public var byteCount: Int {
        rawData.count
    }

    /// Explicitly exposes the raw UTF-8 string solely at authorized call sites (e.g. HTTP auth headers).
    public func exposeUTF8String() -> String {
        String(decoding: rawData, as: UTF8.self)
    }

    /// Explicitly exposes the raw bytes solely at authorized call sites.
    public func exposeData() -> Data {
        rawData
    }

    /// Constant-time equality comparison to avoid leaking secret bytes via timing.
    public static func == (lhs: RedactedSecretValue, rhs: RedactedSecretValue) -> Bool {
        let lhsBytes = [UInt8](lhs.rawData)
        let rhsBytes = [UInt8](rhs.rawData)
        guard lhsBytes.count == rhsBytes.count else {
            return false
        }
        var diff: UInt8 = 0
        for idx in lhsBytes.indices {
            diff |= lhsBytes[idx] ^ rhsBytes[idx]
        }
        return diff == 0
    }
}

/// Errors surfaced by `KeychainStore` and its macOS `Security.framework` backend.
public enum KeychainError: Error, Sendable, Equatable, LocalizedError {
    case invalidIdentifier(String)
    case emptySecret
    case interactionNotAllowed
    case authenticationFailed
    case unexpectedDataFormat
    case osStatus(OSStatus, operation: String)

    public var errorDescription: String? {
        switch self {
        case .invalidIdentifier(let reason):
            return "Invalid Keychain identifier: \(reason)"
        case .emptySecret:
            return "Refusing to store an empty secret in macOS Keychain."
        case .interactionNotAllowed:
            return "macOS Keychain denied access because user interaction is not allowed (errSecInteractionNotAllowed)."
        case .authenticationFailed:
            return "macOS Keychain authentication failed (errSecAuthFailed)."
        case .unexpectedDataFormat:
            return "macOS Keychain returned an unexpected payload type."
        case .osStatus(let status, let operation):
            let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            return "macOS Keychain \(operation) failed (\(status)): \(message)"
        }
    }
}
