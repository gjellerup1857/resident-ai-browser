import AppKit
import CefBridge
import Foundation
import os

public enum DownloadRecordState: String, Sendable, Codable, Equatable {
    case inProgress
    case completed
    case canceled
}

public struct DownloadRecord: Identifiable, Sendable, Equatable, Codable {
    public let id: UInt32
    public let url: String
    public let fileName: String
    public let fullPath: String
    public let receivedBytes: Int64
    public let totalBytes: Int64
    public let percentComplete: Int
    public let state: DownloadRecordState
    public let startedAt: Date

    public init(
        id: UInt32,
        url: String,
        fileName: String,
        fullPath: String,
        receivedBytes: Int64,
        totalBytes: Int64,
        percentComplete: Int,
        state: DownloadRecordState,
        startedAt: Date = Date()
    ) {
        self.id = id
        self.url = url
        self.fileName = fileName
        self.fullPath = fullPath
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.percentComplete = percentComplete
        self.state = state
        self.startedAt = startedAt
    }
}

private struct DownloadPreferencesSnapshot: Sendable {
    var downloadDirectoryPath: String
    var askWhereToSaveBeforeDownload: Bool
    var callbacksInstalled: Bool = false
}

private func readFixedCString<T>(from tuple: T) -> String {
    withUnsafeBytes(of: tuple) { rawBuffer in
        guard let baseAddress = rawBuffer.baseAddress else { return "" }
        let length = strnlen(baseAddress.assumingMemoryBound(to: CChar.self), rawBuffer.count)
        return String(decoding: rawBuffer.prefix(length), as: UTF8.self)
    }
}

private func sanitizeDownloadFileName(_ rawName: String, fallbackURL: String) -> String {
    let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    let candidate: String
    if !trimmed.isEmpty {
        candidate = (trimmed as NSString).lastPathComponent
    } else if let parsedURL = URL(string: fallbackURL), !parsedURL.lastPathComponent.isEmpty,
              parsedURL.lastPathComponent != "/" {
        candidate = parsedURL.lastPathComponent
    } else {
        candidate = "download"
    }

    if candidate.isEmpty || candidate == "." || candidate == ".." || candidate == "/" {
        return "download"
    }
    return candidate
}

private func writeBoundedUTF8(_ string: String, to buffer: UnsafeMutablePointer<CChar>, capacity: Int) {
    guard capacity > 0 else { return }
    let utf8Bytes = Array(string.utf8)
    var copyLength = min(utf8Bytes.count, capacity - 1)
    // Avoid splitting a multi-byte UTF-8 sequence when truncating to capacity.
    if copyLength < utf8Bytes.count {
        while copyLength > 0 && (utf8Bytes[copyLength] & 0xC0) == 0x80 {
            copyLength -= 1
        }
    }
    if copyLength > 0 {
        utf8Bytes.withUnsafeBytes { src in
            guard let srcBase = src.baseAddress else { return }
            memcpy(buffer, srcBase, copyLength)
        }
    }
    buffer[copyLength] = 0
}

private func makeDownloadRecord(from snapshot: PrismCefDownloadSnapshot) -> DownloadRecord {
    let url = readFixedCString(from: snapshot.url)
    let suggestedName = readFixedCString(from: snapshot.suggested_name)
    let fullPath = readFixedCString(from: snapshot.full_path)

    let derivedFileName: String
    if !fullPath.isEmpty {
        derivedFileName = (fullPath as NSString).lastPathComponent
    } else {
        derivedFileName = sanitizeDownloadFileName(suggestedName, fallbackURL: url)
    }

    let state: DownloadRecordState
    if snapshot.is_complete {
        state = .completed
    } else if snapshot.is_canceled {
        state = .canceled
    } else if snapshot.is_in_progress {
        state = .inProgress
    } else {
        state = .canceled
    }

    return DownloadRecord(
        id: snapshot.id,
        url: url,
        fileName: derivedFileName,
        fullPath: fullPath,
        receivedBytes: snapshot.received_bytes,
        totalBytes: snapshot.total_bytes,
        percentComplete: Int(snapshot.percent_complete),
        state: state,
        startedAt: Date()
    )
}

@MainActor
public final class DownloadManager: ObservableObject {
    public static let downloadDirectoryPathDefaultsKey =
        "com.projectprism.browser.downloadDirectoryPath"
    public static let askWhereToSaveBeforeDownloadDefaultsKey =
        "com.projectprism.browser.askWhereToSaveBeforeDownload"

    public static let shared = DownloadManager()

    @Published public private(set) var downloads: [DownloadRecord] = []

    @Published public var downloadDirectoryPath: String {
        didSet {
            userDefaults.set(downloadDirectoryPath, forKey: Self.downloadDirectoryPathDefaultsKey)
            let updatedPath = downloadDirectoryPath
            preferencesLock.withLock { prefs in
                prefs.downloadDirectoryPath = updatedPath
            }
        }
    }

    @Published public var askWhereToSaveBeforeDownload: Bool {
        didSet {
            userDefaults.set(
                askWhereToSaveBeforeDownload,
                forKey: Self.askWhereToSaveBeforeDownloadDefaultsKey
            )
            let updatedAsk = askWhereToSaveBeforeDownload
            preferencesLock.withLock { prefs in
                prefs.askWhereToSaveBeforeDownload = updatedAsk
            }
        }
    }

    private let userDefaults: UserDefaults
    private nonisolated let preferencesLock: OSAllocatedUnfairLock<DownloadPreferencesSnapshot>

