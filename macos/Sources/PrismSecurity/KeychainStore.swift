import Foundation
import os
import Security

/// Non-secret metadata describing a stored Keychain item.
public struct KeychainItemMetadata: Sendable, Equatable {
    public let service: String
    public let account: String
    public let accessible: String
    public let synchronizable: Bool

    public init(service: String, account: String, accessible: String, synchronizable: Bool) {
        self.service = service
        self.account = account
        self.accessible = accessible
        self.synchronizable = synchronizable
    }
}

/// Low-level Keychain persistence abstraction.
///
/// Production code MUST use `SystemKeychainBackend` backed by macOS `Security.framework`.
/// `InMemoryTestKeychainBackend` exists solely for unit testing in headless environments
/// without interactive Keychain UI permissions.
public protocol KeychainBackendProtocol: Sendable {
    var service: String { get }

    func save(account: String, data: Data) throws
    func load(account: String) throws -> Data?
    func exists(account: String) throws -> Bool
    func delete(account: String) throws
    func metadata(account: String) throws -> KeychainItemMetadata?
}

/// Production macOS Keychain backend calling `SecItemAdd`, `SecItemCopyMatching`,
/// `SecItemUpdate`, and `SecItemDelete` directly.
///
/// Enforces:
/// - `kSecClass = kSecClassGenericPassword`
/// - `kSecAttrService = "com.projectprism.browser.macos"` (overridable for test isolation)
/// - `kSecAttrAccessible = kSecAttrAccessibleWhenUnlockedThisDeviceOnly`
/// - `kSecAttrSynchronizable = kCFBooleanFalse` (never synced to iCloud Keychain)
/// - Zero plaintext file, SQLite, plist, or `UserDefaults` fallback.
public final class SystemKeychainBackend: KeychainBackendProtocol, Sendable {
    public static let defaultService = "com.projectprism.browser.macos"
    public static let requiredAccessibility = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String

    public let service: String
    public let accessGroup: String?

    public init(
        service: String = SystemKeychainBackend.defaultService,
        accessGroup: String? = nil
    ) {
        self.service = service
        self.accessGroup = accessGroup
    }

    /// Constructs the canonical `SecItemAdd` dictionary enforcing device-only unlocked accessibility.
    public func makeAddQuery(account: String, data: Data) -> [String: Any] {
        var query = baseQuery(account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        query[kSecAttrLabel as String] = "Project Prism (\(account))"
        return query
    }

    /// Constructs the canonical `SecItemUpdate` attributes dictionary enforcing device-only unlocked accessibility.
    public func makeUpdateAttributes(data: Data) -> [String: Any] {
        [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    public func save(account: String, data: Data) throws {
        let addQuery = makeAddQuery(account: account, data: data)
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)

        if addStatus == errSecSuccess {
            return
        }

        if addStatus == errSecDuplicateItem {
            // Delete and re-add instead of updating in place so macOS Login Keychain
            // refreshes the item's ACL to the currently running binary's code signature
            // (preventing `errSecAuthFailed` after ad-hoc development rebuilds).
            let deleteStatus = SecItemDelete(baseQuery(account: account) as CFDictionary)
            if deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound {
                let readdStatus = SecItemAdd(addQuery as CFDictionary, nil)
                if readdStatus == errSecSuccess {
                    return
                }
                throw Self.mapStatus(readdStatus, operation: "SecItemAdd(replace)")
            }
            let matchQuery = baseQuery(account: account)
            let updateAttributes = makeUpdateAttributes(data: data)
            let updateStatus = SecItemUpdate(
                matchQuery as CFDictionary,
                updateAttributes as CFDictionary
            )
            if updateStatus == errSecSuccess {
                return
            }
            throw Self.mapStatus(updateStatus, operation: "SecItemUpdate")
        }

        throw Self.mapStatus(addStatus, operation: "SecItemAdd")
    }

    public func load(account: String) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw Self.mapStatus(status, operation: "SecItemCopyMatching")
        }
        guard let data = result as? Data else {
            throw KeychainError.unexpectedDataFormat
        }
        return data
    }

    public func exists(account: String) throws -> Bool {
        var query = baseQuery(account: account)
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return false
        }
        if status == errSecSuccess {
            return true
        }
        throw Self.mapStatus(status, operation: "SecItemCopyMatching(exists)")
    }

    public func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw Self.mapStatus(status, operation: "SecItemDelete")
    }

    public func metadata(account: String) throws -> KeychainItemMetadata? {
        var query = baseQuery(account: account)
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw Self.mapStatus(status, operation: "SecItemCopyMatching(metadata)")
        }
        guard let attrs = result as? [String: Any] else {
            throw KeychainError.unexpectedDataFormat
        }

        let itemService = (attrs[kSecAttrService as String] as? String) ?? service
        let itemAccount = (attrs[kSecAttrAccount as String] as? String) ?? account
        let accessible = (attrs[kSecAttrAccessible as String] as? String) ?? ""
        let synchronizable: Bool
        if let boolVal = attrs[kSecAttrSynchronizable as String] as? Bool {
            synchronizable = boolVal
        } else if let numVal = attrs[kSecAttrSynchronizable as String] as? NSNumber {
            synchronizable = numVal.boolValue
        } else {
            synchronizable = false
        }

        return KeychainItemMetadata(
            service: itemService,
            account: itemAccount,
            accessible: accessible,
            synchronizable: synchronizable
        )
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private static func mapStatus(_ status: OSStatus, operation: String) -> KeychainError {
        switch status {
        case errSecInteractionNotAllowed:
            return .interactionNotAllowed
        case errSecAuthFailed:
            return .authenticationFailed
        default:
            return .osStatus(status, operation: operation)
        }
    }
}

