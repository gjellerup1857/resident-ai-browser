import Foundation

/// Parsed semantic version supporting `major.minor.patch` plus optional pre-release tags
/// (e.g. `1.0.0-alpha.1` < `1.0.0-beta.1` < `1.0.0` < `1.0.1`).
public struct SparkleSemanticVersion: Comparable, Sendable, Equatable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prereleaseIdentifiers: [String]
    public let rawString: String

    public init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let withoutV = trimmed.hasPrefix("v") || trimmed.hasPrefix("V")
            ? String(trimmed.dropFirst())
            : trimmed
        let withoutBuildMeta = withoutV.split(separator: "+", maxSplits: 1).first.map(String.init) ?? withoutV
        let mainAndPre = withoutBuildMeta.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let corePart = String(mainAndPre[0])
        let coreComponents = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(coreComponents.count) else { return nil }

        var numericParts: [Int] = []
        numericParts.reserveCapacity(3)
        for component in coreComponents {
            guard !component.isEmpty, let value = Int(component), value >= 0 else {
                return nil
            }
            numericParts.append(value)
        }

        self.major = numericParts[0]
        self.minor = numericParts.count > 1 ? numericParts[1] : 0
        self.patch = numericParts.count > 2 ? numericParts[2] : 0

        if mainAndPre.count > 1 {
            let pre = String(mainAndPre[1])
            let identifiers = pre.split(separator: ".").map(String.init)
            guard !identifiers.isEmpty else { return nil }
            self.prereleaseIdentifiers = identifiers
        } else {
            self.prereleaseIdentifiers = []
        }

        self.rawString = trimmed
    }

    public static func < (lhs: SparkleSemanticVersion, rhs: SparkleSemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // Stable release has higher precedence than any prerelease of the same core version.
        if lhs.prereleaseIdentifiers.isEmpty && rhs.prereleaseIdentifiers.isEmpty {
            return false
        }
        if lhs.prereleaseIdentifiers.isEmpty {
            return false
        }
        if rhs.prereleaseIdentifiers.isEmpty {
            return true
        }

        let count = min(lhs.prereleaseIdentifiers.count, rhs.prereleaseIdentifiers.count)
        for idx in 0..<count {
            let a = lhs.prereleaseIdentifiers[idx]
            let b = rhs.prereleaseIdentifiers[idx]
            if a == b { continue }

            switch (Int(a), Int(b)) {
            case let (aNum?, bNum?):
                return aNum < bNum
            case (_?, nil):
                // Numeric identifiers have lower precedence than non-numeric identifiers per SemVer 2.0.
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return a.localizedStandardCompare(b) == .orderedAscending
            }
        }
        return lhs.prereleaseIdentifiers.count < rhs.prereleaseIdentifiers.count
    }

    public static func == (lhs: SparkleSemanticVersion, rhs: SparkleSemanticVersion) -> Bool {
        lhs.major == rhs.major
            && lhs.minor == rhs.minor
            && lhs.patch == rhs.patch
            && lhs.prereleaseIdentifiers == rhs.prereleaseIdentifiers
    }
}

/// Validated Sparkle 2 `<item>` release entry parsed from an Appcast XML feed.
///
/// Security invariant:
/// Every `SparkleAppcastItem` accepted by `SparkleUpdateController` is guaranteed to have an
/// `https://` download URL and a non-empty `sparkle:edSignature`.
public struct SparkleAppcastItem: Sendable, Equatable {
    public let title: String
    public let version: String
    public let shortVersionString: String
    public let downloadURL: URL
    public let edSignature: String
    public let contentLength: Int64
    public let minimumSystemVersion: String?
    public let publicationDate: String?
    public let releaseNotes: String?

