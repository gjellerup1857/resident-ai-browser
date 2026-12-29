import Foundation

// MARK: - Content Script Timing & Descriptor

/// Execution timing matching Chromium's `content_scripts[].run_at` manifest specification.
public enum ChromeExtensionRunAt: String, Codable, Sendable, Equatable, CaseIterable {
    case documentStart = "document_start"
    case documentEnd = "document_end"
    case documentIdle = "document_idle"
}

/// Single `content_scripts` rule parsed from an extension's `manifest.json`.
public struct ChromeExtensionContentScript: Codable, Sendable, Equatable, Hashable {
    public let matches: [String]
    public let excludeMatches: [String]
    public let js: [String]
    public let css: [String]
    public let runAt: ChromeExtensionRunAt
    public let allFrames: Bool

    public init(
        matches: [String],
        excludeMatches: [String] = [],
        js: [String] = [],
        css: [String] = [],
        runAt: ChromeExtensionRunAt = .documentIdle,
        allFrames: Bool = false
    ) {
        self.matches = matches
        self.excludeMatches = excludeMatches
        self.js = js
        self.css = css
        self.runAt = runAt
        self.allFrames = allFrames
    }
}

// MARK: - Installed Extension Record

/// Persisted metadata and runtime configuration for an installed Chromium extension.
public struct ChromeExtensionRecord: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let version: String
    public let description: String
    public let iconPath: String?
    public let installPath: String
    public let manifestVersion: Int
    public var isEnabled: Bool
    public let contentScripts: [ChromeExtensionContentScript]
    public let popupPath: String?
    public let sidePanelPath: String?
    public let optionsPage: String?
    public let permissions: [String]
    public let sourceStoreURL: String?
    public let installedAt: Date
    public let isUnpacked: Bool
    public let defaultLocale: String?
    public var isPinnedToToolbar: Bool
    public let hasBackgroundService: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case version
        case description
        case iconPath
        case installPath
        case manifestVersion
        case isEnabled
        case contentScripts
        case popupPath
        case sidePanelPath
        case optionsPage
        case permissions
        case sourceStoreURL
        case installedAt
        case isUnpacked
        case defaultLocale
        case isPinnedToToolbar
        case hasBackgroundService
    }

    public init(
        id: String,
        name: String,
        version: String,
        description: String,
        iconPath: String? = nil,
        installPath: String,
        manifestVersion: Int,
        isEnabled: Bool = true,
        contentScripts: [ChromeExtensionContentScript] = [],
        popupPath: String? = nil,
        sidePanelPath: String? = nil,
        optionsPage: String? = nil,
        permissions: [String] = [],
        sourceStoreURL: String? = nil,
        installedAt: Date = Date(),
        isUnpacked: Bool = false,
        defaultLocale: String? = nil,
        isPinnedToToolbar: Bool = true,
        hasBackgroundService: Bool = false
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.iconPath = iconPath
        self.installPath = installPath
        self.manifestVersion = manifestVersion
        self.isEnabled = isEnabled
        self.contentScripts = contentScripts
        self.popupPath = popupPath
        self.sidePanelPath = sidePanelPath
        self.optionsPage = optionsPage
        self.permissions = permissions
        self.sourceStoreURL = sourceStoreURL
        self.installedAt = installedAt
        self.isUnpacked = isUnpacked
        self.defaultLocale = defaultLocale
        self.isPinnedToToolbar = isPinnedToToolbar
        self.hasBackgroundService = hasBackgroundService
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.version = try container.decode(String.self, forKey: .version)
        self.description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
        self.iconPath = try container.decodeIfPresent(String.self, forKey: .iconPath)
        self.installPath = try container.decode(String.self, forKey: .installPath)
        self.manifestVersion = try container.decode(Int.self, forKey: .manifestVersion)
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.contentScripts = try container.decodeIfPresent([ChromeExtensionContentScript].self, forKey: .contentScripts) ?? []
        self.popupPath = try container.decodeIfPresent(String.self, forKey: .popupPath)
        self.sidePanelPath = try container.decodeIfPresent(String.self, forKey: .sidePanelPath)
        self.optionsPage = try container.decodeIfPresent(String.self, forKey: .optionsPage)
        self.permissions = try container.decodeIfPresent([String].self, forKey: .permissions) ?? []
        self.sourceStoreURL = try container.decodeIfPresent(String.self, forKey: .sourceStoreURL)
        self.installedAt = try container.decodeIfPresent(Date.self, forKey: .installedAt) ?? Date()
        self.isUnpacked = try container.decodeIfPresent(Bool.self, forKey: .isUnpacked) ?? false
        self.defaultLocale = try container.decodeIfPresent(String.self, forKey: .defaultLocale)
        self.isPinnedToToolbar = try container.decodeIfPresent(Bool.self, forKey: .isPinnedToToolbar) ?? true
        self.hasBackgroundService = try container.decodeIfPresent(Bool.self, forKey: .hasBackgroundService) ?? false
    }

    /// Resolves a manifest-relative file path strictly inside `installPath`, blocking traversal.
    public func resolvedLocalFileURL(relativePath: String?) -> URL? {
        guard let raw = relativePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }
        // Strip query/hash fragments occasionally appended to popup/options paths in manifests.
        let cleanRel = raw.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? raw
        let trimmed = cleanRel.hasPrefix("/") ? String(cleanRel.dropFirst()) : cleanRel
        guard !trimmed.isEmpty,
              !trimmed.contains("\\"),
              !trimmed.contains("\0")
        else {
            return nil
        }

        let baseURL = URL(fileURLWithPath: installPath, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let candidateURL = baseURL.appendingPathComponent(trimmed).standardizedFileURL.resolvingSymlinksInPath()
        let basePrefix = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"
        guard candidateURL.path.hasPrefix(basePrefix),
              FileManager.default.fileExists(atPath: candidateURL.path)
        else {
            return nil
        }
        return candidateURL
    }

    /// Safe local file URL to the extension's default popup HTML, if declared and present.
    public var popupFileURL: URL? {
        resolvedLocalFileURL(relativePath: popupPath)
    }

    /// Safe local file URL to the extension's MV3 `side_panel.default_path` HTML, if declared and present.
    public var sidePanelFileURL: URL? {
        resolvedLocalFileURL(relativePath: sidePanelPath)
    }

    /// Preferred toolbar-click surface path: `action.default_popup` first, falling back to
    /// MV3 `side_panel.default_path` (e.g. Muse from Meta `panel/index.html`).
    public var effectivePopupPath: String? {
        if let popupPath, !popupPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return popupPath
        }
        if let sidePanelPath, !sidePanelPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return sidePanelPath
        }
        return nil
    }

    /// Whether the extension exposes an interactive toolbar popup or side-panel UI.
    public var hasInteractiveSurface: Bool {
        effectivePopupPath != nil
    }

    /// Safe local file URL to the extension's options HTML, if declared and present.
    public var optionsFileURL: URL? {
        resolvedLocalFileURL(relativePath: optionsPage)
    }

    /// `chrome-extension://<id>/<relativePath>` URL for native CEF extension contexts.
    public func chromeExtensionURLString(relativePath: String?) -> String? {
        guard let raw = relativePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }
        let trimmed = raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
        guard !trimmed.isEmpty, !trimmed.contains("..") else {
            return nil
        }
        return "chrome-extension://\(id)/\(trimmed)"
    }
}

