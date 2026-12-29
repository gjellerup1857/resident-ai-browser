import Darwin
import Foundation
import os

/// Shared output of a single browser parser prior to store deduplication and persistence.
public struct ParsedBrowserData: Sendable {
    public var bookmarks: [ImportedBookmark]
    public var history: [ImportedHistoryEntry]
    public var skippedUnsafeUrlsCount: Int
    public var warnings: [String]
    /// Decoded favicon image bytes keyed by `MigrationURLSanitizer.normalizedKey(for:)` of bookmark page URLs.
    public var faviconsByPageKey: [String: Data]
    /// Decoded favicon image bytes keyed by lowercased hostname for host-level fallback hits.
    public var faviconsByHost: [String: Data]
    /// Optional sanitized `http`/`https` favicon URLs keyed by normalized page key.
    public var iconURLByPageKey: [String: String]

    public init(
        bookmarks: [ImportedBookmark] = [],
        history: [ImportedHistoryEntry] = [],
        skippedUnsafeUrlsCount: Int = 0,
        warnings: [String] = [],
        faviconsByPageKey: [String: Data] = [:],
        faviconsByHost: [String: Data] = [:],
        iconURLByPageKey: [String: String] = [:]
    ) {
        self.bookmarks = bookmarks
        self.history = history
        self.skippedUnsafeUrlsCount = skippedUnsafeUrlsCount
        self.warnings = warnings
        self.faviconsByPageKey = faviconsByPageKey
        self.faviconsByHost = faviconsByHost
        self.iconURLByPageKey = iconURLByPageKey
    }
}

/// Strict URL validator and canonicalizer enforcing the `http`/`https`-only migration security boundary.
public enum MigrationURLSanitizer: Sendable {
    private static let maxURLLength = 16_384

    /// Validates that a raw URL string strictly uses `http` or `https` with a valid non-empty host
    /// and contains no ASCII control characters.
    ///
    /// Rejects `javascript:`, `data:`, `file:`, `vbscript:`, `chrome://`, `about:`, `blob:`, etc.
    public static func sanitize(_ rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxURLLength else {
            return nil
        }

        // Reject embedded control characters (NUL, CR, LF, etc.) that could be used for smuggling.
        for scalar in trimmed.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return nil
        }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty
        else {
            return nil
        }

        // Ensure percent-encoded or whitespace-only host strings are rejected.
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        return trimmed
    }

    /// Computes a deterministic canonical key for deduplicating bookmarks and merging history entries.
    ///
    /// Normalization rules:
    /// - Lowercases scheme (`http`/`https`) and host.
    /// - Strips default ports (`:80` for `http`, `:443` for `https`).
    /// - Removes trailing slash on empty/root paths and redundant single trailing slash on paths.
    /// - Preserves query items and non-empty fragments (strips empty `#`).
    public static func normalizedKey(for sanitizedURL: String) -> String {
        guard var components = URLComponents(string: sanitizedURL),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return sanitizedURL.lowercased()
        }

        components.scheme = scheme
        components.host = host

        if let port = components.port {
            if (scheme == "http" && port == 80) || (scheme == "https" && port == 443) {
                components.port = nil
            }
        }

        var path = components.percentEncodedPath
        if path == "/" {
            path = ""
        } else if path.count > 1 && path.hasSuffix("/") {
            while path.count > 1 && path.hasSuffix("/") {
                path.removeLast()
            }
        }
        components.percentEncodedPath = path

        if let fragment = components.percentEncodedFragment, fragment.isEmpty {
            components.percentEncodedFragment = nil
        }

        return components.string ?? sanitizedURL.lowercased()
    }

    /// Cleans imported titles by trimming whitespace and replacing empty titles with the URL host.
    public static func cleanTitle(_ rawTitle: String?, fallbackURL: String) -> String {
        if let rawTitle {
            let cleaned = rawTitle
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return cleaned
            }
        }
        if let host = URLComponents(string: fallbackURL)?.host, !host.isEmpty {
            return host
        }
        return fallbackURL
    }

    /// Returns `true` when `title` is blank or merely echoes the bookmark's raw URL or hostname
    /// (e.g. `"www.pinterest.com"` or `"pinterest.com"` for `https://www.pinterest.com/...`),
    /// indicating that a richer real bookmark title should replace it on re-import.
    public static func isFallbackHostOrURLTitle(_ title: String, for url: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        let lowerTitle = trimmed.lowercased()
        let lowerURL = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerTitle == lowerURL {
            return true
        }
        if let host = URLComponents(string: url)?.host?.lowercased(), !host.isEmpty {
            if lowerTitle == host {
                return true
            }
            if host.hasPrefix("www."), lowerTitle == String(host.dropFirst(4)) {
                return true
            }
            if lowerTitle == "https://\(host)" || lowerTitle == "http://\(host)"
                || lowerTitle == "https://\(host)/" || lowerTitle == "http://\(host)/"
            {
                return true
            }
        }
        return false
    }
}