    public init(
        title: String,
        version: String,
        shortVersionString: String,
        downloadURL: URL,
        edSignature: String,
        contentLength: Int64,
        minimumSystemVersion: String? = nil,
        publicationDate: String? = nil,
        releaseNotes: String? = nil
    ) {
        self.title = title
        self.version = version
        self.shortVersionString = shortVersionString
        self.downloadURL = downloadURL
        self.edSignature = edSignature
        self.contentLength = contentLength
        self.minimumSystemVersion = minimumSystemVersion
        self.publicationDate = publicationDate
        self.releaseNotes = releaseNotes
    }

    /// Compares release freshness by `shortVersionString` (SemVer) first, breaking ties via `version` build number.
    public func isNewer(thanVersion currentShortVersion: String, currentBuild: String? = nil) -> Bool {
        guard let candidateSemVer = SparkleSemanticVersion(shortVersionString),
              let currentSemVer = SparkleSemanticVersion(currentShortVersion)
        else {
            return Self.compareBuildVersion(version, against: currentBuild ?? currentShortVersion) == .orderedDescending
        }

        if candidateSemVer != currentSemVer {
            return candidateSemVer > currentSemVer
        }

        if let currentBuild, !currentBuild.isEmpty {
            return Self.compareBuildVersion(version, against: currentBuild) == .orderedDescending
        }
        return false
    }

    fileprivate static func isNewer(_ lhs: SparkleAppcastItem, than rhs: SparkleAppcastItem) -> Bool {
        if let lhsVer = SparkleSemanticVersion(lhs.shortVersionString),
           let rhsVer = SparkleSemanticVersion(rhs.shortVersionString),
           lhsVer != rhsVer
        {
            return lhsVer > rhsVer
        }
        return compareBuildVersion(lhs.version, against: rhs.version) == .orderedDescending
    }

    private static func compareBuildVersion(_ lhs: String, against rhs: String) -> ComparisonResult {
        if let lhsInt = Int(lhs.trimmingCharacters(in: .whitespacesAndNewlines)),
           let rhsInt = Int(rhs.trimmingCharacters(in: .whitespacesAndNewlines))
        {
            if lhsInt > rhsInt { return .orderedDescending }
            if lhsInt < rhsInt { return .orderedAscending }
            return .orderedSame
        }
        return lhs.compare(rhs, options: .numeric)
    }
}

/// Outcome of inspecting a Sparkle 2 Appcast XML feed against the installed app version.
public enum SparkleUpdateCheckResult: Sendable, Equatable {
    case updateAvailable(item: SparkleAppcastItem, rejectedInsecureCount: Int)
    case upToDate(currentVersion: String, latestItem: SparkleAppcastItem?, rejectedInsecureCount: Int)
    case noValidReleases(rejectedInsecureCount: Int)
}

/// Result of parsing raw Sparkle 2 Appcast XML into validated release entries.
public struct SparkleAppcastParseResult: Sendable, Equatable {
    public let validItems: [SparkleAppcastItem]
    public let rejectedItemCount: Int
    public let rejectionReasons: [String]

    public init(validItems: [SparkleAppcastItem], rejectedItemCount: Int, rejectionReasons: [String]) {
        self.validItems = validItems
        self.rejectedItemCount = rejectedItemCount
        self.rejectionReasons = rejectionReasons
    }
}

/// Errors raised during Sparkle 2 feed resolution, fetch, or Appcast XML parsing.
public enum SparkleUpdateError: Error, LocalizedError, Sendable, Equatable {
    case missingFeedURL
    case insecureFeedURL(String)
    case xmlParseFailed(String)
    case networkFailed(String)
    case httpStatusError(Int)

    public var errorDescription: String? {
        switch self {
        case .missingFeedURL:
            return "尚未在 Info.plist 設定 SUFeedURL。"
        case .insecureFeedURL(let url):
            return "拒絕不安全的更新來源 URL（必須使用 https://）：\(url)"
        case .xmlParseFailed(let reason):
            return "Sparkle Appcast XML 解析失敗：\(reason)"
        case .networkFailed(let reason):
            return "無法連線取得更新資訊：\(reason)"
        case .httpStatusError(let code):
            return "更新伺服器回傳異常 HTTP 狀態碼：\(code)"
        }
    }
}

