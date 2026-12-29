import Combine
import Darwin
import Foundation
import PrismSecurity

/// Pure native macOS multi-profile manager (mirroring Brave's Profile management experience).
///
/// Responsibilities & security invariants:
/// - Manages persistent local user profiles (`create`, `update`, `switch`, `signIn`/`signOut`, `delete`)
///   and ephemeral Guest profiles with isolated storage paths for CEF cache, bookmarks, and preferences.
/// - Always guarantees at least one persistent profile exists (default `"個人"`).
/// - Persists profile metadata atomically to `profiles.json` with strict `0600` POSIX permissions
///   (`O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW` + `fchmod(0o600)` + `fsync` + `rename`).
/// - Strictly stores optional login credentials / session tokens ONLY in `PrismKeychainStore`
///   (macOS `Security.framework`), NEVER in plaintext JSON or `UserDefaults`.
@MainActor
public final class BrowserProfileManager: ObservableObject {
    public static let shared = BrowserProfileManager()
    public static let defaultFileName = "profiles.json"
    public static let maxProfileNameLength = 40

    /// Default macOS Application Support root directory for Project Prism browser profiles.
    public static func defaultBaseDataDirectory() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("com.projectprism.browser.macos", isDirectory: true)
    }

    @Published public private(set) var profiles: [BrowserProfile]
    @Published public private(set) var activeProfileID: String
    @Published public private(set) var activeGuestProfiles: [BrowserProfile] = []

    /// Base Application Support directory (`nil` in pure in-memory mode).
    public let baseDataDirectory: URL?
    /// Persisted metadata file path (`<baseDataDirectory>/profiles.json`, or `nil` in memory-only mode).
    public let storageURL: URL?
    /// Keychain store strictly guarding optional profile session credentials (zero plaintext fallback).
    public let keychainStore: PrismKeychainStore
    public let notificationCenter: NotificationCenter

    /// Currently active persistent profile (always valid; falls back to the first profile if needed).
    public var activeProfile: BrowserProfile {
        if let exact = profiles.first(where: { $0.id == activeProfileID }) {
            return exact
        }
        return profiles.first ?? BrowserProfile.makeDefault()
    }

    /// Initializes the profile manager.
    /// - Parameters:
    ///   - baseDataDirectory: Root data directory for `profiles.json` and per-profile isolated folders.
    ///     Pass `nil` for pure in-memory testing without disk side effects.
    ///   - keychainStore: Optional Keychain backend. Defaults to `.system()` on disk-backed instances
    ///     and an isolated in-memory backend when `baseDataDirectory == nil`.
    ///   - notificationCenter: Broadcast channel for cross-window synchronization.
    public init(
        baseDataDirectory: URL? = BrowserProfileManager.defaultBaseDataDirectory(),
        keychainStore: PrismKeychainStore? = nil,
        notificationCenter: NotificationCenter = .default
    ) {
        self.baseDataDirectory = baseDataDirectory
        self.storageURL = baseDataDirectory?.appendingPathComponent(Self.defaultFileName)
        if let keychainStore {
            self.keychainStore = keychainStore
        } else if baseDataDirectory != nil {
            self.keychainStore = .system()
        } else {
            self.keychainStore = KeychainStore(backend: InMemoryTestKeychainBackend())
        }
        self.notificationCenter = notificationCenter

        let defaultProfile = BrowserProfile.makeDefault()
        self.profiles = [defaultProfile]
        self.activeProfileID = defaultProfile.id

        try? reloadFromDisk()
    }

    // MARK: - Queries & Isolated Storage Paths

    /// Returns the profile matching `id` (searching both persistent profiles and active guest profiles).
    public func profile(withID id: String) -> BrowserProfile? {
        if let persistent = profiles.first(where: { $0.id == id }) {
            return persistent
        }
        return activeGuestProfiles.first(where: { $0.id == id })
    }

    /// Computes dedicated, isolated directories for CEF cache, bookmarks/history, and preferences.
    public func storagePaths(for profile: BrowserProfile) -> BrowserProfileStoragePaths {
        let safeDirName = Self.sanitizeStorageDirectoryName(profile.storageDirectoryName, fallbackID: profile.id)
        let rootDir: URL
        if profile.isGuest {
            rootDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("prism-guest-\(safeDirName)", isDirectory: true)
        } else {
            let base = baseDataDirectory ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("prism-profiles-memory", isDirectory: true)
            rootDir = base
                .appendingPathComponent("profiles", isDirectory: true)
                .appendingPathComponent(safeDirName, isDirectory: true)
        }

        let cefCache = rootDir.appendingPathComponent("cef-cache", isDirectory: true)
        let bookmarksDir = rootDir.appendingPathComponent("migration", isDirectory: true)
        let prefsFile = rootDir.appendingPathComponent("preferences.json")
        let suiteName = profile.isGuest
            ? "com.projectprism.browser.guest.\(safeDirName)"
            : "com.projectprism.browser.profile.\(safeDirName)"

        return BrowserProfileStoragePaths(
            profileID: profile.id,
            isGuest: profile.isGuest,
            rootDirectory: rootDir,
            cefCacheDirectory: cefCache,
            bookmarksDirectory: bookmarksDir,
            preferencesFileURL: prefsFile,
            preferencesSuiteName: suiteName
        )
    }

    /// Ensures the isolated `0700` storage subdirectories exist on disk for `profile`.
    @discardableResult
    public func ensureStorageDirectoriesExist(for profile: BrowserProfile) throws -> BrowserProfileStoragePaths {
        let paths = storagePaths(for: profile)
        guard profile.isGuest || baseDataDirectory != nil else {
            return paths
        }
        let fm = FileManager.default
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: NSNumber(value: Int16(0o700))]
        for dir in [paths.rootDirectory, paths.cefCacheDirectory, paths.bookmarksDirectory] {
            if !fm.fileExists(atPath: dir.path) {
                do {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: attrs)
                } catch {
                    throw BrowserProfileError.storageFailure(
                        path: dir.path,
                        detail: error.localizedDescription
                    )
                }
            }
        }
        return paths
    }

    /// Creates a `BookmarkHistoryStore` strictly scoped to `profile` (pure in-memory for Guest profiles).
    public func bookmarkHistoryStore(for profile: BrowserProfile) -> BookmarkHistoryStore {
        if profile.isGuest || baseDataDirectory == nil {
            return BookmarkHistoryStore(storageURL: nil)
        }
        let paths = storagePaths(for: profile)
        return BookmarkHistoryStore(dataDirectory: paths.bookmarksDirectory)
    }

    /// Returns whether a protected session credential exists in macOS Keychain for `profileID`.
    public func hasStoredSessionCredential(for profileID: String) -> Bool {
        let identifier = BrowserProfile.sessionCredentialKeychainIdentifier(forProfileID: profileID)
        return (try? keychainStore.hasSecret(for: identifier)) ?? false
    }

    // MARK: - Lifecycle Mutations

    /// Creates a new persistent profile with an isolated storage directory and persists atomically (`0600`).
    @discardableResult
    public func createProfile(
        name: String,
        avatarColorHex: UInt32? = nil,
        iconName: String = BrowserProfile.defaultIconName,
        switchImmediately: Bool = false
    ) throws -> BrowserProfile {
        let validatedName = try Self.validateProfileName(name)
        let now = Date()
        let shortToken = String(UUID().uuidString.lowercased().prefix(8))
        let profileID = "profile-\(shortToken)"
        let storageDirName = nextUniqueStorageDirectoryName()
        let chosenColor = avatarColorHex ?? nextDefaultAccentColorHex()
        let cleanedIcon = iconName.trimmingCharacters(in: .whitespacesAndNewlines)

        let created = BrowserProfile(
            id: profileID,
            name: validatedName,
            avatarColorHex: chosenColor,
            iconName: cleanedIcon.isEmpty ? BrowserProfile.defaultIconName : cleanedIcon,
            email: nil,
            accountLabel: nil,
            isSignedIn: false,
            isGuest: false,
            storageDirectoryName: storageDirName,
            createdAt: now,
            lastActiveAt: now
        )

        profiles.append(created)
        if switchImmediately {
            activeProfileID = created.id
        }

        try persistToDisk()
        BrowserProfileBroadcast.postProfilesDidUpdate(
            activeProfileID: activeProfileID,
            center: notificationCenter
        )
        if switchImmediately {
            BrowserProfileBroadcast.postActiveProfileChanged(created, center: notificationCenter)
        }
        return created
    }

    /// Updates a persistent profile's display name, accent color, and/or icon symbol.
    @discardableResult
    public func updateProfile(
        id: String,
        name: String? = nil,
        avatarColorHex: UInt32? = nil,
        iconName: String? = nil
    ) throws -> BrowserProfile {
        if activeGuestProfiles.contains(where: { $0.id == id }) {
            throw BrowserProfileError.cannotModifyGuestProfile
        }
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else {
            throw BrowserProfileError.profileNotFound(id)
        }

        var updated = profiles[idx]
        if let name {
            updated.name = try Self.validateProfileName(name)
        }
        if let avatarColorHex {
            updated.avatarColorHex = avatarColorHex & 0x00FF_FFFF
        }
        if let iconName {
            let trimmedIcon = iconName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedIcon.isEmpty {
                updated.iconName = trimmedIcon
            }
        }

        profiles[idx] = updated
        try persistToDisk()
        BrowserProfileBroadcast.postProfilesDidUpdate(
            activeProfileID: activeProfileID,
            center: notificationCenter
        )
        return updated
    }

    /// Switches the active persistent profile, refreshes `lastActiveAt`, persists `0600`,
    /// and notifies all open windows via `BrowserProfileBroadcast`.
    @discardableResult
    public func switchProfile(to id: String) throws -> BrowserProfile {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else {
            throw BrowserProfileError.profileNotFound(id)
        }

        var selected = profiles[idx]
        selected.lastActiveAt = Date()
        profiles[idx] = selected
        activeProfileID = selected.id

        try persistToDisk()
        BrowserProfileBroadcast.postActiveProfileChanged(selected, center: notificationCenter)
        BrowserProfileBroadcast.postProfilesDidUpdate(
            activeProfileID: activeProfileID,
            center: notificationCenter
        )
        return selected
    }

    /// Opens an ephemeral, isolated Guest profile that is never added to persistent `profiles.json`.
    /// Pass `broadcast: false` when the calling UI already opens the guest window via its own callback
    /// to avoid spawning duplicate incognito windows.
    @discardableResult
    public func createGuestProfile(broadcast: Bool = true) -> BrowserProfile {
        let now = Date()
        let token = String(UUID().uuidString.lowercased().prefix(8))
        let guest = BrowserProfile(
            id: "guest-\(token)",
            name: "訪客",
            avatarColorHex: BrowserProfile.guestAvatarColorHex,
            iconName: BrowserProfile.guestIconName,
            email: nil,
            accountLabel: nil,
            isSignedIn: false,
            isGuest: true,
            storageDirectoryName: "Guest-\(token)",
            createdAt: now,
            lastActiveAt: now
        )
        activeGuestProfiles.append(guest)
        if broadcast {
            BrowserProfileBroadcast.postGuestWindowRequested(guest, center: notificationCenter)
        }
        return guest
    }

    /// Closes an active Guest profile and removes its ephemeral temporary directory if created.
    public func closeGuestProfile(id: String) {
        guard let idx = activeGuestProfiles.firstIndex(where: { $0.id == id }) else {
            return
        }
        let guest = activeGuestProfiles.remove(at: idx)
        let paths = storagePaths(for: guest)
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let guestRoot = paths.rootDirectory.standardizedFileURL.path
        if guestRoot.hasPrefix(tempRoot) {
            try? FileManager.default.removeItem(at: paths.rootDirectory)
        }
    }

    /// Signs a local profile into an account label / email.
    ///
    /// Security invariant:
    /// Optional `sessionToken` is saved EXCLUSIVELY into `keychainStore` (macOS Keychain) and
    /// NEVER written into `profiles.json` or `UserDefaults`.
    @discardableResult
    public func signIn(
        profileID: String,
        accountLabel: String,
        email: String? = nil,
        sessionToken: String? = nil
    ) throws -> BrowserProfile {
        if activeGuestProfiles.contains(where: { $0.id == profileID }) {
            throw BrowserProfileError.cannotModifyGuestProfile
        }
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else {
            throw BrowserProfileError.profileNotFound(profileID)
        }

        let cleanedLabel = Self.sanitizeSingleLine(accountLabel)
        let cleanedEmail = email.map(Self.sanitizeSingleLine)
        let effectiveEmail: String? = (cleanedEmail?.isEmpty == false) ? cleanedEmail : nil

        guard !cleanedLabel.isEmpty || effectiveEmail != nil else {
            throw BrowserProfileError.invalidAccountInput("請輸入使用者名稱或電子郵件。")
        }

        if let effectiveEmail {
            guard Self.isValidBasicEmail(effectiveEmail) else {
                throw BrowserProfileError.invalidAccountInput("請輸入有效的電子郵件格式（例如 name@example.com）。")
            }
        }

        if let sessionToken {
            let trimmedToken = sessionToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedToken.isEmpty {
                do {
                    try keychainStore.setSecret(
                        trimmedToken,
                        for: BrowserProfile.sessionCredentialKeychainIdentifier(forProfileID: profileID)
                    )
                } catch {
                    throw BrowserProfileError.keychainFailure(error.localizedDescription)
                }
            }
        }

        var updated = profiles[idx]
        updated.accountLabel = cleanedLabel.isEmpty ? effectiveEmail : cleanedLabel
        updated.email = effectiveEmail
        updated.isSignedIn = true
        updated.lastActiveAt = Date()
        profiles[idx] = updated

        try persistToDisk()
        BrowserProfileBroadcast.postProfilesDidUpdate(
            activeProfileID: activeProfileID,
            center: notificationCenter
        )
        return updated
    }

    /// Signs out a local profile, clearing display account metadata and deleting any Keychain token.
    @discardableResult
    public func signOut(profileID: String) throws -> BrowserProfile {
        if activeGuestProfiles.contains(where: { $0.id == profileID }) {
            throw BrowserProfileError.cannotModifyGuestProfile
        }
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else {
            throw BrowserProfileError.profileNotFound(profileID)
        }

        try? keychainStore.deleteSecret(
            for: BrowserProfile.sessionCredentialKeychainIdentifier(forProfileID: profileID)
        )

        var updated = profiles[idx]
        updated.isSignedIn = false
        updated.email = nil
        updated.accountLabel = nil
        profiles[idx] = updated

        try persistToDisk()
        BrowserProfileBroadcast.postProfilesDidUpdate(
            activeProfileID: activeProfileID,
            center: notificationCenter
        )
        return updated
    }

    /// Deletes a persistent profile while enforcing that at least one profile always remains.
    /// If the active profile is deleted, automatically switches to the default (or first remaining) profile.
    @discardableResult
    public func deleteProfile(
        id: String,
        removeStorageFiles: Bool = false
    ) throws -> BrowserProfile {
        if activeGuestProfiles.contains(where: { $0.id == id }) {
            throw BrowserProfileError.cannotModifyGuestProfile
        }
        guard profiles.count > 1 else {
            throw BrowserProfileError.cannotDeleteLastProfile
        }
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else {
            throw BrowserProfileError.profileNotFound(id)
        }

        let removed = profiles.remove(at: idx)
        try? keychainStore.deleteSecret(
            for: BrowserProfile.sessionCredentialKeychainIdentifier(forProfileID: removed.id)
        )

        var switchedActive = false
        if activeProfileID == removed.id {
            let fallback = profiles.first(where: { $0.isDefault }) ?? profiles[0]
            activeProfileID = fallback.id
            switchedActive = true
        }

        try persistToDisk()

        if removeStorageFiles, let baseDir = baseDataDirectory {
            let paths = storagePaths(for: removed)
            let allowedParent = baseDir.appendingPathComponent("profiles", isDirectory: true).standardizedFileURL.path
            let targetPath = paths.rootDirectory.standardizedFileURL.path
            if targetPath.hasPrefix(allowedParent + "/") {
                try? FileManager.default.removeItem(at: paths.rootDirectory)
            }
        }

        if switchedActive {
            BrowserProfileBroadcast.postActiveProfileChanged(activeProfile, center: notificationCenter)
        }
        BrowserProfileBroadcast.postProfilesDidUpdate(
            activeProfileID: activeProfileID,
            center: notificationCenter
        )
        return removed
    }

    /// Reloads persisted profiles from `profiles.json` safely (`O_NOFOLLOW`), guaranteeing at least one default profile.
    public func reloadFromDisk() throws {
        guard let storageURL else { return }
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            let fallback = BrowserProfile.makeDefault()
            profiles = [fallback]
            activeProfileID = fallback.id
            return
        }

        let data = try Self.readFileNoFollow(at: storageURL)
        guard !data.isEmpty else {
            let fallback = BrowserProfile.makeDefault()
            profiles = [fallback]
            activeProfileID = fallback.id
            return
        }

        let decoded: BrowserProfileSnapshot
        do {
            decoded = try Self.makeJSONDecoder().decode(BrowserProfileSnapshot.self, from: data)
        } catch {
            throw BrowserProfileError.storageFailure(
                path: storageURL.path,
                detail: "讀取 profiles.json 失敗：\(error.localizedDescription)"
            )
        }

        // Filter out any accidental guest entries or duplicate IDs while guaranteeing >= 1 profile.
        var seenIDs = Set<String>()
        var validProfiles: [BrowserProfile] = []
        for profile in decoded.profiles where !profile.isGuest {
            guard seenIDs.insert(profile.id).inserted else { continue }
            validProfiles.append(profile)
        }

        if validProfiles.isEmpty {
            let fallback = BrowserProfile.makeDefault()
            profiles = [fallback]
            activeProfileID = fallback.id
            return
        }

        profiles = validProfiles
        if validProfiles.contains(where: { $0.id == decoded.activeProfileID }) {
            activeProfileID = decoded.activeProfileID
        } else {
            activeProfileID = validProfiles[0].id
        }
    }

    // MARK: - Private Helpers & 0600 Atomic Persistence

    private func nextUniqueStorageDirectoryName() -> String {
        let existing = Set(profiles.map { $0.storageDirectoryName.lowercased() })
        var index = 1
        while existing.contains("profile-\(index)") {
            index += 1
        }
        return "Profile-\(index)"
    }

    private func nextDefaultAccentColorHex() -> UInt32 {
        let swatches = ProfileAccentSwatch.allSwatches
        guard !swatches.isEmpty else {
            return BrowserPreferencesStore.defaultProfileAccentColorHex
        }
        return swatches[profiles.count % swatches.count].hex
    }

    private static func validateProfileName(_ raw: String) throws -> String {
        let cleaned = sanitizeSingleLine(raw)
        guard !cleaned.isEmpty else {
            throw BrowserProfileError.emptyName
        }
        guard cleaned.count <= maxProfileNameLength else {
            throw BrowserProfileError.nameTooLong(maxLength: maxProfileNameLength)
        }
        return cleaned
    }

    private static func sanitizeSingleLine(_ raw: String) -> String {
        let stripped = String(raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isValidBasicEmail(_ email: String) -> Bool {
        guard !email.contains(where: { $0.isWhitespace }) else { return false }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains(".") else {
            return false
        }
        let domainParts = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        return domainParts.count >= 2 && domainParts.allSatisfy { !$0.isEmpty }
    }

    private static func sanitizeStorageDirectoryName(_ raw: String, fallbackID: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let filtered = String(raw.unicodeScalars.filter { allowed.contains($0) })
        if !filtered.isEmpty && filtered != "." && filtered != ".." {
            return filtered
        }
        let fallbackFiltered = String(fallbackID.unicodeScalars.filter { allowed.contains($0) })
        return fallbackFiltered.isEmpty ? "Default" : fallbackFiltered
    }

    private func persistToDisk() throws {
        guard let storageURL else { return }
        let snapshot = BrowserProfileSnapshot(
            schemaVersion: BrowserProfileSnapshot.currentSchemaVersion,
            activeProfileID: activeProfileID,
            profiles: profiles.filter { !$0.isGuest },
            updatedAt: Date()
        )
        try Self.persistSnapshotToDisk(snapshot, destinationURL: storageURL)
    }

    private static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(style.format(date))
        }
        return encoder
    }

    private static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let standardStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let parsed = try? fractionalStyle.parse(raw) {
                return parsed
            }
            if let parsed = try? standardStyle.parse(raw) {
                return parsed
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date string: \(raw)"
            )
        }
        return decoder
    }

    private static func readFileNoFollow(at url: URL) throws -> Data {
        let fd = url.path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            throw BrowserProfileError.storageFailure(
                path: url.path,
                detail: "無法安全開啟設定檔資料（errno=\(errno)）"
            )
        }
        defer { Darwin.close(fd) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw BrowserProfileError.storageFailure(
                    path: url.path,
                    detail: "讀取設定檔資料失敗（errno=\(errno)）"
                )
            }
            if n == 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }

    private static func persistSnapshotToDisk(
        _ snapshot: BrowserProfileSnapshot,
        destinationURL: URL
    ) throws {
        let parentDir = destinationURL.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: parentDir.path) {
            do {
                try fm.createDirectory(
                    at: parentDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            } catch {
                throw BrowserProfileError.storageFailure(
                    path: parentDir.path,
                    detail: "無法建立設定檔目錄：\(error.localizedDescription)"
                )
            }
        }

        let payload: Data
        do {
            payload = try makeJSONEncoder().encode(snapshot)
        } catch {
            throw BrowserProfileError.storageFailure(
                path: destinationURL.path,
                detail: "JSON 編碼失敗：\(error.localizedDescription)"
            )
        }

        let tempURL = parentDir.appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let tempPath = tempURL.path
        let destPath = destinationURL.path

        let fd = tempPath.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw BrowserProfileError.storageFailure(
                path: tempPath,
                detail: "開啟暫存檔失敗（errno=\(errno)）"
            )
        }

        var cleanupTemp = true
        defer {
            Darwin.close(fd)
            if cleanupTemp {
                tempPath.withCString { _ = Darwin.unlink($0) }
            }
        }

        if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
            throw BrowserProfileError.storageFailure(
                path: tempPath,
                detail: "fchmod(0600) 失敗（errno=\(errno)）"
            )
        }

        try payload.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(
                    fd,
                    baseAddress.advanced(by: totalWritten),
                    rawBuffer.count - totalWritten
                )
                if written < 0 {
                    if errno == EINTR { continue }
                    throw BrowserProfileError.storageFailure(
                        path: tempPath,
                        detail: "write 失敗（errno=\(errno)）"
                    )
                }
                totalWritten += written
            }
        }

        if Darwin.fsync(fd) != 0 {
            throw BrowserProfileError.storageFailure(
                path: tempPath,
                detail: "fsync 失敗（errno=\(errno)）"
            )
        }

        let renamed = tempPath.withCString { src in
            destPath.withCString { dst in
                Darwin.rename(src, dst)
            }
        }
        guard renamed == 0 else {
            throw BrowserProfileError.storageFailure(
                path: destPath,
                detail: "rename 原子替換失敗（errno=\(errno)）"
            )
        }
        cleanupTemp = false
        _ = destPath.withCString { Darwin.chmod($0, mode_t(0o600)) }
    }
}
