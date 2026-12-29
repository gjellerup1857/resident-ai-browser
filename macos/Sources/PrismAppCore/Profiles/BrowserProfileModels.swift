import Foundation
import PrismSecurity

/// Curated native SF Symbol option for customizing a `BrowserProfile` avatar.
public struct ProfileIconOption: Identifiable, Sendable, Equatable, Hashable {
    public let symbol: String
    public let label: String

    public var id: String { symbol }

    public init(symbol: String, label: String) {
        self.symbol = symbol
        self.label = label
    }
}

// MARK: - Browser Profile Model

/// Represents an isolated local browser user profile (mirroring Brave's multi-profile model).
///
/// Security invariant:
/// - Contains ONLY non-secret display metadata and isolated directory identifiers.
/// - Sensitive credentials / session tokens MUST NEVER be stored on this struct or written to JSON;
///   they are persisted exclusively in macOS Keychain via `PrismKeychainStore`.
public struct BrowserProfile: Identifiable, Sendable, Codable, Equatable, Hashable {
    public static let defaultProfileID = "default"
    public static let defaultProfileName = "個人"
    public static let defaultStorageDirectoryName = "Default"
    public static let defaultIconName = "person.fill"
    public static let guestIconName = "person.crop.circle.badge.questionmark"
    public static let guestAvatarColorHex: UInt32 = 0x6B7280

    /// Curated native SF Symbol choices for customizing profile avatars.
    public static let selectableIcons: [ProfileIconOption] = [
        ProfileIconOption(symbol: "person.fill", label: "個人"),
        ProfileIconOption(symbol: "briefcase.fill", label: "工作"),
        ProfileIconOption(symbol: "laptopcomputer", label: "開發"),
        ProfileIconOption(symbol: "graduationcap.fill", label: "學習"),
        ProfileIconOption(symbol: "book.fill", label: "閱讀"),
        ProfileIconOption(symbol: "gamecontroller.fill", label: "娛樂"),
        ProfileIconOption(symbol: "paintbrush.fill", label: "設計"),
        ProfileIconOption(symbol: "globe", label: "日常"),
    ]

    public let id: String
    public var name: String
    public var avatarColorHex: UInt32
    public var iconName: String
    public var email: String?
    public var accountLabel: String?
    public var isSignedIn: Bool
    public let isGuest: Bool
    public let storageDirectoryName: String
    public let createdAt: Date
    public var lastActiveAt: Date

    public init(
        id: String,
        name: String,
        avatarColorHex: UInt32 = BrowserPreferencesStore.defaultProfileAccentColorHex,
        iconName: String = BrowserProfile.defaultIconName,
        email: String? = nil,
        accountLabel: String? = nil,
        isSignedIn: Bool = false,
        isGuest: Bool = false,
        storageDirectoryName: String,
        createdAt: Date = Date(),
        lastActiveAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.avatarColorHex = avatarColorHex & 0x00FF_FFFF
        self.iconName = iconName
        self.email = email
        self.accountLabel = accountLabel
        self.isSignedIn = isSignedIn
        self.isGuest = isGuest
        self.storageDirectoryName = storageDirectoryName
        self.createdAt = createdAt
        self.lastActiveAt = lastActiveAt
    }

    /// Whether this profile is the primary built-in default profile.
    public var isDefault: Bool {
        id == Self.defaultProfileID
    }

    /// CSS-style uppercase `#RRGGBB` hex string representing `avatarColorHex`.
    public var avatarColorHexString: String {
        String(format: "#%06X", avatarColorHex & 0x00FF_FFFF)
    }

    /// Single-character badge monogram derived from `name` (e.g. `"個"` or `"W"`).
    public var badgeInitial: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "個" }
        return String(first).uppercased()
    }

    /// Concise status subtitle shown in the Profile Switcher card.
    public var statusSubtitle: String {
        if isGuest {
            return "關閉視窗後清除瀏覽資料"
        }
        if isSignedIn {
            if let email = email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                return email
            }
            if let label = accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                return label
            }
            return "已登入本機帳號"
        }
        return "本機設定檔"
    }

    /// Canonical `SecretKeyIdentifier` used to store optional session credentials in macOS Keychain.
    public var sessionCredentialKeychainIdentifier: SecretKeyIdentifier {
        Self.sessionCredentialKeychainIdentifier(forProfileID: id)
    }

    public static func sessionCredentialKeychainIdentifier(forProfileID profileID: String) -> SecretKeyIdentifier {
        .customProvider("profile.session.\(profileID)")
    }

    /// Parses `#RRGGBB` or `RRGGBB` strings into a 24-bit RGB `UInt32`.
    public static func parseColorHex(_ raw: String) -> UInt32? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return nil
        }
        return value & 0x00FF_FFFF
    }

    /// Creates the default `"個人"` profile guaranteed to exist on first launch.
    public static func makeDefault(now: Date = Date()) -> BrowserProfile {
        BrowserProfile(
            id: defaultProfileID,
            name: defaultProfileName,
            avatarColorHex: BrowserPreferencesStore.defaultProfileAccentColorHex,
            iconName: defaultIconName,
            email: nil,
            accountLabel: nil,
            isSignedIn: false,
            isGuest: false,
            storageDirectoryName: defaultStorageDirectoryName,
            createdAt: now,
            lastActiveAt: now
        )
    }
}

// MARK: - Profile Isolation Storage Paths

