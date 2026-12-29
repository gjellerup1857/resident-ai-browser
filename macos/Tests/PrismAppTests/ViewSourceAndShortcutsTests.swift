import AppKit
import Foundation
import PrismAppCore
import SwiftUI
import Testing

@Suite("View-Source URL Helper, HTML Processor, SSRF Guard & Developer Shortcuts")
struct ViewSourceAndShortcutsTests {

    // MARK: - 1. `ViewSourceURLHelper` Valid Parsing & Malicious Scheme Rejection

    @Test("ViewSourceURLHelper constructs and extracts valid http/https view-source URLs")
    func validViewSourceRoundTrip() {
        let httpsURL = "https://example.com/docs/index.html?lang=zh-TW#section-2"
        let wrappedHTTPS = ViewSourceURLHelper.makeViewSourceURL(for: httpsURL)
        #expect(wrappedHTTPS == "view-source:\(httpsURL)")
        #expect(ViewSourceURLHelper.isViewSourceURL(wrappedHTTPS ?? "") == true)
        #expect(ViewSourceURLHelper.extractTargetURL(from: wrappedHTTPS ?? "") == httpsURL)

        let httpURL = "http://example.org:8080/page"
        let wrappedHTTP = ViewSourceURLHelper.makeViewSourceURL(for: httpURL)
        #expect(wrappedHTTP == "view-source:\(httpURL)")
        #expect(ViewSourceURLHelper.isViewSourceURL(wrappedHTTP ?? "") == true)
        #expect(ViewSourceURLHelper.extractTargetURL(from: wrappedHTTP ?? "") == httpURL)

        // Uppercase scheme normalization works cleanly for both input & extraction.
        let mixedCaseWrapped = ViewSourceURLHelper.makeViewSourceURL(for: "  HTTPS://Swift.org/blog/  ")
        #expect(mixedCaseWrapped == "view-source:https://Swift.org/blog/")
        #expect(
            ViewSourceURLHelper.extractTargetURL(from: "VIEW-SOURCE:HTTPS://Swift.org/blog/")
                == "https://Swift.org/blog/"
        )
        #expect(ViewSourceURLHelper.isViewSourceURL("VIEW-SOURCE:https://example.com") == true)
    }

    @Test("ViewSourceURLHelper strictly rejects 8+ malicious/unsupported schemes, empty input, and double view-source nesting")
    func rejectsMaliciousSchemesAndNestedViewSource() {
        let maliciousTargets: [String] = [
            // 1. file:
            "file:///etc/passwd",
            // 2. javascript:
            "javascript:alert(document.cookie)",
            // 3. data:
            "data:text/html,<script>alert(1)</script>",
            // 4. prism:
            "prism://settings/security",
            // 5. vbscript:
            "vbscript:msgbox(1)",
            // 6. about:
            "about:blank",
            // 7. chrome-extension:
            "chrome-extension://nngceckbapebfimnlniiiahkandclblb/popup/index.html",
            // 8. blob:
            "blob:https://example.com/550e8400-e29b-41d4-a716-446655440000",
            // Additional disallowed cases: ftp, devtools, empty, whitespace, missing host, backslash, control chars
            "ftp://files.example.com/secret.txt",
            "devtools://devtools/bundled/inspector.html",
            "",
            "   \n\t  ",
            "https://",
            "http:///only-path",
            "https://example.com/a\\b",
            "https://example.com/\u{0000}evil",
            "https://example.com/has space",
            "view-source:https://example.com",
        ]

        for target in maliciousTargets {
            #expect(
                ViewSourceURLHelper.makeViewSourceURL(for: target) == nil,
                "Expected makeViewSourceURL to reject: \(target)"
            )
        }

        let maliciousViewSourceInputs: [String] = [
            "view-source:file:///etc/passwd",
            "view-source:javascript:alert(1)",
            "view-source:data:text/html,<h1>x</h1>",
            "view-source:prism://history",
            "view-source:vbscript:msgbox(1)",
            "view-source:about:blank",
            "view-source:chrome-extension://nngceckbapebfimnlniiiahkandclblb/popup/index.html",
            "view-source:blob:https://example.com/uuid",
            // Double-nesting prevention
            "view-source:view-source:https://example.com",
            "VIEW-SOURCE:view-source:http://example.com",
            "view-source: view-source:https://example.com",
            "view-source: https://example.com",
            // Empty / malformed
            "view-source:",
            "view-source:https://",
            "https://example.com",
            "",
        ]

        for candidate in maliciousViewSourceInputs {
            #expect(
                ViewSourceURLHelper.extractTargetURL(from: candidate) == nil,
                "Expected extractTargetURL to reject: \(candidate)"
            )
            #expect(
                ViewSourceURLHelper.isViewSourceURL(candidate) == false,
                "Expected isViewSourceURL to return false for: \(candidate)"
            )
        }
    }

    // MARK: - 2. SSRF Protection on Cookie-Free Network Fetcher

    @Test("ViewSourceFetcher blocks loopback, private RFC 1918, cloud metadata, IPv6 local, numeric IPv4, and credentialed URLs")
    func ssrfGuardBlocksPrivateAndLocalTargets() {
        let blockedURLs: [String] = [
            "http://localhost:9222/json",
            "http://127.0.0.1:8080/admin",
            "http://[::1]:3000/",
            "http://169.254.169.254/latest/meta-data/",
            "http://10.0.0.1/internal",
            "http://172.16.0.5/secret",
            "http://192.168.1.1/router",
            "http://100.64.0.1/cgnat",
            "http://0.0.0.0/",
            "http://metadata.google.internal/computeMetadata/v1/",
            "http://2130706433/", // decimal 127.0.0.1
            "http://0x7f000001/", // hex 127.0.0.1
            "http://127.1/", // shorthand loopback
            "http://[fe80::1]/",
            "http://[fc00::1]/",
            "http://[::ffff:127.0.0.1]/",
            "https://user:pass@example.com/",
            "file:///etc/hosts",
        ]

        for url in blockedURLs {
            let validation = ViewSourceFetcher.validatePublicFetchURL(url)
            if case .success(let accepted) = validation {
                Issue.record("SSRF guard unexpectedly allowed: \(accepted.absoluteString) from \(url)")
            }
        }

        // Public HTTPS/HTTP and valid `view-source:` targets pass validation.
        if case .success(let okURL) = ViewSourceFetcher.validatePublicFetchURL("https://example.com/page") {
            #expect(okURL.absoluteString == "https://example.com/page")
        } else {
            Issue.record("Expected public https://example.com/page to pass SSRF validation")
        }

        if case .success(let unwrappedURL) = ViewSourceFetcher.validatePublicFetchURL("view-source:https://swift.org/") {
            #expect(unwrappedURL.absoluteString == "https://swift.org/")
        } else {
            Issue.record("Expected view-source:https://swift.org/ to unwrap and pass SSRF validation")
        }
    }

    // MARK: - 3. HTML Line Splitting, Tokenization & Search Hit Counting

    @Test("ViewSourceDocumentProcessor splits CRLF/LF lines accurately and counts keyword hits across lines")
    func htmlSplittingTokenizingAndSearchCounting() {
        let cleanHTML = "<!DOCTYPE html>\r\n<html lang=\"zh-Hant\">\r\n<head>\n  <!-- Prism demo comment -->\n  <title>Prism Browser &amp; DevTools</title>\n</head>\n<body>\n  <main id=\"app\" data-theme=\"dark\">Prism prism PRISM</main>\n  <p class=\"note\">Welcome to Prism!</p>\n</body>\n</html>\n"

        let lines = ViewSourceDocumentProcessor.splitLines(cleanHTML)
        #expect(lines.count == 11)
        #expect(lines.first?.lineNumber == 1)
        #expect(lines.first?.text == "<!DOCTYPE html>")
        #expect(lines.last?.lineNumber == 11)
        #expect(lines.last?.text == "</html>")
        #expect(ViewSourceDocumentProcessor.splitLines("").isEmpty)

        // Case-insensitive search:
        // Line 4: 1 hit ("Prism"), Line 5: 1 hit ("Prism"), Line 8: 3 hits ("Prism", "prism", "PRISM"), Line 9: 1 hit ("Prism") -> total 6 hits across 4 lines.
        let ciResult = ViewSourceDocumentProcessor.search("prism", in: lines, caseSensitive: false)
        #expect(ciResult.totalMatches == 6)
        #expect(ciResult.matchingLineCount == 4)
        #expect(ciResult.matchingLineNumbers == [4, 5, 8, 9])
        #expect(ciResult.matchCountByLine[4] == 1)
        #expect(ciResult.matchCountByLine[5] == 1)
        #expect(ciResult.matchCountByLine[8] == 3)
        #expect(ciResult.matchCountByLine[9] == 1)

        // Case-sensitive search: "PRISM" appears only once on line 8.
        let csResult = ViewSourceDocumentProcessor.search("PRISM", in: lines, caseSensitive: true)
        #expect(csResult.totalMatches == 1)
        #expect(csResult.matchingLineNumbers == [8])
        #expect(csResult.matchCountByLine[8] == 1)

        // Empty query returns zero hits.
        let emptyResult = ViewSourceDocumentProcessor.search("", in: lines)
        #expect(emptyResult.totalMatches == 0)
        #expect(emptyResult.matchingLineNumbers.isEmpty)

        // Verify HTML syntax tokenizer identifies doctype, comment, tag name, attribute name/value, and entity.
        let doctypeTokens = ViewSourceDocumentProcessor.tokenizeHTMLLine("<!DOCTYPE html>")
        #expect(doctypeTokens.contains(ViewSourceToken(kind: .doctype, text: "<!DOCTYPE html>")))

        let commentTokens = ViewSourceDocumentProcessor.tokenizeHTMLLine("  <!-- Prism demo comment -->")
        #expect(commentTokens.contains(ViewSourceToken(kind: .comment, text: "<!-- Prism demo comment -->")))

        let tagTokens = ViewSourceDocumentProcessor.tokenizeHTMLLine("<main id=\"app\" data-theme='dark'>Hi &amp; bye</main>")
        #expect(tagTokens.contains(ViewSourceToken(kind: .tagName, text: "main")))
        #expect(tagTokens.contains(ViewSourceToken(kind: .attributeName, text: "id")))
        #expect(tagTokens.contains(ViewSourceToken(kind: .attributeValue, text: "\"app\"")))
        #expect(tagTokens.contains(ViewSourceToken(kind: .attributeName, text: "data-theme")))
        #expect(tagTokens.contains(ViewSourceToken(kind: .attributeValue, text: "'dark'")))
        #expect(tagTokens.contains(ViewSourceToken(kind: .entity, text: "&amp;")))

        // Highlighted attributed string builds cleanly in both dark & light themes (including CJK & emoji).
        let sampleLine = "<title>Prism 瀏覽器 🔍 &amp; DevTools</title>"
        let darkAttr = ViewSourceDocumentProcessor.highlightedAttributedString(
            for: sampleLine,
            searchQuery: "瀏覽器",
            colorScheme: .dark,
            isCurrentMatchLine: true
        )
        let lightAttr = ViewSourceDocumentProcessor.highlightedAttributedString(
            for: sampleLine,
            searchQuery: "Prism",
            colorScheme: .light,
            isCurrentMatchLine: false
        )
        #expect(String(darkAttr.characters) == sampleLine)
        #expect(String(lightAttr.characters) == sampleLine)
    }

    // MARK: - 4. All 7 macOS Brave/Chrome Developer Shortcuts Exact Matching

    @Test("DeveloperShortcutMatcher precisely matches all 7 macOS developer shortcuts and rejects collisions")
    func developerShortcutsExactMatching() {
        #expect(DeveloperShortcutAction.allCases.count == 7)

        let expectedTable: [(key: String, modifiers: NSEvent.ModifierFlags, action: DeveloperShortcutAction, display: String)] = [
            ("i", [.option, .command], .toggleDevTools, "⌥⌘I"),
            ("j", [.option, .command], .openConsole, "⌥⌘J"),
            ("c", [.command, .shift], .inspectElement, "⌘⇧C"),
            ("m", [.command, .shift], .toggleDeviceToolbar, "⌘⇧M"),
            ("u", [.option, .command], .viewPageSource, "⌥⌘U"),
            ("p", [.command], .printPage, "⌘P"),
            ("s", [.command], .savePage, "⌘S"),
        ]

        let matcher = DeveloperShortcutMatcher()
        for row in expectedTable {
            #expect(
                DeveloperShortcutMatcher.match(key: row.key, modifiers: row.modifiers) == row.action,
                "Failed exact match for \(row.display)"
            )
            // Uppercase key character (common when Shift is held) must also match.
            #expect(
                matcher.match(key: row.key.uppercased(), modifiers: row.modifiers) == row.action,
                "Failed uppercase match for \(row.display)"
            )
            // Unrelated hardware flags (CapsLock / Function / NumericPad) must not break matching.
            let withBenignFlags = row.modifiers.union([.capsLock, .function])
            #expect(
                DeveloperShortcutMatcher.match(key: row.key, modifiers: withBenignFlags) == row.action,
                "Benign flags broke match for \(row.display)"
            )
            #expect(row.action.displayShortcut == row.display)
            #expect(row.action.keyEquivalent == row.key)
            #expect(row.action.modifierFlags == row.modifiers)
            #expect(!row.action.localizedTitle.isEmpty)
        }

        // Strict negative collision checks (must NOT misfire on ordinary browser/edit shortcuts).
        #expect(DeveloperShortcutMatcher.match(key: "c", modifiers: [.command]) == nil) // ⌘C is Copy, not Inspect
        #expect(DeveloperShortcutMatcher.match(key: "m", modifiers: [.command]) == nil) // ⌘M is Minimize, not Device Toolbar
        #expect(DeveloperShortcutMatcher.match(key: "i", modifiers: [.command]) == nil) // missing Option
        #expect(DeveloperShortcutMatcher.match(key: "u", modifiers: [.command]) == nil) // missing Option
        #expect(DeveloperShortcutMatcher.match(key: "j", modifiers: [.command]) == nil) // missing Option
        #expect(DeveloperShortcutMatcher.match(key: "p", modifiers: [.command, .shift]) == nil) // extra Shift
        #expect(DeveloperShortcutMatcher.match(key: "s", modifiers: [.command, .shift]) == nil) // extra Shift
        #expect(DeveloperShortcutMatcher.match(key: "i", modifiers: [.option, .command, .shift]) == nil) // extra Shift
        #expect(DeveloperShortcutMatcher.match(key: "i", modifiers: [.control, .command]) == nil) // Control instead of Option
        #expect(DeveloperShortcutMatcher.match(key: "", modifiers: [.command]) == nil)
        #expect(DeveloperShortcutMatcher.match(key: "ij", modifiers: [.option, .command]) == nil)
    }

    @Test("DeveloperShortcutMatcher matches real AppKit NSEvent keyDown with Option-modified charactersIgnoringModifiers")
    func developerShortcutMatchesAppKitNSEvent() throws {
        // Simulate pressing ⌥⌘I where macOS produces `ˆ` in `characters` while `charactersIgnoringModifiers` is `"i"`.
        let devToolsEvent = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.option, .command],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\u{02C6}",
                charactersIgnoringModifiers: "i",
                isARepeat: false,
                keyCode: 34
            )
        )
        #expect(DeveloperShortcutMatcher.match(event: devToolsEvent) == .toggleDevTools)

        // Non-keyDown events (e.g. keyUp) must not trigger shortcuts.
        let keyUpEvent = try #require(
            NSEvent.keyEvent(
                with: .keyUp,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "p",
                charactersIgnoringModifiers: "p",
                isARepeat: false,
                keyCode: 35
            )
        )
        #expect(DeveloperShortcutMatcher.match(event: keyUpEvent) == nil)
    }

    // MARK: - 5. ViewSourcePageView Construction Sanity

    @Test("ViewSourcePageView resolves target URL cleanly from view-source: and rejects invalid schemes")
    @MainActor
    func viewSourcePageViewTargetResolution() {
        let validView = ViewSourcePageView(
            sourceURL: "view-source:https://example.com/hello.html",
            initialSource: "<!DOCTYPE html>\n<html><body>Hello</body></html>"
        )
        #expect(validView.resolvedTargetURL == "https://example.com/hello.html")

        let invalidView = ViewSourcePageView(
            sourceURL: "view-source:javascript:alert(1)"
        )
        #expect(invalidView.resolvedTargetURL == nil)
    }

    // MARK: - 6. Streaming Size Cap (OOM Defense) via Custom URLProtocol

    private final class StubViewSourceURLProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }

            switch url.path {
            case "/ok":
                let body = Data("<html><body>ok</body></html>".utf8)
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "text/html; charset=utf-8",
                        "Content-Length": "\(body.count)",
                    ]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)

            case "/declared-too-large":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "text/html; charset=utf-8",
                        "Content-Length": "999999",
                    ]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(repeating: 0x41, count: 64))
                client?.urlProtocolDidFinishLoading(self)

            case "/stream-too-large":
                // Omit Content-Length to exercise the chunked streaming byte cap.
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/html; charset=utf-8"]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(repeating: 0x42, count: 256))
                client?.urlProtocolDidFinishLoading(self)

            default:
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 404,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        override func stopLoading() {}
    }

    @Test("ViewSourceFetcher streams responses via bytes(for:) and aborts immediately when expectedContentLength or streamed bytes exceed maxBytes")
    func streamingFetchEnforcesMaxBytesOOMGuard() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubViewSourceURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let okResult = await ViewSourceFetcher.fetchCookieFreeSource(
            for: "https://example.com/ok",
            session: session,
            maxBytes: 128
        )
        switch okResult {
        case .success(let fetched):
            #expect(fetched.sourceText == "<html><body>ok</body></html>")
            #expect(fetched.statusCode == 200)
            #expect(fetched.fromActiveTab == false)
        case .failure(let error):
            Issue.record("Expected /ok to succeed, got error: \(error)")
        }

        let declaredTooLarge = await ViewSourceFetcher.fetchCookieFreeSource(
            for: "https://example.com/declared-too-large",
            session: session,
            maxBytes: 128
        )
        #expect(declaredTooLarge == .failure(.responseTooLarge(maxBytes: 128)))

        let streamTooLarge = await ViewSourceFetcher.fetchCookieFreeSource(
            for: "https://example.com/stream-too-large",
            session: session,
            maxBytes: 128
        )
        #expect(streamTooLarge == .failure(.responseTooLarge(maxBytes: 128)))
    }
}