/// Pure Swift Sparkle 2 Appcast XML parser, version comparator, and HTTPS/EdDSA signature validator.
///
/// Security invariants:
/// - Update feeds (`SUFeedURL`) and every `<enclosure url="...">` MUST use `https://`.
/// - Every `<enclosure>` MUST carry a non-empty `sparkle:edSignature` (EdDSA) attribute;
///   unsigned or non-HTTPS items are strictly rejected and never offered as upgrades.
@MainActor
public final class SparkleUpdateController: ObservableObject {
    public typealias FeedDataFetcher = @Sendable (URL) async throws -> (Data, Int)

    @Published public private(set) var isChecking: Bool = false
    @Published public private(set) var lastResult: SparkleUpdateCheckResult?
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var lastCheckedAt: Date?

    private let bundle: Bundle
    private let feedDataFetcher: FeedDataFetcher

    public init(
        bundle: Bundle = .main,
        feedDataFetcher: FeedDataFetcher? = nil
    ) {
        self.bundle = bundle
        self.feedDataFetcher = feedDataFetcher ?? { url in
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 20
            let session = URLSession(configuration: config)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(from: url)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 200
            return (data, statusCode)
        }
    }

    /// Reads `SUFeedURL` from the configured bundle's `Info.plist`.
    public var configuredFeedURL: URL? {
        guard let raw = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed)
    }

    /// Reads `CFBundleShortVersionString` from `Info.plist` (falling back to `"1.0.0-alpha.1"`).
    public var currentShortVersion: String {
        (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "1.0.0-alpha.1"
    }

    /// Reads `CFBundleVersion` from `Info.plist`.
    public var currentBuildVersion: String? {
        bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }

    /// Parses Sparkle 2 Appcast XML, enforcing `https://` enclosure URLs and non-empty `sparkle:edSignature`.
    public static func parseAppcast(xmlData: Data) throws -> SparkleAppcastParseResult {
        let delegate = SparkleAppcastXMLParserDelegate()
        let parser = XMLParser(data: xmlData)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate

        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "Unknown XML error"
            throw SparkleUpdateError.xmlParseFailed(reason)
        }

        return SparkleAppcastParseResult(
            validItems: delegate.validItems,
            rejectedItemCount: delegate.rejectedReasons.count,
            rejectionReasons: delegate.rejectedReasons
        )
    }

    /// Evaluates an Appcast XML string against `currentVersion` (and optional `currentBuild` / `currentOSVersion`).
    @discardableResult
    public func checkForUpdates(
        fromAppcastXML xml: String,
        currentVersion: String,
        currentBuild: String? = nil,
        currentOSVersion: String? = nil
    ) throws -> SparkleUpdateCheckResult {
        let xmlData = Data(xml.utf8)
        let parsed = try Self.parseAppcast(xmlData: xmlData)
        let result = Self.evaluateParsedAppcast(
            parsed,
            currentVersion: currentVersion,
            currentBuild: currentBuild,
            currentOSVersion: currentOSVersion
        )
        lastResult = result
        lastErrorMessage = nil
        lastCheckedAt = Date()
        return result
    }

    /// Fetches the Sparkle 2 Appcast feed asynchronously from `feedURL` (defaulting to `SUFeedURL` in `Info.plist`)
    /// and checks whether a signed HTTPS update is available.
    @discardableResult
    public func checkForUpdates(
        fromFeedURL explicitFeedURL: URL? = nil,
        currentVersion: String? = nil,
        currentBuild: String? = nil,
        currentOSVersion: String? = nil
    ) async throws -> SparkleUpdateCheckResult {
        guard let targetFeedURL = explicitFeedURL ?? configuredFeedURL else {
            let err = SparkleUpdateError.missingFeedURL
            lastErrorMessage = err.localizedDescription
            throw err
        }

        guard targetFeedURL.scheme?.lowercased() == "https",
              let host = targetFeedURL.host,
              !host.isEmpty
        else {
            let err = SparkleUpdateError.insecureFeedURL(targetFeedURL.absoluteString)
            lastErrorMessage = err.localizedDescription
            throw err
        }

        isChecking = true
        lastErrorMessage = nil
        defer { isChecking = false }

        do {
            let (data, statusCode) = try await feedDataFetcher(targetFeedURL)
            guard (200...299).contains(statusCode) else {
                let err = SparkleUpdateError.httpStatusError(statusCode)
                lastErrorMessage = err.localizedDescription
                throw err
            }

            let parsed = try Self.parseAppcast(xmlData: data)
            let result = Self.evaluateParsedAppcast(
                parsed,
                currentVersion: currentVersion ?? currentShortVersion,
                currentBuild: currentBuild ?? currentBuildVersion,
                currentOSVersion: currentOSVersion
            )
            lastResult = result
            lastCheckedAt = Date()
            return result
        } catch let sparkleError as SparkleUpdateError {
            lastErrorMessage = sparkleError.localizedDescription
            throw sparkleError
        } catch {
            let wrapped = SparkleUpdateError.networkFailed(error.localizedDescription)
            lastErrorMessage = wrapped.localizedDescription
            throw wrapped
        }
    }

    private static func evaluateParsedAppcast(
        _ parsed: SparkleAppcastParseResult,
        currentVersion: String,
        currentBuild: String?,
        currentOSVersion: String?
    ) -> SparkleUpdateCheckResult {
        let effectiveOS = currentOSVersion ?? currentHostOSVersionString()

        let compatibleItems = parsed.validItems.filter { item in
            guard let minOS = item.minimumSystemVersion, !minOS.isEmpty else {
                return true
            }
            guard let minSemVer = SparkleSemanticVersion(minOS),
                  let hostSemVer = SparkleSemanticVersion(effectiveOS)
            else {
                return true
            }
            return hostSemVer >= minSemVer
        }

        guard let latest = compatibleItems.max(by: { SparkleAppcastItem.isNewer($1, than: $0) }) else {
            return .noValidReleases(rejectedInsecureCount: parsed.rejectedItemCount)
        }

        if latest.isNewer(thanVersion: currentVersion, currentBuild: currentBuild) {
            return .updateAvailable(item: latest, rejectedInsecureCount: parsed.rejectedItemCount)
        }
        return .upToDate(
            currentVersion: currentVersion,
            latestItem: latest,
            rejectedInsecureCount: parsed.rejectedItemCount
        )
    }

    private static func currentHostOSVersionString() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}