/// Epoch conversion utilities for Chromium (WebKit 1601-01-01 µs) and Apple CoreData (2001-01-01 s).
public enum MigrationEpochConverter: Sendable {
    /// Exact seconds between 1601-01-01T00:00:00Z and 1970-01-01T00:00:00Z.
    public static let webkitToUnixOffsetSeconds: Double = 11_644_473_600.0
    /// Lower plausible timestamp bound (1970-01-01T00:00:00Z).
    private static let minPlausibleUnixSeconds: Double = 0.0
    /// Upper plausible timestamp bound (2200-01-01T00:00:00Z).
    private static let maxPlausibleUnixSeconds: Double = 7_258_118_400.0

    /// Converts Chromium/WebKit microseconds since 1601-01-01 UTC into a Foundation `Date`.
    public static func dateFromWebKitMicroseconds(_ microseconds: Int64) -> Date? {
        guard microseconds > 0 else { return nil }
        let unixSeconds = (Double(microseconds) / 1_000_000.0) - webkitToUnixOffsetSeconds
        guard unixSeconds.isFinite,
              unixSeconds >= minPlausibleUnixSeconds,
              unixSeconds <= maxPlausibleUnixSeconds
        else {
            return nil
        }
        return Date(timeIntervalSince1970: unixSeconds)
    }

    /// Converts a stringified Chromium/WebKit microsecond timestamp (as found in `Bookmarks` JSON).
    public static func dateFromWebKitMicrosecondsString(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let micros = Int64(trimmed) else { return nil }
        return dateFromWebKitMicroseconds(micros)
    }

    /// Converts Apple CoreData / CFAbsoluteTime seconds since 2001-01-01 UTC into a Foundation `Date`.
    public static func dateFromCoreDataSeconds(_ seconds: Double?) -> Date? {
        guard let seconds, seconds.isFinite else { return nil }
        let date = Date(timeIntervalSinceReferenceDate: seconds)
        let unixSeconds = date.timeIntervalSince1970
        guard unixSeconds >= minPlausibleUnixSeconds,
              unixSeconds <= maxPlausibleUnixSeconds
        else {
            return nil
        }
        return date
    }
}

/// Defense-in-depth file guard ensuring credential/cookie databases are never touched
/// and POSIX permission denials (`EPERM`/`EACCES`) are accurately detected.
enum MigrationFileSecurity: Sendable {
    /// Explicit allowlist of exact file basenames the migration engine is ever permitted to read.
    private static let allowedSourceBasenames: Set<String> = [
        "bookmarks",
        "history",
        "favicons",
        "storablesidebar.json",
        "bookmarks.plist",
        "history.db",
    ]

    /// Explicit denylist of sensitive credential/cookie/autofill filenames.
    private static let forbiddenSensitiveBasenames: Set<String> = [
        "login data",
        "login data-journal",
        "login data-wal",
        "login data-shm",
        "login data for account",
        "cookies",
        "cookies-journal",
        "cookies-wal",
        "cookies-shm",
        "cookies.binarycookies",
        "web data",
        "web data-journal",
        "network persistent state",
        "keychain.plist",
        "key4.db",
        "logins.json",
        "local state",
        "preferences",
    ]

    /// Verifies that `url` is an explicitly permitted bookmark/sidebar/history file and never a credential/cookie file.
    static func assertAllowedSourceFile(_ url: URL) throws {
        let lowerName = url.lastPathComponent.lowercased()
        if forbiddenSensitiveBasenames.contains(lowerName) || !allowedSourceBasenames.contains(lowerName) {
            throw BrowserMigrationError.forbiddenSensitiveFile(path: url.path)
        }
    }

    /// Returns `true` if the error (or any nested `NSUnderlyingErrorKey`) indicates `EPERM`, `EACCES`,
    /// or `NSFileReadNoPermissionError`.
    static func isPermissionDeniedError(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 8 {
            if nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EPERM) || nsError.code == Int(EACCES)) {
                return true
            }
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    /// Probes whether a path exists and whether reading it is blocked by POSIX/TCC permissions (`EPERM`/`EACCES`).
    enum PathAccessStatus: Sendable, Equatable {
        case readable
        case permissionDenied
        case notFound
    }

