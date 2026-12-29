import Foundation
import PrismAppCore
import Testing

@Suite("Sprint 4 Packaging, Hardened Runtime Signing & Release Verification")
struct PackagingAndReleaseTests {
    private static func repoRootURL() -> URL {
        // File path: <repo>/macos/Tests/PrismAppTests/PackagingAndReleaseTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PrismAppTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos
            .deletingLastPathComponent() // repo root
    }

    private struct ProcessResult {
        let terminationStatus: Int32
        let stdout: String
        let stderr: String
    }

    private static func runProcess(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil
    ) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return ProcessResult(
            terminationStatus: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }

    private static func loadPlistDictionary(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try #require(raw as? [String: Any])
    }

    // MARK: - 1. Hardened Runtime Entitlements

    @Test("Prism.entitlements passes plutil -lint and enforces minimal Hardened Runtime permissions")
    func mainEntitlementsMinimalAndValid() throws {
        let entitlementsURL = Self.repoRootURL()
            .appendingPathComponent("macos/Packaging/Prism.entitlements")
        #expect(FileManager.default.fileExists(atPath: entitlementsURL.path))

        let lint = try Self.runProcess(executable: "/usr/bin/plutil", arguments: ["-lint", entitlementsURL.path])
        #expect(lint.terminationStatus == 0, "plutil -lint failed: \(lint.stdout) \(lint.stderr)")

        let dict = try Self.loadPlistDictionary(at: entitlementsURL)
        #expect((dict["com.apple.security.network.client"] as? Bool) == true)
        #expect((dict["com.apple.security.network.server"] as? Bool) == true)

        // Forbidden entitlements for main browser binary & local MCP server.
        let forbiddenKeys = [
            "com.apple.security.cs.disable-library-validation",
            "com.apple.security.cs.allow-unsigned-executable-memory",
            "com.apple.security.cs.allow-jit",
            "com.apple.security.cs.allow-dyld-environment-variables",
            "com.apple.security.cs.disable-executable-page-protection",
            "com.apple.security.get-task-allow",
        ]
        for key in forbiddenKeys {
            #expect(dict[key] == nil, "Main Prism.entitlements must NOT declare \(key)")
        }
        #expect(dict.count == 2, "Main Prism.entitlements must stay strictly minimal (network.client + network.server only)")
    }

    @Test("PrismHelper.entitlements passes plutil -lint and grants only CEF JIT permissions")
    func helperEntitlementsMinimalAndValid() throws {
        let entitlementsURL = Self.repoRootURL()
            .appendingPathComponent("macos/Packaging/PrismHelper.entitlements")
        #expect(FileManager.default.fileExists(atPath: entitlementsURL.path))

        let lint = try Self.runProcess(executable: "/usr/bin/plutil", arguments: ["-lint", entitlementsURL.path])
        #expect(lint.terminationStatus == 0, "plutil -lint failed: \(lint.stdout) \(lint.stderr)")

        let dict = try Self.loadPlistDictionary(at: entitlementsURL)
        #expect((dict["com.apple.security.cs.allow-jit"] as? Bool) == true)
        #expect((dict["com.apple.security.cs.allow-unsigned-executable-memory"] as? Bool) == true)
        #expect((dict["com.apple.security.network.client"] as? Bool) == true)

        let forbiddenKeys = [
            "com.apple.security.cs.disable-library-validation",
            "com.apple.security.network.server",
            "com.apple.security.cs.allow-dyld-environment-variables",
            "com.apple.security.get-task-allow",
        ]
        for key in forbiddenKeys {
            #expect(dict[key] == nil, "PrismHelper.entitlements must NOT declare \(key)")
        }
        #expect(dict.count == 3, "PrismHelper.entitlements must contain only allow-jit, allow-unsigned-executable-memory, and network.client")
    }

    // MARK: - 2. Sparkle 2 Appcast XML