// MARK: - Internal Sparkle 2 XMLParser Delegate

private final class SparkleAppcastXMLParserDelegate: NSObject, XMLParserDelegate {
    private struct RawItemBuilder {
        var title: String = ""
        var version: String = ""
        var shortVersionString: String = ""
        var minimumSystemVersion: String = ""
        var pubDate: String = ""
        var description: String = ""
        var enclosureURL: String?
        var enclosureEdSignature: String?
        var enclosureLength: Int64 = 0
        var enclosureVersion: String?
        var enclosureShortVersionString: String?
    }

    var validItems: [SparkleAppcastItem] = []
    var rejectedReasons: [String] = []

    private var currentItem: RawItemBuilder?
    private var currentElementName: String?
    private var currentTextBuffer: String = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let lower = elementName.lowercased()
        if lower == "item" {
            currentItem = RawItemBuilder()
            currentElementName = nil
            currentTextBuffer = ""
            return
        }

        guard currentItem != nil else { return }

        if lower == "enclosure" {
            currentItem?.enclosureURL = attributeValue(in: attributeDict, exactOrSuffix: "url")
            currentItem?.enclosureEdSignature = attributeValue(in: attributeDict, exactOrSuffix: "edSignature")
            if let lenStr = attributeValue(in: attributeDict, exactOrSuffix: "length"),
               let parsedLen = Int64(lenStr.trimmingCharacters(in: .whitespacesAndNewlines)),
               parsedLen >= 0
            {
                currentItem?.enclosureLength = parsedLen
            }
            currentItem?.enclosureVersion = attributeValue(in: attributeDict, exactOrSuffix: "version")
            currentItem?.enclosureShortVersionString = attributeValue(
                in: attributeDict,
                exactOrSuffix: "shortVersionString"
            )
            currentElementName = nil
            currentTextBuffer = ""
            return
        }