// MARK: - Chrome Web Store Page Detection & Install State

/// Detected Chrome Web Store extension detail page currently loaded in an active tab.
public struct ChromeWebStorePageInfo: Sendable, Equatable, Hashable {
    public let extensionID: String
    public let pageURL: String
    public let pageTitle: String?

    public init(extensionID: String, pageURL: String, pageTitle: String? = nil) {
        self.extensionID = extensionID
        self.pageURL = pageURL
        self.pageTitle = pageTitle
    }

    /// Cleans the default " - Chrome Web Store" / " - Chrome 線上應用程式商店" suffix for display.
    public var displayName: String {
        guard let title = pageTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty
        else {
            return extensionID
        }
        let suffixes = [
            " - Chrome Web Store",
            " - Chrome 線上應用程式商店",
            " - Chrome 应用商店",
            " - Chrome ウェブストア",
        ]
        for suffix in suffixes where title.hasSuffix(suffix) {
            let trimmed = String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return title
    }
}

/// Live progress state for downloading and installing an extension.
public enum ChromeExtensionInstallState: Sendable, Equatable {
    case idle
    case downloading(extensionID: String, receivedBytes: Int64, expectedBytes: Int64)
    case extracting(extensionID: String)
    case failed(extensionID: String?, message: String)

    public var isBusy: Bool {
        switch self {
        case .downloading, .extracting:
            return true
        case .idle, .failed:
            return false
        }
    }