    public static var defaultDownloadsDirectoryPath: String {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
            ?? (NSHomeDirectory() as NSString).appendingPathComponent("Downloads")
    }

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults

        let storedPath = userDefaults.string(forKey: Self.downloadDirectoryPathDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPath = (storedPath?.isEmpty == false)
            ? storedPath!
            : Self.defaultDownloadsDirectoryPath
        let resolvedAsk = userDefaults.bool(forKey: Self.askWhereToSaveBeforeDownloadDefaultsKey)

        self.downloadDirectoryPath = resolvedPath
        self.askWhereToSaveBeforeDownload = resolvedAsk
        self.preferencesLock = OSAllocatedUnfairLock(
            initialState: DownloadPreferencesSnapshot(
                downloadDirectoryPath: resolvedPath,
                askWhereToSaveBeforeDownload: resolvedAsk,
                callbacksInstalled: false
            )
        )
    }

    deinit {
        let wasInstalled = preferencesLock.withLock { prefs -> Bool in
            let current = prefs.callbacksInstalled
            prefs.callbacksInstalled = false
            return current
        }
        if wasInstalled {
            prism_cef_runtime_set_download_callbacks(nil, nil, nil)
        }
    }

    nonisolated func snapshotPreferences() -> (directoryPath: String, askWhereToSave: Bool) {
        preferencesLock.withLock { prefs in
            (prefs.downloadDirectoryPath, prefs.askWhereToSaveBeforeDownload)
        }
    }

    public func installCefCallbacks() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        prism_cef_runtime_set_download_callbacks(
            prismCefBeforeDownloadTrampoline,
            prismCefDownloadUpdatedTrampoline,
            context
        )
        preferencesLock.withLock { prefs in
            prefs.callbacksInstalled = true
        }
    }

    public func uninstallCefCallbacks() {
        let wasInstalled = preferencesLock.withLock { prefs -> Bool in
            let current = prefs.callbacksInstalled
            prefs.callbacksInstalled = false
            return current
        }
        guard wasInstalled else { return }
        prism_cef_runtime_set_download_callbacks(nil, nil, nil)
    }

    public func cancelDownload(id: UInt32) {
        prism_cef_download_cancel(id)
    }

    public func revealInFinder(id: UInt32) {
        guard let record = downloads.first(where: { $0.id == id }),
              !record.fullPath.isEmpty,
              FileManager.default.fileExists(atPath: record.fullPath) else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.fullPath)])
    }

    public func openDownloadedFile(id: UInt32) {
        guard let record = downloads.first(where: { $0.id == id }),
              !record.fullPath.isEmpty,
              FileManager.default.fileExists(atPath: record.fullPath) else {
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: record.fullPath))
    }

    public func clearCompletedDownloads() {
        downloads.removeAll { $0.state != .inProgress }
    }

    public func recordDownloadUpdateForTesting(_ record: DownloadRecord) {
        applyDownloadUpdate(record)
    }

    fileprivate func applyDownloadUpdate(_ record: DownloadRecord) {
        if let existingIndex = downloads.firstIndex(where: { $0.id == record.id }) {
            let existing = downloads[existingIndex]
            let merged = DownloadRecord(
                id: record.id,
                url: record.url.isEmpty ? existing.url : record.url,
                fileName: record.fileName.isEmpty ? existing.fileName : record.fileName,
                fullPath: record.fullPath.isEmpty ? existing.fullPath : record.fullPath,
                receivedBytes: record.receivedBytes,
                totalBytes: record.totalBytes,
                percentComplete: record.percentComplete,
                state: record.state,
                startedAt: existing.startedAt
            )
            downloads[existingIndex] = merged
        } else {
            downloads.insert(record, at: 0)
        }
    }
}

private let prismCefBeforeDownloadTrampoline: PrismCefBeforeDownloadCallback = {
    snapshotPtr,
    outTargetPath,
    outTargetPathCap,
    outShowDialog,
    rawContext in
    guard let rawContext else {
        return false
    }
    let manager = Unmanaged<DownloadManager>.fromOpaque(rawContext).takeUnretainedValue()
    let prefs = manager.snapshotPreferences()

    let suggestedName = readFixedCString(from: snapshotPtr.pointee.suggested_name)
    let sourceURL = readFixedCString(from: snapshotPtr.pointee.url)
    let safeFileName = sanitizeDownloadFileName(suggestedName, fallbackURL: sourceURL)

    let expandedDir = (prefs.directoryPath as NSString).expandingTildeInPath
    let effectiveDir = expandedDir.isEmpty
        ? (NSHomeDirectory() as NSString).appendingPathComponent("Downloads")
        : expandedDir
    try? FileManager.default.createDirectory(
        atPath: effectiveDir,
        withIntermediateDirectories: true,
        attributes: nil
    )

    let targetPath = (effectiveDir as NSString).appendingPathComponent(safeFileName)
    writeBoundedUTF8(targetPath, to: outTargetPath, capacity: outTargetPathCap)
    outShowDialog.pointee = prefs.askWhereToSave
    return true
}

private let prismCefDownloadUpdatedTrampoline: PrismCefDownloadUpdatedCallback = {
    snapshotPtr,
    rawContext in
    guard let rawContext else {
        return
    }
    let manager = Unmanaged<DownloadManager>.fromOpaque(rawContext).takeUnretainedValue()
    let record = makeDownloadRecord(from: snapshotPtr.pointee)
    if Thread.isMainThread {
        MainActor.assumeIsolated {
            manager.applyDownloadUpdate(record)
        }
    } else {
        Task { @MainActor in
            manager.applyDownloadUpdate(record)
        }
    }
}