    static func probeReadAccess(at url: URL) -> PathAccessStatus {
        let path = url.path
        var st = stat()
        let lstatResult = path.withCString { Darwin.lstat($0, &st) }
        if lstatResult != 0 {
            let err = errno
            if err == EPERM || err == EACCES {
                return .permissionDenied
            }
            return .notFound
        }

        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        if isDir {
            let accessResult = path.withCString { Darwin.access($0, R_OK | X_OK) }
            if accessResult == 0 {
                // Verify directory stream can actually be opened (catches macOS TCC restrictions on ~/Library/Safari).
                let dirPtr = path.withCString { Darwin.opendir($0) }
                if let dirPtr {
                    Darwin.closedir(dirPtr)
                    return .readable
                }
                let err = errno
                if err == EPERM || err == EACCES {
                    return .permissionDenied
                }
                return .notFound
            }
            let err = errno
            return (err == EPERM || err == EACCES) ? .permissionDenied : .notFound
        } else {
            // Attempt an actual O_RDONLY open (catches both chmod 000 EACCES and macOS TCC EPERM).
            let fd = path.withCString { Darwin.open($0, O_RDONLY) }
            if fd >= 0 {
                Darwin.close(fd)
                return .readable
            }
            let err = errno
            if err == EPERM || err == EACCES {
                return .permissionDenied
            }
            return .notFound
        }
    }

    /// Reads raw bytes from an allowlisted source file, mapping `EPERM`/`EACCES` cleanly to `.fullDiskAccessRequired`.
    static func readAllowedFileData(at url: URL, browser: MigrationBrowserKind) throws -> Data {
        try assertAllowedSourceFile(url)
        switch probeReadAccess(at: url) {
        case .notFound:
            throw BrowserMigrationError.sourceNotFound(browser: browser, path: url.path)
        case .permissionDenied:
            throw BrowserMigrationError.fullDiskAccessRequired(
                browser: browser,
                path: url.path,
                guidance: BrowserMigrationError.fullDiskAccessGuidance(for: browser)
            )
        case .readable:
            break
        }

        do {
            return try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            if isPermissionDeniedError(error) {
                throw BrowserMigrationError.fullDiskAccessRequired(
                    browser: browser,
                    path: url.path,
                    guidance: BrowserMigrationError.fullDiskAccessGuidance(for: browser)
                )
            }
            throw BrowserMigrationError.malformedSource(
                browser: browser,
                path: url.path,
                detail: error.localizedDescription
            )
        }
    }
}

/// Safe `FileHandle` wrapper for draining stdout/stderr concurrently across `DispatchQueue` in Swift 6.
private final class SendableFileHandleBox: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) {
        self.handle = handle
    }
}

/// Executes fixed read-only SQL queries against a temporary isolated copy of a browser SQLite database
/// via `/usr/bin/sqlite3 -readonly -json <temp_copy> <fixed_sql>` using pure `argv` execution (no shell).
///
/// This avoids linking system `libsqlite3.tbd` alongside `libprism_core.a`'s bundled SQLite while
/// preventing lock contention with running browsers and eliminating SQL/shell injection vectors.
enum ReadOnlySQLiteQueryRunner: Sendable {
    private static let sqlite3ExecutableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")