    public var activeExtensionID: String? {
        switch self {
        case .downloading(let id, _, _), .extracting(let id):
            return id
        case .failed(let id, _):
            return id
        case .idle:
            return nil
        }
    }

    /// Fraction in `0.0...1.0` when downloading with a known positive `Content-Length`, otherwise `nil`.
    public var progressFraction: Double? {
        guard case .downloading(_, let receivedBytes, let expectedBytes) = self,
              expectedBytes > 0
        else {
            return nil
        }
        return min(max(Double(receivedBytes) / Double(expectedBytes), 0.0), 1.0)
    }
}

// MARK: - Errors

/// Errors raised while parsing, downloading, validating, unpacking, or loading Chrome extensions.
public enum ChromeExtensionError: Error, LocalizedError, Sendable, Equatable {
    case invalidExtensionIDOrURL(String)
    case downloadFailed(statusCode: Int?, detail: String)
    case unavailableOnWebStore(String)
    case packageTooLarge(Int)
    case invalidCRXPackage(String)
    case extensionIDMismatch(expected: String, actual: String)
    case zipSlipBlocked(String)
    case extractionFailed(String)
    case directoryNotFound(String)
    case manifestMissing(String)
    case invalidManifest(String)
    case unsupportedManifestVersion(Int)
    case extensionNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalidExtensionIDOrURL(let input):
            return "無法識別 Chrome 擴充功能網址或 32 碼 ID：「\(input)」"
        case .downloadFailed(let statusCode, let detail):
            if let statusCode {
                return "下載擴充套件失敗（HTTP \(statusCode)）：\(detail)"
            }
            return "下載擴充套件失敗：\(detail)"
        case .unavailableOnWebStore(let extID):
            return "Chrome 線上應用程式商店目前未提供此擴充套件（\(extID)）的 CRX 下載，可能已下架或僅限特定平台。"
        case .packageTooLarge(let bytes):
            let mb = bytes / (1024 * 1024)
            return "擴充套件檔案過大（\(mb) MB），已超過安全上限。"
        case .invalidCRXPackage(let reason):
            return "CRX 套件格式無效：\(reason)"
        case .extensionIDMismatch(let expected, let actual):
            return "擴充套件 ID 驗證不符（預期 \(expected)，套件標頭為 \(actual)），已中止安裝。"
        case .zipSlipBlocked(let detail):
            return "偵測到不安全的壓縮檔路徑或符號連結，已攔截安裝：\(detail)"
        case .extractionFailed(let detail):
            return "解壓縮擴充套件失敗：\(detail)"
        case .directoryNotFound(let path):
            return "找不到指定的擴充功能資料夾：\(path)"
        case .manifestMissing(let path):
            return "資料夾內缺少 manifest.json：\(path)"
        case .invalidManifest(let detail):
            return "manifest.json 格式無效：\(detail)"
        case .unsupportedManifestVersion(let version):
            return "不支援的 manifest_version（\(version)），僅支援 Manifest V2 或 V3。"
        case .extensionNotFound(let id):
            return "找不到指定的擴充功能（\(id)）。"
        }
    }
}

// MARK: - Notifications

public extension Notification.Name {
    /// Posted whenever the installed or enabled Chrome extensions list changes.
    static let prismExtensionsDidChange = Notification.Name("com.projectprism.browser.extensionsDidChange")
    /// Posted when the active browser page navigates to or leaves a Chrome Web Store detail page.
    static let prismChromeWebStorePageDetected = Notification.Name("com.projectprism.browser.chromeWebStorePageDetected")
}