/// Dedicated filesystem and preference isolation paths for a single `BrowserProfile`.
///
/// Integration layers (CEF `CefRequestContext` cache path, `BookmarkHistoryStore`, and
/// per-profile `UserDefaults` suite) consume these paths to guarantee strict separation between profiles.
public struct BrowserProfileStoragePaths: Sendable, Equatable {
    public let profileID: String
    public let isGuest: Bool
    /// Root isolation directory for this profile (`<baseDir>/profiles/<storageDirectoryName>` or temp guest dir).
    public let rootDirectory: URL
    /// Dedicated CEF cache / cookie / localStorage directory (`<root>/cef-cache`).
    public let cefCacheDirectory: URL
    /// Dedicated bookmarks & history directory (`<root>/migration`).
    public let bookmarksDirectory: URL
    /// Dedicated preferences JSON file path (`<root>/preferences.json`).
    public let preferencesFileURL: URL
    /// Dedicated `UserDefaults` suite name scoped to this profile.
    public let preferencesSuiteName: String

    public init(
        profileID: String,
        isGuest: Bool,
        rootDirectory: URL,
        cefCacheDirectory: URL,
        bookmarksDirectory: URL,
        preferencesFileURL: URL,
        preferencesSuiteName: String
    ) {
        self.profileID = profileID
        self.isGuest = isGuest
        self.rootDirectory = rootDirectory
        self.cefCacheDirectory = cefCacheDirectory
        self.bookmarksDirectory = bookmarksDirectory
        self.preferencesFileURL = preferencesFileURL
        self.preferencesSuiteName = preferencesSuiteName
    }
}

// MARK: - Persisted Snapshot & Errors

/// Immutable persisted state written to `profiles.json` with `0600` POSIX permissions.
public struct BrowserProfileSnapshot: Sendable, Codable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let activeProfileID: String
    public let profiles: [BrowserProfile]
    public let updatedAt: Date

    public init(
        schemaVersion: Int = BrowserProfileSnapshot.currentSchemaVersion,
        activeProfileID: String,
        profiles: [BrowserProfile],
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.activeProfileID = activeProfileID
        self.profiles = profiles
        self.updatedAt = updatedAt
    }
}

/// Typed user-presentable errors raised by `BrowserProfileManager`.
public enum BrowserProfileError: Error, LocalizedError, Sendable, Equatable {
    case emptyName
    case nameTooLong(maxLength: Int)
    case profileNotFound(String)
    case cannotDeleteLastProfile
    case cannotModifyGuestProfile
    case invalidAccountInput(String)
    case keychainFailure(String)
    case storageFailure(path: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "設定檔名稱不可為空白。"
        case .nameTooLong(let maxLength):
            return "設定檔名稱不可超過 \(maxLength) 個字元。"
        case .profileNotFound(let id):
            return "找不到指定的設定檔（\(id)）。"
        case .cannotDeleteLastProfile:
            return "至少須保留一個瀏覽器設定檔，無法刪除最後一個設定檔。"
        case .cannotModifyGuestProfile:
            return "訪客設定檔為臨時工作階段，不支援修改或登入。"
        case .invalidAccountInput(let reason):
            return reason
        case .keychainFailure(let detail):
            return "存取 macOS Keychain 失敗：\(detail)"
        case .storageFailure(let path, let detail):
            return "儲存設定檔資料失敗（\(path)）：\(detail)"
        }
    }
}

// MARK: - Cross-Window Broadcast Notifications

/// Cross-window `NotificationCenter` broadcast channel for multi-profile lifecycle events.
public enum BrowserProfileBroadcast {
    public static let didChangeActiveProfileNotification = Notification.Name(
        "com.projectprism.browser.activeProfileDidChange"
    )
    public static let didUpdateProfilesNotification = Notification.Name(
        "com.projectprism.browser.profilesDidUpdate"
    )
    public static let didRequestGuestWindowNotification = Notification.Name(
        "com.projectprism.browser.guestProfileWindowRequested"
    )
    public static let didRequestManageProfilesNotification = Notification.Name(
        "com.projectprism.browser.manageProfilesRequested"
    )

    public static let profileIDUserInfoKey = "profileID"
    public static let storageDirectoryNameUserInfoKey = "storageDirectoryName"
    public static let isGuestUserInfoKey = "isGuest"

    public static func postActiveProfileChanged(
        _ profile: BrowserProfile,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didChangeActiveProfileNotification,
            object: nil,
            userInfo: [
                profileIDUserInfoKey: profile.id,
                storageDirectoryNameUserInfoKey: profile.storageDirectoryName,
                isGuestUserInfoKey: profile.isGuest,
            ]
        )
    }

    public static func postProfilesDidUpdate(
        activeProfileID: String,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didUpdateProfilesNotification,
            object: nil,
            userInfo: [profileIDUserInfoKey: activeProfileID]
        )
    }

    public static func postGuestWindowRequested(
        _ guestProfile: BrowserProfile,
        center: NotificationCenter = .default
    ) {
        center.post(
            name: didRequestGuestWindowNotification,
            object: nil,
            userInfo: [
                profileIDUserInfoKey: guestProfile.id,
                storageDirectoryNameUserInfoKey: guestProfile.storageDirectoryName,
                isGuestUserInfoKey: true,
            ]
        )
    }

    public static func postManageProfilesRequested(center: NotificationCenter = .default) {
        center.post(name: didRequestManageProfilesNotification, object: nil)
    }
}