    static func queryJSON<Row: Decodable>(
        databaseURL: URL,
        sql: String,
        browser: MigrationBrowserKind,
        as rowType: Row.Type
    ) throws -> [Row] {
        try MigrationFileSecurity.assertAllowedSourceFile(databaseURL)

        switch MigrationFileSecurity.probeReadAccess(at: databaseURL) {
        case .notFound:
            throw BrowserMigrationError.sourceNotFound(browser: browser, path: databaseURL.path)
        case .permissionDenied:
            throw BrowserMigrationError.fullDiskAccessRequired(
                browser: browser,
                path: databaseURL.path,
                guidance: BrowserMigrationError.fullDiskAccessGuidance(for: browser)
            )
        case .readable:
            break
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("prism-migration-sqlite-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let copiedDbURL = tempDir.appendingPathComponent(databaseURL.lastPathComponent)
        do {
            try fm.copyItem(at: databaseURL, to: copiedDbURL)
        } catch {
            if MigrationFileSecurity.isPermissionDeniedError(error) {
                throw BrowserMigrationError.fullDiskAccessRequired(
                    browser: browser,
                    path: databaseURL.path,
                    guidance: BrowserMigrationError.fullDiskAccessGuidance(for: browser)
                )
            }
            throw BrowserMigrationError.malformedSource(
                browser: browser,
                path: databaseURL.path,
                detail: "無法複製唯讀暫存資料庫：\(error.localizedDescription)"
            )
        }

        // Also copy SQLite WAL/SHM/journal sidecar files if present so recent uncommitted writes are visible.
        for suffix in ["-wal", "-shm", "-journal"] {
            let sidecarSource = URL(fileURLWithPath: databaseURL.path + suffix)
            if fm.fileExists(atPath: sidecarSource.path) {
                let sidecarDest = URL(fileURLWithPath: copiedDbURL.path + suffix)
                try? fm.copyItem(at: sidecarSource, to: sidecarDest)
            }
        }

        let (exitCode, stdoutData, stderrText) = try executeSQLiteProcess(
            copiedDatabaseURL: copiedDbURL,
            sql: sql,
            browser: browser,
            originalPath: databaseURL.path
        )

        guard exitCode == 0 else {
            throw BrowserMigrationError.sqliteQueryFailed(
                browser: browser,
                path: databaseURL.path,
                exitCode: exitCode,
                stderr: stderrText
            )
        }

        // `/usr/bin/sqlite3 -json` emits empty stdout when a query returns zero rows.
        let hasNonWhitespace = stdoutData.contains { byte in
            byte != 0x20 && byte != 0x0A && byte != 0x0D && byte != 0x09
        }
        guard hasNonWhitespace else {
            return []
        }

        do {
            return try JSONDecoder().decode([Row].self, from: stdoutData)
        } catch {
            throw BrowserMigrationError.malformedSource(
                browser: browser,
                path: databaseURL.path,
                detail: "解析 SQLite JSON 輸出失敗：\(error.localizedDescription)"
            )
        }
    }

    private static func executeSQLiteProcess(
        copiedDatabaseURL: URL,
        sql: String,
        browser: MigrationBrowserKind,
        originalPath: String
    ) throws -> (exitCode: Int32, stdout: Data, stderr: String) {
        let process = Process()
        process.executableURL = sqlite3ExecutableURL
        process.arguments = ["-readonly", "-json", copiedDatabaseURL.path, sql]
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw BrowserMigrationError.sqliteQueryFailed(
                browser: browser,
                path: originalPath,
                exitCode: -1,
                stderr: error.localizedDescription
            )
        }

        // Close parent's write ends immediately so EOF is delivered as soon as sqlite3 exits.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        // Drain stdout and stderr concurrently BEFORE waitUntilExit() to avoid 64KB pipe buffer deadlocks.
        let stderrBox = SendableFileHandleBox(stderrPipe.fileHandleForReading)
        let stderrBuffer = OSAllocatedUnfairLock<Data>(initialState: Data())
        let drainGroup = DispatchGroup()
        drainGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let errData = (try? stderrBox.handle.readToEnd()) ?? Data()
            stderrBuffer.withLock { $0 = errData }
            drainGroup.leave()
        }

        let stdoutData = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
        drainGroup.wait()
        process.waitUntilExit()

        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()

        let stderrData = stderrBuffer.withLock { $0 }
        let stderrString = String(decoding: stderrData, as: UTF8.self)
        return (process.terminationStatus, stdoutData, stderrString)
    }
}

/// Lossy integer decoding helper for SQLite JSON numeric columns that may arrive as Int, Double, or String.
struct LossyInt: Decodable, Sendable {
    let value: Int

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(Int.self) {
            self.value = intVal
        } else if let doubleVal = try? container.decode(Double.self), doubleVal.isFinite {
            self.value = Int(doubleVal)
        } else if let strVal = try? container.decode(String.self), let parsed = Int(strVal) {
            self.value = parsed
        } else {
            self.value = 0
        }
    }
}

/// Lossy Int64 decoding helper for WebKit microsecond timestamps in SQLite JSON or Bookmarks JSON.
struct LossyInt64: Decodable, Sendable {
    let value: Int64

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let int64Val = try? container.decode(Int64.self) {
            self.value = int64Val
        } else if let doubleVal = try? container.decode(Double.self), doubleVal.isFinite {
            self.value = Int64(doubleVal)
        } else if let strVal = try? container.decode(String.self), let parsed = Int64(strVal) {
            self.value = parsed
        } else {
            self.value = 0
        }
    }
}

/// Lossy Double decoding helper for Safari CoreData timestamps in SQLite JSON.
struct LossyDouble: Decodable, Sendable {
    let value: Double

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let doubleVal = try? container.decode(Double.self) {
            self.value = doubleVal
        } else if let intVal = try? container.decode(Int64.self) {
            self.value = Double(intVal)
        } else if let strVal = try? container.decode(String.self), let parsed = Double(strVal) {
            self.value = parsed
        } else {
            self.value = .nan
        }
    }
}