        currentElementName = elementName
        currentTextBuffer = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard currentItem != nil, currentElementName != nil else { return }
        currentTextBuffer.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let lower = elementName.lowercased()
        if lower == "item" {
            if let finished = currentItem {
                finalizeItem(finished)
            }
            currentItem = nil
            currentElementName = nil
            currentTextBuffer = ""
            return
        }

        guard currentItem != nil, currentElementName == elementName else { return }
        let trimmed = currentTextBuffer.trimmingCharacters(in: .whitespacesAndNewlines)

        switch lower {
        case "title":
            currentItem?.title = trimmed
        case "pubdate":
            currentItem?.pubDate = trimmed
        case "description":
            currentItem?.description = trimmed
        case let name where name == "sparkle:version" || name.hasSuffix(":version"):
            currentItem?.version = trimmed
        case let name where name == "sparkle:shortversionstring" || name.hasSuffix(":shortversionstring"):
            currentItem?.shortVersionString = trimmed
        case let name where name == "sparkle:minimumsystemversion" || name.hasSuffix(":minimumsystemversion"):
            currentItem?.minimumSystemVersion = trimmed
        default:
            break
        }

        currentElementName = nil
        currentTextBuffer = ""
    }

    private func finalizeItem(_ builder: RawItemBuilder) {
        let version = !builder.version.isEmpty
            ? builder.version
            : (builder.enclosureVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        let shortVersion = !builder.shortVersionString.isEmpty
            ? builder.shortVersionString
            : (builder.enclosureShortVersionString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? version)

        guard !version.isEmpty, !shortVersion.isEmpty else {
            rejectedReasons.append("Missing sparkle:version or sparkle:shortVersionString")
            return
        }

        guard let rawURL = builder.enclosureURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty,
              let parsedURL = URL(string: rawURL),
              parsedURL.scheme?.lowercased() == "https",
              let host = parsedURL.host,
              !host.isEmpty
        else {
            rejectedReasons.append("Rejected non-HTTPS or invalid enclosure URL: \(builder.enclosureURL ?? "<missing>")")
            return
        }

        guard let rawSig = builder.enclosureEdSignature?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSig.isEmpty,
              !rawSig.contains(where: \.isWhitespace)
        else {
            rejectedReasons.append("Rejected unsigned enclosure missing sparkle:edSignature for version \(shortVersion)")
            return
        }

        let item = SparkleAppcastItem(
            title: builder.title.isEmpty ? "Version \(shortVersion)" : builder.title,
            version: version,
            shortVersionString: shortVersion,
            downloadURL: parsedURL,
            edSignature: rawSig,
            contentLength: builder.enclosureLength,
            minimumSystemVersion: builder.minimumSystemVersion.isEmpty ? nil : builder.minimumSystemVersion,
            publicationDate: builder.pubDate.isEmpty ? nil : builder.pubDate,
            releaseNotes: builder.description.isEmpty ? nil : builder.description
        )
        validItems.append(item)
    }

    private func attributeValue(in dict: [String: String], exactOrSuffix key: String) -> String? {
        let targetLower = key.lowercased()
        let colonSuffix = ":\(targetLower)"
        if let direct = dict[key] {
            return direct
        }
        for (attrKey, value) in dict {
            let lower = attrKey.lowercased()
            if lower == targetLower || lower.hasSuffix(colonSuffix) {
                return value
            }
        }
        return nil
    }
}