    @Test("appcast.xml is valid Sparkle 2 XML with macOS 14.0+, HTTPS enclosure, and Base64 edSignature")
    @MainActor
    func sparkleAppcastIsWellFormed() throws {
        let appcastURL = Self.repoRootURL()
            .appendingPathComponent("macos/Packaging/appcast.xml")
        #expect(FileManager.default.fileExists(atPath: appcastURL.path))

        let xmlData = try Data(contentsOf: appcastURL)
        let document = try XMLDocument(data: xmlData, options: [])
        let root = try #require(document.rootElement())
        #expect(root.name == "rss")
        #expect(root.attribute(forName: "version")?.stringValue == "2.0")

        let channels = try root.nodes(forXPath: "channel")
        let channel = try #require(channels.first as? XMLElement)
        let items = try channel.nodes(forXPath: "item")
        let firstItem = try #require(items.first as? XMLElement)

        let sparkleVersion = try #require(
            firstItem.elements(forLocalName: "version", uri: "http://www.andymatuschak.org/xml-namespaces/sparkle").first?.stringValue
        )
        #expect(!sparkleVersion.isEmpty)
        #expect(Int(sparkleVersion) != nil)

        let shortVersion = try #require(
            firstItem.elements(forLocalName: "shortVersionString", uri: "http://www.andymatuschak.org/xml-namespaces/sparkle").first?.stringValue
        )
        #expect(!shortVersion.isEmpty)

        let minSystemVersion = try #require(
            firstItem.elements(forLocalName: "minimumSystemVersion", uri: "http://www.andymatuschak.org/xml-namespaces/sparkle").first?.stringValue
        )
        #expect(minSystemVersion == "14.0")

        let enclosure = try #require(firstItem.elements(forName: "enclosure").first)
        let enclosureURL = try #require(enclosure.attribute(forName: "url")?.stringValue)
        #expect(enclosureURL.hasPrefix("https://"))
        #expect(enclosureURL.hasSuffix(".dmg"))

        let edSignature = try #require(
            enclosure.attribute(forLocalName: "edSignature", uri: "http://www.andymatuschak.org/xml-namespaces/sparkle")?.stringValue
        )
        #expect(!edSignature.isEmpty)
        let decodedSig = try #require(Data(base64Encoded: edSignature))
        #expect(decodedSig.count == 64, "Ed25519 signature must decode to 64 bytes")

        let lengthStr = try #require(enclosure.attribute(forName: "length")?.stringValue)
        let length = try #require(Int(lengthStr))
        #expect(length > 0)

        // Cross-verify against PrismAppCore's real Sparkle 2 Appcast XML parser.
        let parsed = try SparkleUpdateController.parseAppcast(xmlData: xmlData)
        #expect(parsed.rejectedItemCount == 0, "Real appcast.xml had rejected items: \(parsed.rejectionReasons)")
        #expect(parsed.validItems.count == 1)
        let parsedItem = try #require(parsed.validItems.first)
        #expect(parsedItem.version == sparkleVersion)
        #expect(parsedItem.shortVersionString == shortVersion)
        #expect(parsedItem.minimumSystemVersion == "14.0")
        #expect(parsedItem.downloadURL.absoluteString == enclosureURL)
        #expect(parsedItem.edSignature == edSignature)
    }

    // MARK: - 3. Release Scripts Syntax, Permissions & CLI

    @Test("bundle-app.sh and sign-and-notarize.sh are executable, pass bash -n, and expose expected --help flags")
    func scriptsPassSyntaxAndHelpChecks() throws {
        let scripts: [(path: String, expectedFlags: [String])] = [
            (
                "macos/scripts/bundle-app.sh",
                ["--debug", "--release", "--skip-mcp-build", "--version", "--build-number", "--output"]
            ),
            (
                "macos/scripts/sign-and-notarize.sh",
                ["--app", "--dmg", "--adhoc", "--identity", "--notary-profile", "--skip-notarize"]
            ),
        ]

        for entry in scripts {
            let scriptURL = Self.repoRootURL().appendingPathComponent(entry.path)
            #expect(FileManager.default.fileExists(atPath: scriptURL.path))
            #expect(FileManager.default.isExecutableFile(atPath: scriptURL.path), "\(entry.path) must be chmod +x")

            let syntax = try Self.runProcess(executable: "/bin/bash", arguments: ["-n", scriptURL.path])
            #expect(syntax.terminationStatus == 0, "bash -n failed for \(entry.path): \(syntax.stderr)")

            let help = try Self.runProcess(executable: scriptURL.path, arguments: ["--help"])
            #expect(help.terminationStatus == 0, "--help failed for \(entry.path): \(help.stderr)")
            for flag in entry.expectedFlags {
                #expect(help.stdout.contains(flag), "\(entry.path) --help should document \(flag)")
            }
        }
    }

    @Test("sign-and-notarize.sh rejects invalid flag combinations fail-fast")
    func signScriptRejectsInvalidArguments() throws {
        let signScript = Self.repoRootURL()
            .appendingPathComponent("macos/scripts/sign-and-notarize.sh")
            .path

        // Reject --adhoc combined with --identity
        let bothResult = try Self.runProcess(
            executable: signScript,
            arguments: ["--adhoc", "--identity", "Developer ID Application: Test", "--skip-notarize"]
        )
        #expect(bothResult.terminationStatus != 0)

        // Reject --adhoc without --skip-notarize
        let adhocNotarize = try Self.runProcess(
            executable: signScript,
            arguments: ["--adhoc"]
        )
        #expect(adhocNotarize.terminationStatus != 0)

        // Reject missing identity when not --adhoc (clean environment without DEVELOPER_ID_APP)
        var cleanEnv = ProcessInfo.processInfo.environment
        cleanEnv.removeValue(forKey: "DEVELOPER_ID_APP")
        cleanEnv.removeValue(forKey: "APPLE_NOTARY_PROFILE")
        let missingIdentity = try Self.runProcess(
            executable: signScript,
            arguments: ["--skip-notarize"],
            environment: cleanEnv
        )
        #expect(missingIdentity.terminationStatus != 0)
    }

    // MARK: - 4. Real Inside-Out Ad-Hoc Signing & Verified DMG Packaging

    @Test("sign-and-notarize.sh performs inside-out ad-hoc signing with CEF Helpers + prism-mcp-server and produces hdiutil-verified DMG")
    func insideOutSigningAndVerifiedDmgEndToEnd() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("prism-release-e2e-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // Assemble a realistic standalone .app fixture containing real native Mach-O binaries:
        // main executable, auxiliary prism-mcp-server, and 3 standard CEF Helper Apps.
        let appURL = tempRoot.appendingPathComponent("Prism.app", isDirectory: true)
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macosURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        let frameworksURL = contentsURL.appendingPathComponent("Frameworks", isDirectory: true)
        let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: macosURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: frameworksURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: resourcesURL, withIntermediateDirectories: true)

        let sourceMachO = URL(fileURLWithPath: "/usr/bin/true")
        let mainExec = macosURL.appendingPathComponent("PrismApp")
        let mcpExec = macosURL.appendingPathComponent("prism-mcp-server")
        try fm.copyItem(at: sourceMachO, to: mainExec)
        try fm.copyItem(at: sourceMachO, to: mcpExec)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mainExec.path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mcpExec.path)

        let mainInfoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleExecutable</key><string>PrismApp</string>
            <key>CFBundleIdentifier</key><string>com.projectprism.browser.macos</string>
            <key>CFBundleName</key><string>Prism</string>
            <key>CFBundlePackageType</key><string>APPL</string>
            <key>CFBundleShortVersionString</key><string>1.0.0-alpha.1</string>
            <key>CFBundleVersion</key><string>100</string>
            <key>LSMinimumSystemVersion</key><string>14.0</string>
        </dict>
        </plist>
        """
        try mainInfoPlist.write(to: contentsURL.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)

        // Create 3 CEF Helper Apps (Renderer, GPU, Plugin).
        for (suffix, idSuffix) in [("Renderer", "renderer"), ("GPU", "gpu"), ("Plugin", "plugin")] {
            let helperName = "Prism Helper (\(suffix))"
            let helperContents = frameworksURL
                .appendingPathComponent("\(helperName).app/Contents", isDirectory: true)
            let helperMacOS = helperContents.appendingPathComponent("MacOS", isDirectory: true)
            try fm.createDirectory(at: helperMacOS, withIntermediateDirectories: true)

            let helperExec = helperMacOS.appendingPathComponent(helperName)
            try fm.copyItem(at: sourceMachO, to: helperExec)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperExec.path)

            let helperPlist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>CFBundleExecutable</key><string>\(helperName)</string>
                <key>CFBundleIdentifier</key><string>com.projectprism.browser.macos.helper.\(idSuffix)</string>
                <key>CFBundleName</key><string>\(helperName)</string>
                <key>CFBundlePackageType</key><string>APPL</string>
                <key>CFBundleShortVersionString</key><string>1.0.0-alpha.1</string>
                <key>CFBundleVersion</key><string>100</string>
                <key>LSBackgroundOnly</key><true/>
                <key>LSMinimumSystemVersion</key><string>14.0</string>
            </dict>
            </plist>
            """
            try helperPlist.write(to: helperContents.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
        }

        let dmgURL = tempRoot.appendingPathComponent("ProjectPrism-Test-arm64.dmg")
        let signScript = Self.repoRootURL()
            .appendingPathComponent("macos/scripts/sign-and-notarize.sh")
            .path

        let signResult = try Self.runProcess(
            executable: signScript,
            arguments: [
                "--app", appURL.path,
                "--dmg", dmgURL.path,
                "--adhoc",
                "--skip-notarize",
            ]
        )
        #expect(
            signResult.terminationStatus == 0,
            "sign-and-notarize.sh failed:\nstdout:\(signResult.stdout)\nstderr:\(signResult.stderr)"
        )
        #expect(
            signResult.stdout.contains("hardened-runtime=no(adhoc-local)"),
            "Ad-hoc signing log must report hardened-runtime=no(adhoc-local), got:\n\(signResult.stdout)"
        )
        #expect(fm.fileExists(atPath: dmgURL.path))

        // Verify strict deep signature directly via codesign.
        let verifyApp = try Self.runProcess(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", "--verbose=2", appURL.path]
        )
        #expect(verifyApp.terminationStatus == 0, "codesign verify failed: \(verifyApp.stderr)")

        // Regression guard: ad-hoc bundles must carry `adhoc` and MUST NOT carry `runtime`
        // (Hardened Runtime without a Team ID enforces Library Validation and breaks live CEF dlopen).
        let rendererHelper = frameworksURL.appendingPathComponent("Prism Helper (Renderer).app")
        for signedBundleURL in [appURL, rendererHelper] {
            let sigDetails = try Self.runProcess(
                executable: "/usr/bin/codesign",
                arguments: ["-dv", "--verbose=2", signedBundleURL.path]
            )
            #expect(
                sigDetails.terminationStatus == 0,
                "codesign -dv failed for \(signedBundleURL.lastPathComponent): \(sigDetails.stderr)"
            )
            let combinedOutput = sigDetails.stdout + "\n" + sigDetails.stderr
            let codeDirLine = try #require(
                combinedOutput
                    .split(whereSeparator: \.isNewline)
                    .map(String.init)
                    .first { $0.contains("CodeDirectory") && $0.contains("flags=") },
                "Expected CodeDirectory line with flags= in codesign -dv output for \(signedBundleURL.lastPathComponent):\n\(combinedOutput)"
            )
            let flagsToken = try #require(
                codeDirLine
                    .split(whereSeparator: \.isWhitespace)
                    .map(String.init)
                    .first { $0.hasPrefix("flags=") },
                "Expected flags=... token in CodeDirectory line: \(codeDirLine)"
            )
            #expect(
                flagsToken.contains("adhoc"),
                "Ad-hoc signed \(signedBundleURL.lastPathComponent) must have adhoc flag, got: \(flagsToken)"
            )
            #expect(
                !flagsToken.contains("runtime"),
                "Ad-hoc signed \(signedBundleURL.lastPathComponent) must NOT set Hardened Runtime flag (breaks CEF dlopen), got: \(flagsToken)"
            )
        }

        // Verify embedded entitlements on main app and renderer helper.
        let mainEntDump = try Self.runProcess(
            executable: "/usr/bin/codesign",
            arguments: ["-d", "--entitlements", "-", "--xml", appURL.path]
        )
        #expect(mainEntDump.terminationStatus == 0)
        #expect(mainEntDump.stdout.contains("com.apple.security.network.client"))
        #expect(mainEntDump.stdout.contains("com.apple.security.network.server"))
        #expect(!mainEntDump.stdout.contains("com.apple.security.cs.disable-library-validation"))
        #expect(!mainEntDump.stdout.contains("com.apple.security.cs.allow-unsigned-executable-memory"))

        let helperEntDump = try Self.runProcess(
            executable: "/usr/bin/codesign",
            arguments: ["-d", "--entitlements", "-", "--xml", rendererHelper.path]
        )
        #expect(helperEntDump.terminationStatus == 0)
        #expect(helperEntDump.stdout.contains("com.apple.security.cs.allow-jit"))
        #expect(helperEntDump.stdout.contains("com.apple.security.cs.allow-unsigned-executable-memory"))

        // Verify DMG directly via hdiutil verify.
        let verifyDmg = try Self.runProcess(
            executable: "/usr/bin/hdiutil",
            arguments: ["verify", dmgURL.path]
        )
        #expect(verifyDmg.terminationStatus == 0, "hdiutil verify failed: \(verifyDmg.stdout) \(verifyDmg.stderr)")
    }

    @Test("sign-and-notarize.sh preserves Hardened Runtime and --timestamp for non-adhoc release signing")
    func releaseSigningBranchPreservesHardenedRuntimeAndTimestamp() throws {
        let signScriptURL = Self.repoRootURL()
            .appendingPathComponent("macos/scripts/sign-and-notarize.sh")
        let content = try String(contentsOf: signScriptURL, encoding: .utf8)
        let lines = content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)

        // Locate the COMMON_SIGN_FLAGS branch block guarded by `if [[ "${ADHOC}" -eq 1 ]]; then`.
        var adhocFlagLines: [String] = []
        var releaseFlagLines: [String] = []
        var inSigningFlagsBlock = false
        var inReleaseBranch = false
        var nestingDepth = 0

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                continue
            }
            if !inSigningFlagsBlock {
                if trimmed == #"if [[ "${ADHOC}" -eq 1 ]]; then"# {
                    inSigningFlagsBlock = true
                    inReleaseBranch = false
                    nestingDepth = 1
                    adhocFlagLines.removeAll()
                    releaseFlagLines.removeAll()
                }
                continue
            }
            if trimmed.hasPrefix("if ") {
                nestingDepth += 1
                continue
            }
            if trimmed == "else" && nestingDepth == 1 {
                inReleaseBranch = true
                continue
            }
            if trimmed == "fi" {
                nestingDepth -= 1
                if nestingDepth == 0 {
                    if !adhocFlagLines.isEmpty || !releaseFlagLines.isEmpty {
                        break
                    }
                    inSigningFlagsBlock = false
                    inReleaseBranch = false
                }
                continue
            }
            if nestingDepth == 1 && trimmed.hasPrefix("COMMON_SIGN_FLAGS") {
                if inReleaseBranch {
                    releaseFlagLines.append(trimmed)
                } else {
                    adhocFlagLines.append(trimmed)
                }
            }
        }

        let adhocAssignment = try #require(
            adhocFlagLines.first,
            "Expected COMMON_SIGN_FLAGS assignment in ADHOC == 1 branch of sign-and-notarize.sh"
        )
        #expect(
            !adhocAssignment.contains("--options runtime"),
            "Ad-hoc COMMON_SIGN_FLAGS must NOT include --options runtime: \(adhocAssignment)"
        )

        let releaseAssignment = try #require(
            releaseFlagLines.first,
            "Expected COMMON_SIGN_FLAGS assignment in non-adhoc (Developer ID) release branch of sign-and-notarize.sh"
        )
        #expect(
            releaseAssignment.contains("--options runtime"),
            "Non-adhoc release signing MUST retain --options runtime: \(releaseAssignment)"
        )
        #expect(
            releaseAssignment.contains("--timestamp"),
            "Non-adhoc release signing MUST retain --timestamp: \(releaseAssignment)"
        )
        #expect(content.contains(#"HARDENED_RUNTIME_LABEL="yes""#))
        #expect(content.contains(#"HARDENED_RUNTIME_LABEL="no(adhoc-local)""#))
    }

    // MARK: - 5. Root README Completeness

    @Test("Root README.md exists and documents architecture, verification commands, MCP setup, and release steps")
    func rootReadmeIsComplete() throws {
        let readmeURL = Self.repoRootURL().appendingPathComponent("README.md")
        #expect(FileManager.default.fileExists(atPath: readmeURL.path))

        let content = try String(contentsOf: readmeURL, encoding: .utf8)
        let requiredTokens = [
            "PrismCore.xcframework",
            "build-xcframework.sh",
            "download-cef.sh",
            "bundle-app.sh",
            "sign-and-notarize.sh",
            "prism-mcp-server",
            "Cursor",
            "Claude Desktop",
            "Gemini CLI",
            "-Xswiftc -F",
            "cargo test --workspace",
            "Hardened Runtime",
            "notarytool",
            "Sparkle 2",
        ]
        for token in requiredTokens {
            #expect(content.contains(token), "README.md should document '\(token)'")
        }
    }
}
