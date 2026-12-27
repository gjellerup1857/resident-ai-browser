import Foundation

/// Smart address bar parser and origin normalizer for Project Prism.
public enum AddressBarInputResolver: Sendable {
    public static let defaultHomeURL = "https://example.com"
    public static let blankURL = "about:blank"

    /// Resolves raw user input from the address bar into a safe navigable URL string.
    /// - Rejects dangerous executable schemes (`javascript:`, `data:`, `vbscript:`) by converting them to a search query.
    /// - Auto-completes `https://` for bare domains and `http://` for local loopback addresses.
    /// - Converts free-text queries into a DuckDuckGo search URL.
    public static func resolve(_ rawInput: String) -> String {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return blankURL
        }

        if trimmed.caseInsensitiveCompare(blankURL) == .orderedSame {
            return blankURL
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("javascript:") || lower.hasPrefix("data:") || lower.hasPrefix("vbscript:") || lower.hasPrefix("file:") {
            return searchURL(for: trimmed)
        }

        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let url = URL(string: trimmed), url.host != nil {
                return url.absoluteString
            }
            return searchURL(for: trimmed)
        }

        // Bare host, domain, localhost, or IPv4 without whitespace.
        if !trimmed.contains(where: { $0.isWhitespace }) {
            let candidateHost = trimmed.split(separator: "/", maxSplits: 1).first.map(String.init) ?? trimmed
            if isLoopbackHost(candidateHost) {
                let candidate = "http://\(trimmed)"
                if let url = URL(string: candidate), url.host != nil {
                    return url.absoluteString
                }
            } else if looksLikeDomainOrIP(candidateHost) {
                let candidate = "https://\(trimmed)"
                if let url = URL(string: candidate), url.host != nil {
                    return url.absoluteString
                }
            }
        }

        return searchURL(for: trimmed)
    }

    /// Extracts canonical origin (`scheme://host[:port]`) for Prism Shields per-site policy lookups.
    public static func origin(for urlString: String) -> String {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return "about:blank"
        }

        if let port = url.port {
            let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if !isDefaultPort {
                return "\(scheme)://\(host):\(port)"
            }
        }
        return "\(scheme)://\(host)"
    }

    /// Short display title derived from a URL before the page supplies a `<title>`.
    public static func displayTitle(for urlString: String) -> String {
        if urlString.caseInsensitiveCompare(blankURL) == .orderedSame {
            return "New Tab"
        }
        if let url = URL(string: urlString), let host = url.host, !host.isEmpty {
            return host
        }
        return urlString
    }

    /// Returns whether the URL uses HTTPS transport encryption.
    public static func isSecureTransport(_ urlString: String) -> Bool {
        guard let scheme = URL(string: urlString)?.scheme?.lowercased() else {
            return false
        }
        return scheme == "https"
    }

    private static func isLoopbackHost(_ hostPort: String) -> Bool {
        let host = hostPort.split(separator: ":", maxSplits: 1).first?.lowercased() ?? ""
        return host == "localhost" || host == "127.0.0.1" || host == "[::1]"
    }

    private static func looksLikeDomainOrIP(_ hostPort: String) -> Bool {
        let host = hostPort.split(separator: ":", maxSplits: 1).first.map(String.init) ?? hostPort
        guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else {
            return false
        }
        let labels = host.split(separator: ".")
        guard labels.count >= 2, let tld = labels.last, tld.count >= 2 else {
            return false
        }
        return labels.allSatisfy { label in
            !label.isEmpty && label.allSatisfy { ch in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")
            }
        }
    }

    private static func searchURL(for query: String) -> String {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "duckduckgo.com"
        components.path = "/"
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        return components.url?.absoluteString ?? "https://duckduckgo.com/"
    }
}