/// Process-local in-memory backend strictly for automated tests in headless environments
/// without interactive Keychain permissions. Never writes to disk.
public final class InMemoryTestKeychainBackend: KeychainBackendProtocol, Sendable {
    private struct StoredEntry: Sendable {
        let data: Data
        let accessible: String
        let synchronizable: Bool
    }

    public let service: String
    private let storage = OSAllocatedUnfairLock<[String: StoredEntry]>(initialState: [:])

    public init(service: String = "com.projectprism.browser.macos.inmemory-test") {
        self.service = service
    }

    public func save(account: String, data: Data) throws {
        let entry = StoredEntry(
            data: data,
            accessible: SystemKeychainBackend.requiredAccessibility,
            synchronizable: false
        )
        storage.withLock { state in
            state[account] = entry
        }
    }

    public func load(account: String) throws -> Data? {
        storage.withLock { state in
            state[account]?.data
        }
    }

    public func exists(account: String) throws -> Bool {
        storage.withLock { state in
            state[account] != nil
        }
    }

    public func delete(account: String) throws {
        storage.withLock { state in
            _ = state.removeValue(forKey: account)
        }
    }

    public func metadata(account: String) throws -> KeychainItemMetadata? {
        let serviceName = service
        return storage.withLock { state in
            guard let entry = state[account] else {
                return nil
            }
            return KeychainItemMetadata(
                service: serviceName,
                account: account,
                accessible: entry.accessible,
                synchronizable: entry.synchronizable
            )
        }
    }

    public var storedAccountCount: Int {
        storage.withLock { $0.count }
    }

    public func clearAll() {
        storage.withLock { $0.removeAll() }
    }
}

/// High-level macOS Keychain secret store for API keys, OAuth tokens, and local MCP tokens.
///
/// Defaults to `SystemKeychainBackend` (`Security.framework`). Never falls back to plaintext files,
/// SQLite, plist, or `UserDefaults`.
public final class KeychainStore: Sendable {
    public let backend: any KeychainBackendProtocol

    public init(backend: any KeychainBackendProtocol = SystemKeychainBackend()) {
        self.backend = backend
    }

    public static func system(
        service: String = SystemKeychainBackend.defaultService,
        accessGroup: String? = nil
    ) -> KeychainStore {
        KeychainStore(backend: SystemKeychainBackend(service: service, accessGroup: accessGroup))
    }

    public func setSecret(_ value: String, for identifier: SecretKeyIdentifier) throws {
        try setSecret(RedactedSecretValue(utf8String: value), for: identifier)
    }

    public func setSecret(_ secret: RedactedSecretValue, for identifier: SecretKeyIdentifier) throws {
        let account = try identifier.validatedAccountName()
        guard !secret.isEmpty else {
            throw KeychainError.emptySecret
        }
        try backend.save(account: account, data: secret.exposeData())
    }

    public func getSecret(for identifier: SecretKeyIdentifier) throws -> RedactedSecretValue? {
        let account = try identifier.validatedAccountName()
        guard let data = try backend.load(account: account) else {
            return nil
        }
        return RedactedSecretValue(data: data)
    }

    public func hasSecret(for identifier: SecretKeyIdentifier) throws -> Bool {
        let account = try identifier.validatedAccountName()
        return try backend.exists(account: account)
    }

    public func deleteSecret(for identifier: SecretKeyIdentifier) throws {
        let account = try identifier.validatedAccountName()
        try backend.delete(account: account)
    }

    public func metadata(for identifier: SecretKeyIdentifier) throws -> KeychainItemMetadata? {
        let account = try identifier.validatedAccountName()
        return try backend.metadata(account: account)
    }

    public func configuredIdentifiers(
        in candidates: [SecretKeyIdentifier] = SecretKeyIdentifier.standardCases
    ) throws -> Set<SecretKeyIdentifier> {
        var present = Set<SecretKeyIdentifier>()
        for candidate in candidates {
            if try hasSecret(for: candidate) {
                present.insert(candidate)
            }
        }
        return present
    }
}

/// Alias matching references in Settings UI specifications.
public typealias PrismKeychainStore = KeychainStore
