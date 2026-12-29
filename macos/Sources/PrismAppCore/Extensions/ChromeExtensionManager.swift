import CefBridge
import CryptoKit
import Darwin
import Foundation

// MARK: - C Callback Bridge Context

private final class ChromeWebStoreCallbackContext: @unchecked Sendable {
    let onDetected: @Sendable (String, String, String?) -> Void

    init(onDetected: @escaping @Sendable (String, String, String?) -> Void) {
        self.onDetected = onDetected
    }
}

private let prismChromeWebStoreDetectedTrampoline: PrismChromeWebStoreInstallCallback = {
    _, extIdPtr, pageUrlPtr, pageTitlePtr, rawCtx in
    guard let rawCtx else { return }
    let box = Unmanaged<ChromeWebStoreCallbackContext>.fromOpaque(rawCtx).takeUnretainedValue()
    let extID = String(cString: extIdPtr)
    let pageURL = String(cString: pageUrlPtr)
    let title = pageTitlePtr.map { String(cString: $0) }
    box.onDetected(extID, pageURL, title)
}

/// Thread-safe, nonisolated lifetime owner for the global `CefBridge` CWS callback pointer.
private final class ChromeWebStoreCallbackRegistration: @unchecked Sendable {
    private let lock = NSLock()
    private var rawContextPtr: UnsafeMutableRawPointer?

    func register(onDetected: @escaping @Sendable (String, String, String?) -> Void) {
        unregister()
        let box = ChromeWebStoreCallbackContext(onDetected: onDetected)
        let retainedPtr = Unmanaged.passRetained(box).toOpaque()
        lock.lock()
        rawContextPtr = retainedPtr
        lock.unlock()
        prism_cef_set_chrome_web_store_install_callback(
            prismChromeWebStoreDetectedTrampoline,
            retainedPtr
        )
    }

    func unregister() {
        lock.lock()
        let oldPtr = rawContextPtr
        rawContextPtr = nil
        lock.unlock()
        if let oldPtr {
            prism_cef_set_chrome_web_store_install_callback(nil, nil)
            Unmanaged<ChromeWebStoreCallbackContext>.fromOpaque(oldPtr).release()
        }
    }

    deinit {
        unregister()
    }
}

// MARK: - Streaming CRX Download Delegate (Per-Task Native Chunking, ~128 KiB Progress Updates)

private final class StreamingCRXDownloadTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func store(_ task: URLSessionDataTask) {
        lock.lock()
        let shouldCancel = cancelled
        self.task = task
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = task
        lock.unlock()
        current?.cancel()
    }
}

private final class StreamingCRXDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let extensionID: String
    private let maxBytes: Int
    private let progressStrideBytes: Int64
    private let onProgress: @Sendable (Int64, Int64) -> Void

    private var continuation: CheckedContinuation<Data, Error>?
    private var receivedData = Data()
    private var expectedBytes: Int64 = -1
    private var lastReportedBytes: Int64 = 0
    private var finished = false

    init(
        extensionID: String,
        maxBytes: Int,
        progressStrideBytes: Int64 = 128 * 1024,
        continuation: CheckedContinuation<Data, Error>,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) {
        self.extensionID = extensionID
        self.maxBytes = maxBytes
        self.progressStrideBytes = progressStrideBytes
        self.continuation = continuation
        self.onProgress = onProgress
    }

    private func finishLocked(with result: Result<Data, Error>) -> CheckedContinuation<Data, Error>? {
        guard !finished else { return nil }
        finished = true
        let cont = continuation
        continuation = nil
        return cont
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        var immediateError: Error?
        var expected: Int64 = response.expectedContentLength > 0 ? response.expectedContentLength : -1

        if let httpResponse = response as? HTTPURLResponse {
            if httpResponse.statusCode == 204 {
                immediateError = ChromeExtensionError.unavailableOnWebStore(extensionID)
            } else if !(200...299).contains(httpResponse.statusCode) {
                immediateError = ChromeExtensionError.downloadFailed(
                    statusCode: httpResponse.statusCode,
                    detail: HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
                )
            } else if expected > Int64(maxBytes) {
                immediateError = ChromeExtensionError.packageTooLarge(Int(expected))
            }
        } else if expected > Int64(maxBytes) {
            immediateError = ChromeExtensionError.packageTooLarge(Int(expected))
        }

        if let immediateError {
            lock.lock()
            let cont = finishLocked(with: .failure(immediateError))
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(throwing: immediateError)
            return
        }

        lock.lock()
        if finished {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        if expected < 0 {
            expected = -1
        }
        expectedBytes = expected
        if expected > 0 {
            receivedData.reserveCapacity(min(Int(expected), 8 * 1024 * 1024))
        }
        lock.unlock()

        onProgress(0, expected)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var overflowError: Error?
        var progressUpdate: (Int64, Int64)?

        lock.lock()
        if finished {
            lock.unlock()
            dataTask.cancel()
            return
        }
        let nextTotal = receivedData.count + data.count
        if nextTotal > maxBytes {
            overflowError = ChromeExtensionError.packageTooLarge(nextTotal)
            let cont = finishLocked(with: .failure(overflowError!))
            lock.unlock()
            dataTask.cancel()
            cont?.resume(throwing: overflowError!)
            return
        }
        receivedData.append(data)
        let current = Int64(receivedData.count)
        let expected = expectedBytes
        if current - lastReportedBytes >= progressStrideBytes || (expected > 0 && current >= expected) {
            lastReportedBytes = current
            progressUpdate = (current, expected)
        }
        lock.unlock()

        if let progressUpdate {
            onProgress(progressUpdate.0, progressUpdate.1)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var finalProgress: (Int64, Int64)?
        let result: Result<Data, Error>

        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        if let error {
            result = .failure(
                ChromeExtensionError.downloadFailed(
                    statusCode: nil,
                    detail: error.localizedDescription
                )
            )
        } else if receivedData.isEmpty {
            result = .failure(ChromeExtensionError.unavailableOnWebStore(extensionID))
        } else {
            let finalCount = Int64(receivedData.count)
            if finalCount > lastReportedBytes {
                lastReportedBytes = finalCount
                finalProgress = (finalCount, expectedBytes)
            }
            result = .success(receivedData)
        }
        let cont = finishLocked(with: result)
        lock.unlock()

        if let finalProgress {
            onProgress(finalProgress.0, finalProgress.1)
        }
        switch result {
        case .success(let payload):
            cont?.resume(returning: payload)
        case .failure(let err):
            cont?.resume(throwing: err)
        }
    }
}

/// Lightweight per-task delegate that fetches at most the first `maxPrefixBytes` (default 64 KiB)
/// of a CRX package using HTTP `Range: bytes=0-65535` (accepting both `206 Partial Content` and
/// `200 OK`, aborting immediately once the prefix cap is reached so servers ignoring `Range` never
/// transfer multi-megabyte archives).
private final class StreamingCRXHeaderPrefixDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maxPrefixBytes: Int
    private var continuation: CheckedContinuation<Data?, Never>?
    private var receivedData = Data()
    private var finished = false

    init(
        maxPrefixBytes: Int = 65_536,
        continuation: CheckedContinuation<Data?, Never>
    ) {
        self.maxPrefixBytes = maxPrefixBytes
        self.continuation = continuation
    }

    private func takeContinuationLocked() -> CheckedContinuation<Data?, Never>? {
        guard !finished else { return nil }
        finished = true
        let cont = continuation
        continuation = nil
        return cont
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let httpResponse = response as? HTTPURLResponse,
           httpResponse.statusCode != 200 && httpResponse.statusCode != 206
        {
            lock.lock()
            let cont = takeContinuationLocked()
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(returning: nil)
            return
        }

        lock.lock()
        if finished {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        receivedData.reserveCapacity(min(maxPrefixBytes, 16 * 1024))
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var completedPayload: Data?
        var completedCont: CheckedContinuation<Data?, Never>?

        lock.lock()
        if finished {
            lock.unlock()
            dataTask.cancel()
            return
        }
        let remaining = maxPrefixBytes - receivedData.count
        if remaining > 0 {
            if data.count <= remaining {
                receivedData.append(data)
            } else {
                receivedData.append(data.prefix(remaining))
            }
        }
        if receivedData.count >= maxPrefixBytes {
            completedPayload = receivedData
            completedCont = takeContinuationLocked()
        }
        lock.unlock()

        if let completedCont {
            dataTask.cancel()
            completedCont.resume(returning: completedPayload)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        let cont = takeContinuationLocked()
        let payload: Data? = (error == nil && !receivedData.isEmpty) ? receivedData : nil
        lock.unlock()
        cont?.resume(returning: payload)
    }
}

// MARK: - Manifest Parsing & Safe Unpack Helpers (Non-Isolated, Pure File/Data Logic)

private enum ChromeExtensionUnpackWorker {
    static let maxCRXDownloadBytes = 100 * 1024 * 1024
    static let maxContentScriptPayloadBytes = 4 * 1024 * 1024

    struct ParsedCRXHeader: Sendable {
        let formatVersion: UInt32
        let headerLength: UInt32
        let zipOffset: Int
        let zipLength: Int
        let crxID: String?
    }

    static func parseCRXHeader(_ data: Data) throws -> ParsedCRXHeader {
        var info = PrismCefCrxHeaderInfo()
        let ok: Bool = data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else {
                return false
            }
            return prism_cef_crx_parse_header(base, data.count, &info)
        }
        guard ok, info.valid else {
            let errTuple = info.error_message
            let errCap = MemoryLayout.size(ofValue: errTuple)
            let errMessage = withUnsafePointer(to: errTuple) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: errCap) {
                    String(cString: $0)
                }
            }
            throw ChromeExtensionError.invalidCRXPackage(errMessage.isEmpty ? "Unknown CRX header error" : errMessage)
        }
        let crxIDTuple = info.crx_id
        let crxIDCap = MemoryLayout.size(ofValue: crxIDTuple)
        let crxIDString = withUnsafePointer(to: crxIDTuple) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: crxIDCap) {
                String(cString: $0)
            }
        }
        return ParsedCRXHeader(
            formatVersion: info.format_version,
            headerLength: info.header_length,
            zipOffset: Int(info.zip_offset),
            zipLength: Int(info.zip_length),
            crxID: crxIDString.isEmpty ? nil : crxIDString
        )
    }

    static func validateZipNoZipSlip(at zipURL: URL) throws {
        var errBuf = [CChar](repeating: 0, count: 512)
        let ok = zipURL.path.withCString { pathPtr in
            prism_cef_zip_validate_archive_no_zip_slip(pathPtr, &errBuf, errBuf.count)
        }
        if !ok {
            let reason = errBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            throw ChromeExtensionError.zipSlipBlocked(reason.isEmpty ? "Unsafe ZIP entry detected" : reason)
        }
    }

    static func unzipVerifiedArchive(zipURL: URL, destinationDir: URL) throws {
        try validateZipNoZipSlip(at: zipURL)

        let fm = FileManager.default
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-qq", "-o", zipURL.path, "-d", destinationDir.path]

        let stderrPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw ChromeExtensionError.extractionFailed("無法啟動 /usr/bin/unzip：\(error.localizedDescription)")
        }
        process.waitUntilExit()

        // unzip exits with 0 (success) or 1 (non-fatal warning, e.g. extra bytes before ZIP header).
        if process.terminationStatus != 0 && process.terminationStatus != 1 {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ChromeExtensionError.extractionFailed(
                errText.isEmpty ? "unzip 結束代碼 \(process.terminationStatus)" : errText
            )
        }

        // Second-layer post-extraction verification: reject any symlinks or paths escaping destinationDir.
        let canonicalRoot = destinationDir.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        guard let enumerator = fm.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else {
            throw ChromeExtensionError.extractionFailed("無法驗證解壓縮目錄內容。")
        }

        for case let itemURL as URL in enumerator {
            let values = try itemURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                throw ChromeExtensionError.zipSlipBlocked("解壓縮結果包含被禁止的符號連結：\(itemURL.lastPathComponent)")
            }
            let resolvedItem = itemURL.standardizedFileURL.resolvingSymlinksInPath()
            if !resolvedItem.path.hasPrefix(rootPrefix) {
                throw ChromeExtensionError.zipSlipBlocked("解壓縮檔案路徑逸出目標目錄：\(itemURL.lastPathComponent)")
            }
        }
    }

    static func resolveLocalizedManifestString(
        _ rawText: String,
        extensionDir: String,
        defaultLocale: String?,
        preferredLocale: String?
    ) -> String {
        guard rawText.contains("__MSG_") else {
            return rawText
        }
        var outBuf = [CChar](repeating: 0, count: max(4096, rawText.utf8.count * 4 + 256))
        let written: Int = rawText.withCString { rawPtr in
            extensionDir.withCString { dirPtr in
                let callWithDefault: (UnsafePointer<CChar>?) -> Int = { defPtr in
                    if let preferredLocale, !preferredLocale.isEmpty {
                        return preferredLocale.withCString { prefPtr in
                            prism_cef_extension_resolve_localized_string(
                                rawPtr,
                                dirPtr,
                                defPtr,
                                prefPtr,
                                &outBuf,
                                outBuf.count
                            )
                        }
                    }
                    return prism_cef_extension_resolve_localized_string(
                        rawPtr,
                        dirPtr,
                        defPtr,
                        nil,
                        &outBuf,
                        outBuf.count
                    )
                }
                if let defaultLocale, !defaultLocale.isEmpty {
                    return defaultLocale.withCString { defPtr in
                        callWithDefault(defPtr)
                    }
                }
                return callWithDefault(nil)
            }
        }
        guard written > 0 else {
            return rawText
        }
        return outBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    static func sanitizeVersionDirectoryComponent(_ rawVersion: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        var scalars = String.UnicodeScalarView()
        for scalar in rawVersion.unicodeScalars {
            if allowed.contains(scalar) {
                scalars.append(scalar)
            } else {
                scalars.append("_")
            }
        }
        let cleaned = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "0.0.0"
        }
        return String(cleaned.prefix(64))
    }

    static func generateDeterministicUnpackedID(for directoryURL: URL) -> String {
        let canonicalPath = directoryURL.standardizedFileURL.resolvingSymlinksInPath().path
        let digest = SHA256.hash(data: Data(canonicalPath.utf8))
        var result = ""
        result.reserveCapacity(32)
        for byte in digest.prefix(16) {
            let hi = Int((byte >> 4) & 0x0F)
            let lo = Int(byte & 0x0F)
            result.append(Character(UnicodeScalar(97 + hi)!))
            result.append(Character(UnicodeScalar(97 + lo)!))
        }
        return result
    }

    static func extractCRXPublicKeyBase64(_ data: Data) -> String? {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress, data.count > 0 else {
                return nil
            }
            let needed = prism_cef_crx_extract_public_key_base64(base, data.count, nil, 0)
            guard needed > 0 else { return nil }
            var outBuf = [CChar](repeating: 0, count: needed + 1)
            let written = prism_cef_crx_extract_public_key_base64(base, data.count, &outBuf, outBuf.count)
            guard written > 0 else { return nil }
            let base64 = outBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            return base64.isEmpty ? nil : base64
        }
    }

    /// Computes Chromium's canonical 32-character `[a-p]` extension ID from a Base64-encoded
    /// DER public key (`SHA-256(der)[0..<16]`) to cryptographically verify manifest `"key"` repairs.
    static func extensionID(fromPublicKeyBase64 base64: String) -> String? {
        guard let der = Data(base64Encoded: base64), !der.isEmpty else {
            return nil
        }
        let digest = SHA256.hash(data: der)
        var out = ""
        out.reserveCapacity(32)
        for byte in digest.prefix(16) {
            let hi = Int((byte >> 4) & 0x0F)
            let lo = Int(byte & 0x0F)
            out.append(Character(UnicodeScalar(97 + hi)!))
            out.append(Character(UnicodeScalar(97 + lo)!))
        }
        return out
    }

    static func manifestHasKeyField(at installPath: String) -> Bool {
        let manifestURL = URL(fileURLWithPath: installPath, isDirectory: true)
            .appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let key = json["key"] as? String
        else {
            return false
        }
        return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func injectPublicKeyIntoManifestIfMissing(
        publicKeyBase64: String,
        in extensionDirURL: URL
    ) throws {
        let trimmedKey = publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return }

        let manifestURL = extensionDirURL.standardizedFileURL.appendingPathComponent("manifest.json")
        let manifestData = try Data(contentsOf: manifestURL)
        let rawJSON = try JSONSerialization.jsonObject(with: manifestData, options: [])
        guard var manifest = rawJSON as? [String: Any] else {
            return
        }
        if let existingKey = manifest["key"] as? String,
           !existingKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return
        }
        manifest["key"] = trimmedKey
        let updatedData = try JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .sortedKeys]
        )
        try updatedData.write(to: manifestURL, options: .atomic)
    }

    static func parseManifest(
        in extensionDirURL: URL,
        extensionID: String,
        sourceStoreURL: String?,
        isUnpacked: Bool,
        isEnabled: Bool,
        isPinnedToToolbar: Bool = true,
        preferredLocale: String?
    ) throws -> ChromeExtensionRecord {
        let fm = FileManager.default
        let standardizedDir = extensionDirURL.standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: standardizedDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw ChromeExtensionError.directoryNotFound(standardizedDir.path)
        }

        let manifestURL = standardizedDir.appendingPathComponent("manifest.json")
        var manifestIsDir: ObjCBool = false
        guard fm.fileExists(atPath: manifestURL.path, isDirectory: &manifestIsDir), !manifestIsDir.boolValue else {
            throw ChromeExtensionError.manifestMissing(standardizedDir.path)
        }

        let manifestData: Data
        do {
            manifestData = try Data(contentsOf: manifestURL)
        } catch {
            throw ChromeExtensionError.invalidManifest(error.localizedDescription)
        }

        let rawJSON: Any
        do {
            rawJSON = try JSONSerialization.jsonObject(with: manifestData, options: [])
        } catch {
            throw ChromeExtensionError.invalidManifest(error.localizedDescription)
        }

        guard let manifest = rawJSON as? [String: Any] else {
            throw ChromeExtensionError.invalidManifest("根節點必須是 JSON 物件。")
        }

        // Manifest version (must be 2 or 3).
        let manifestVersion: Int
        if let intVal = manifest["manifest_version"] as? Int {
            manifestVersion = intVal
        } else if let numVal = manifest["manifest_version"] as? NSNumber,
                  CFGetTypeID(numVal) != CFBooleanGetTypeID()
        {
            manifestVersion = numVal.intValue
        } else {
            throw ChromeExtensionError.invalidManifest("缺少必要欄位 manifest_version。")
        }
        guard manifestVersion == 2 || manifestVersion == 3 else {
            throw ChromeExtensionError.unsupportedManifestVersion(manifestVersion)
        }

        let defaultLocale = (manifest["default_locale"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let rawName = manifest["name"] as? String,
              !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw ChromeExtensionError.invalidManifest("缺少必要欄位 name。")
        }
        let localizedName = resolveLocalizedManifestString(
            rawName,
            extensionDir: standardizedDir.path,
            defaultLocale: defaultLocale,
            preferredLocale: preferredLocale
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        guard let rawVersion = manifest["version"] as? String,
              !rawVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw ChromeExtensionError.invalidManifest("缺少必要欄位 version。")
        }
        let version = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)

        let rawDescription = (manifest["description"] as? String) ?? ""
        let localizedDescription = resolveLocalizedManifestString(
            rawDescription,
            extensionDir: standardizedDir.path,
            defaultLocale: defaultLocale,
            preferredLocale: preferredLocale
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        // Icon resolution: prefer 128 -> 64 -> 48 -> 32 -> largest available in `icons`,
        // falling back to `action.default_icon` / `browser_action.default_icon`.
        let resolvedIconPath = pickBestIconPath(manifest: manifest, extensionDirURL: standardizedDir)

        // Popup resolution: MV3 `action.default_popup` or MV2 `browser_action.default_popup` / `page_action.default_popup`.
        let popupPath = extractPopupPath(manifest: manifest)

        // MV3 Side Panel resolution: `side_panel.default_path` (e.g. Muse from Meta `panel/index.html`).
        let sidePanelPath = extractSidePanelPath(manifest: manifest)

        // Options page resolution: `options_ui.page` or legacy `options_page`.
        let optionsPage = extractOptionsPage(manifest: manifest)

        // Permissions + host_permissions (deduplicated, order-preserving).
        var permissions: [String] = []
        var seenPermissions = Set<String>()
        for key in ["permissions", "optional_permissions", "host_permissions"] {
            if let list = manifest[key] as? [String] {
                for item in list {
                    let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, seenPermissions.insert(trimmed).inserted {
                        permissions.append(trimmed)
                    }
                }
            }
        }

        // Content scripts.
        let contentScripts = extractContentScripts(manifest: manifest)

        // Background service worker (MV3) or background scripts/page (MV2).
        let hasBackgroundService: Bool
        if let bgDict = manifest["background"] as? [String: Any] {
            hasBackgroundService = !bgDict.isEmpty
        } else if let bgValue = manifest["background"], !(bgValue is NSNull) {
            hasBackgroundService = true
        } else {
            hasBackgroundService = false
        }

        return ChromeExtensionRecord(
            id: extensionID,
            name: localizedName.isEmpty ? rawName : localizedName,
            version: version,
            description: localizedDescription,
            iconPath: resolvedIconPath,
            installPath: standardizedDir.path,
            manifestVersion: manifestVersion,
            isEnabled: isEnabled,
            contentScripts: contentScripts,
            popupPath: popupPath,
            sidePanelPath: sidePanelPath,
            optionsPage: optionsPage,
            permissions: permissions,
            sourceStoreURL: sourceStoreURL,
            installedAt: Date(),
            isUnpacked: isUnpacked,
            defaultLocale: defaultLocale,
            isPinnedToToolbar: isPinnedToToolbar,
            hasBackgroundService: hasBackgroundService
        )
    }

    private static func pickBestIconPath(manifest: [String: Any], extensionDirURL: URL) -> String? {
        func resolveRelativeIcon(_ rawRel: String) -> String? {
            let trimmed = rawRel.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
            guard !stripped.isEmpty,
                  stripped.withCString({ prism_cef_zip_entry_path_is_safe($0) })
            else {
                return nil
            }
            let base = extensionDirURL.standardizedFileURL.resolvingSymlinksInPath()
            let candidate = base.appendingPathComponent(stripped).standardizedFileURL.resolvingSymlinksInPath()
            let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
            guard candidate.path.hasPrefix(prefix),
                  FileManager.default.fileExists(atPath: candidate.path)
            else {
                return nil
            }
            return candidate.path
        }

        func pickFromIconDict(_ dict: [String: Any]) -> String? {
            let preferredSizes = ["128", "96", "64", "48", "32", "24", "16"]
            for sizeKey in preferredSizes {
                if let rel = dict[sizeKey] as? String, let resolved = resolveRelativeIcon(rel) {
                    return resolved
                }
            }
            let sortedNumericKeys = dict.keys.sorted { (Int($0) ?? 0) > (Int($1) ?? 0) }
            for key in sortedNumericKeys {
                if let rel = dict[key] as? String, let resolved = resolveRelativeIcon(rel) {
                    return resolved
                }
            }
            return nil
        }

        if let iconsDict = manifest["icons"] as? [String: Any],
           let picked = pickFromIconDict(iconsDict)
        {
            return picked
        }
        for actionKey in ["action", "browser_action", "page_action"] {
            if let actionDict = manifest[actionKey] as? [String: Any] {
                if let iconDict = actionDict["default_icon"] as? [String: Any],
                   let picked = pickFromIconDict(iconDict)
                {
                    return picked
                }
                if let singleIcon = actionDict["default_icon"] as? String,
                   let resolved = resolveRelativeIcon(singleIcon)
                {
                    return resolved
                }
            }
        }
        return nil
    }

    private static func extractPopupPath(manifest: [String: Any]) -> String? {
        for actionKey in ["action", "browser_action", "page_action"] {
            if let actionDict = manifest[actionKey] as? [String: Any],
               let popup = actionDict["default_popup"] as? String
            {
                let trimmed = popup.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    private static func extractSidePanelPath(manifest: [String: Any]) -> String? {
        if let sidePanelDict = manifest["side_panel"] as? [String: Any],
           let defaultPath = sidePanelDict["default_path"] as? String
        {
            let trimmed = defaultPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func extractOptionsPage(manifest: [String: Any]) -> String? {
        if let optionsUI = manifest["options_ui"] as? [String: Any],
           let page = optionsUI["page"] as? String
        {
            let trimmed = page.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let legacyPage = manifest["options_page"] as? String {
            let trimmed = legacyPage.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func extractContentScripts(manifest: [String: Any]) -> [ChromeExtensionContentScript] {
        guard let entries = manifest["content_scripts"] as? [[String: Any]] else {
            return []
        }
        var scripts: [ChromeExtensionContentScript] = []
        scripts.reserveCapacity(entries.count)
        for entry in entries {
            let matches = (entry["matches"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !matches.isEmpty else { continue }

            let excludeMatches = (entry["exclude_matches"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let js = (entry["js"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let css = (entry["css"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !js.isEmpty || !css.isEmpty else { continue }

            let runAtRaw = (entry["run_at"] as? String) ?? ChromeExtensionRunAt.documentIdle.rawValue
            let runAt = ChromeExtensionRunAt(rawValue: runAtRaw) ?? .documentIdle
            let allFrames = (entry["all_frames"] as? Bool) ?? false

            scripts.append(
                ChromeExtensionContentScript(
                    matches: matches,
                    excludeMatches: excludeMatches,
                    js: js,
                    css: css,
                    runAt: runAt,
                    allFrames: allFrames
                )
            )
        }
        return scripts
    }

    static func installCRXDataToManagedStorage(
        crxData: Data,
        expectedExtensionID: String?,
        sourceStoreURL: String?,
        storageRootURL: URL,
        preferredLocale: String?,
        preserveEnabledState: Bool,
        preservePinnedState: Bool = true
    ) throws -> ChromeExtensionRecord {
        if crxData.count > maxCRXDownloadBytes {
            throw ChromeExtensionError.packageTooLarge(crxData.count)
        }

        let header = try parseCRXHeader(crxData)
        let resolvedID: String
        if let expected = expectedExtensionID?.lowercased(), !expected.isEmpty {
            if let crxHeaderID = header.crxID, crxHeaderID != expected {
                throw ChromeExtensionError.extensionIDMismatch(expected: expected, actual: crxHeaderID)
            }
            resolvedID = expected
        } else if let crxHeaderID = header.crxID {
            resolvedID = crxHeaderID
        } else {
            throw ChromeExtensionError.invalidCRXPackage("CRX 標頭中缺少擴充功能 ID，請提供有效的 Chrome Web Store 網址或 ID。")
        }

        guard resolvedID.withCString({ prism_cef_is_valid_chrome_extension_id($0) }) else {
            throw ChromeExtensionError.invalidExtensionIDOrURL(resolvedID)
        }

        let zipRangeEnd = header.zipOffset + header.zipLength
        guard header.zipOffset >= 12, zipRangeEnd <= crxData.count, header.zipLength > 0 else {
            throw ChromeExtensionError.invalidCRXPackage("CRX ZIP 資料區間超出檔案範圍。")
        }
        let zipPayload = crxData.subdata(in: header.zipOffset..<zipRangeEnd)
        let extractedPublicKeyBase64 = extractCRXPublicKeyBase64(crxData)

        let fm = FileManager.default
        try fm.createDirectory(at: storageRootURL, withIntermediateDirectories: true)

        let stagingRoot = storageRootURL
            .appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let tempZipURL = stagingRoot.appendingPathComponent("\(resolvedID).zip")
        let stagingExtractDir = stagingRoot.appendingPathComponent("extracted", isDirectory: true)

        defer {
            try? fm.removeItem(at: stagingRoot)
        }

        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        try zipPayload.write(to: tempZipURL, options: .atomic)
        try unzipVerifiedArchive(zipURL: tempZipURL, destinationDir: stagingExtractDir)

        // Parse manifest inside staging directory first to validate before mutating or moving.
        let stagedRecord = try parseManifest(
            in: stagingExtractDir,
            extensionID: resolvedID,
            sourceStoreURL: sourceStoreURL ?? "https://chromewebstore.google.com/detail/\(resolvedID)",
            isUnpacked: false,
            isEnabled: preserveEnabledState,
            isPinnedToToolbar: preservePinnedState,
            preferredLocale: preferredLocale
        )

        // Inject the CRX3/CRX2 DER public key as `manifest.json` `"key"` when missing so
        // CEF 156 `--load-extension` preserves the exact official Chrome Web Store extension ID.
        if let publicKeyBase64 = extractedPublicKeyBase64 {
            try injectPublicKeyIntoManifestIfMissing(
                publicKeyBase64: publicKeyBase64,
                in: stagingExtractDir
            )
        }

        let safeVersionDir = sanitizeVersionDirectoryComponent(stagedRecord.version)
        let extensionRootDir = storageRootURL.appendingPathComponent(resolvedID, isDirectory: true)
        let finalVersionDir = extensionRootDir.appendingPathComponent(safeVersionDir, isDirectory: true)
        try fm.createDirectory(at: extensionRootDir, withIntermediateDirectories: true)

        if fm.fileExists(atPath: finalVersionDir.path) {
            try fm.removeItem(at: finalVersionDir)
        }
        try fm.moveItem(at: stagingExtractDir, to: finalVersionDir)

        // Re-parse from final installation directory so `installPath` and `iconPath` point to final paths.
        return try parseManifest(
            in: finalVersionDir,
            extensionID: resolvedID,
            sourceStoreURL: stagedRecord.sourceStoreURL,
            isUnpacked: false,
            isEnabled: preserveEnabledState,
            isPinnedToToolbar: preservePinnedState,
            preferredLocale: preferredLocale
        )
    }

    static func readCombinedAssetText(
        relativePaths: [String],
        extensionDir: String,
        separator: String
    ) -> String {
        guard !relativePaths.isEmpty else { return "" }
        let baseURL = URL(fileURLWithPath: extensionDir, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let basePrefix = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"

        var chunks: [String] = []
        var totalBytes = 0

        for rel in relativePaths {
            let trimmed = rel.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
            guard !stripped.isEmpty,
                  stripped.withCString({ prism_cef_zip_entry_path_is_safe($0) })
            else {
                continue
            }
            let fileURL = baseURL.appendingPathComponent(stripped)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            guard fileURL.path.hasPrefix(basePrefix),
                  let data = try? Data(contentsOf: fileURL),
                  totalBytes + data.count <= maxContentScriptPayloadBytes,
                  let text = String(data: data, encoding: .utf8),
                  !text.isEmpty
            else {
                continue
            }
            totalBytes += data.count
            chunks.append(text)
        }
        return chunks.joined(separator: separator)
    }
}

// MARK: - ChromeExtensionManager

/// Manages Chrome Web Store downloads, CRX3/CRX2 unpacking, unpacked extension loading,
/// persistent registry storage, and live CEF 156 + content-script bridge synchronization.
@MainActor
public final class ChromeExtensionManager: ObservableObject {
    public static let shared = ChromeExtensionManager()

    public static let chromeWebStoreURLString = "https://chromewebstore.google.com/"
    public static let chromeWebStoreURL = URL(string: "https://chromewebstore.google.com/")!

    @Published public private(set) var extensions: [ChromeExtensionRecord] = []
    @Published public private(set) var installState: ChromeExtensionInstallState = .idle
    @Published public private(set) var detectedStorePage: ChromeWebStorePageInfo?

    /// Optional hook called when the extensions list or enabled state changes.
    public var onExtensionsChanged: (([ChromeExtensionRecord]) -> Void)?

    public let storageDirectoryURL: URL
    private let registryFileURL: URL
    private let urlSession: URLSession
    private var preferredLocaleProvider: @Sendable () -> String?
    private let cwsCallbackRegistration = ChromeWebStoreCallbackRegistration()
    /// Managed extension IDs whose on-disk `manifest.json` was missing `"key"` at process launch.
    /// Even after `repairMissingManifestKeysIfNeeded()` writes `"key"` to disk, the running CEF
    /// process already loaded them under a hash-derived random ID and still needs one restart.
    private var missingKeyAtLaunchIDs: Set<String> = []
    private var repairedKeyPendingRestartIDs: Set<String> = []
    private var isRepairingManifestKeys = false
    private var hasScheduledLaunchKeyRepair = false

    public init(
        storageDirectoryURL: URL? = nil,
        urlSession: URLSession? = nil,
        preferredLocaleProvider: @escaping @Sendable () -> String? = { Locale.preferredLanguages.first }
    ) {
        let resolvedStorageDir: URL
        if let storageDirectoryURL {
            resolvedStorageDir = storageDirectoryURL.standardizedFileURL
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support", isDirectory: true)
            resolvedStorageDir = appSupport
                .appendingPathComponent("ProjectPrism", isDirectory: true)
                .appendingPathComponent("Extensions", isDirectory: true)
        }
        self.storageDirectoryURL = resolvedStorageDir
        self.registryFileURL = resolvedStorageDir.appendingPathComponent("registry.json")

        if let urlSession {
            self.urlSession = urlSession
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 120
            config.httpShouldSetCookies = false
            self.urlSession = URLSession(configuration: config)
        }
        self.preferredLocaleProvider = preferredLocaleProvider

        loadPersistedExtensions()
        syncWithCefBridge()
    }

    // MARK: - Static Parsing, Matching & Endpoint Builders

    /// Returns the Chromium version linked in `CefBridge` (e.g. `"156.0.8078.149"`).
    public nonisolated static func chromiumVersion() -> String {
        String(cString: prism_cef_chromium_version())
    }

    /// Validates a 32-character Chrome extension ID (`[a-p]{32}`).
    public nonisolated static func isValidExtensionID(_ extID: String) -> Bool {
        extID.withCString { prism_cef_is_valid_chrome_extension_id($0) }
    }

    /// Extracts a validated 32-character extension ID from either a raw ID or a Chrome Web Store URL.
    public nonisolated static func extractExtensionID(from input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lowered = trimmed.lowercased()
        if isValidExtensionID(lowered) {
            return lowered
        }

        var idBuf = [CChar](repeating: 0, count: 64)
        let parsed = trimmed.withCString { urlPtr in
            prism_cef_parse_chrome_web_store_url(urlPtr, &idBuf, idBuf.count)
        }
        guard parsed else { return nil }
        let extracted = idBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return isValidExtensionID(extracted) ? extracted : nil
    }

    /// Detects whether `url` points to a Chrome Web Store extension detail page.
    public nonisolated static func detectChromeWebStorePage(
        url: String,
        title: String? = nil
    ) -> ChromeWebStorePageInfo? {
        var idBuf = [CChar](repeating: 0, count: 64)
        let matched = url.withCString { urlPtr in
            prism_cef_parse_chrome_web_store_url(urlPtr, &idBuf, idBuf.count)
        }
        guard matched else { return nil }
        let extID = idBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        guard isValidExtensionID(extID) else { return nil }
        return ChromeWebStorePageInfo(extensionID: extID, pageURL: url, pageTitle: title)
    }

    /// Builds Google's official CRX2/CRX3 download endpoint URL for a validated extension ID.
    public nonisolated static func buildCRXDownloadURL(
        extensionID: String,
        chromiumVersion: String? = nil
    ) -> URL? {
        let normalizedID = extensionID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidExtensionID(normalizedID) else {
            return nil
        }
        let version = (chromiumVersion?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 } ?? Self.chromiumVersion()
        let allowedVersionChars = CharacterSet(charactersIn: "0123456789.")
        guard version.unicodeScalars.allSatisfy({ allowedVersionChars.contains($0) }) else {
            return nil
        }
        let urlString =
            "https://clients2.google.com/service/update2/crx"
            + "?response=redirect"
            + "&prodversion=\(version)"
            + "&acceptformat=crx2,crx3"
            + "&x=id%3D\(normalizedID)%26uc"
        return URL(string: urlString)
    }

    /// Evaluates a URL against a Chrome Extension match pattern (`<all_urls>`, `https://*.example.com/*`, etc.).
    public nonisolated static func urlMatchesPattern(_ url: String, pattern: String) -> Bool {
        url.withCString { urlPtr in
            pattern.withCString { patPtr in
                prism_cef_extension_url_matches_pattern(urlPtr, patPtr)
            }
        }
    }

    /// Extracts the Base64-encoded DER public key from a CRX3/CRX2 package suitable for
    /// Chromium's `manifest.json` `"key"` field.
    public nonisolated static func extractCRXPublicKeyBase64(from crxData: Data) -> String? {
        ChromeExtensionUnpackWorker.extractCRXPublicKeyBase64(crxData)
    }

    /// Returns `true` if `installPath` was passed to CEF 156's `--load-extension` switch
    /// when the current browser process started.
    public nonisolated static func isExtensionLoadedInRuntime(installPath: String) -> Bool {
        installPath.withCString { prism_cef_is_extension_loaded_in_runtime($0) }
    }

    /// Returns `true` when `<installPath>/manifest.json` already contains a non-empty `"key"` field.
    public nonisolated static func manifestHasKeyField(at installPath: String) -> Bool {
        ChromeExtensionUnpackWorker.manifestHasKeyField(at: installPath)
    }

    // MARK: - Chrome Web Store Page Observation

    /// Subscribes to `CefBridge` notifications so navigating to any Chrome Web Store detail page
    /// automatically updates `detectedStorePage` for toolbar one-click installation, and triggers
    /// a one-time background Range-header repair for any legacy managed extensions missing `"key"`.
    public func startObservingCefStoreCallbacks() {
        cwsCallbackRegistration.register { [weak self] extID, pageURL, pageTitle in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let info = ChromeWebStorePageInfo(
                    extensionID: extID,
                    pageURL: pageURL,
                    pageTitle: pageTitle
                )
                if self.detectedStorePage != info {
                    self.detectedStorePage = info
                    NotificationCenter.default.post(
                        name: .prismChromeWebStorePageDetected,
                        object: self,
                        userInfo: ["pageInfo": info]
                    )
                }
            }
        }

        if !hasScheduledLaunchKeyRepair {
            hasScheduledLaunchKeyRepair = true
            let hasMissingManagedKey = extensions.contains { record in
                !record.isUnpacked
                    && Self.isValidExtensionID(record.id)
                    && !Self.manifestHasKeyField(at: record.installPath)
            }
            if hasMissingManagedKey {
                Task { [weak self] in
                    guard let self else { return }
                    _ = await self.repairMissingManifestKeysIfNeeded()
                }
            }
        }
    }

    /// Unregisters the `CefBridge` Chrome Web Store detail page callback.
    public func stopObservingCefStoreCallbacks() {
        cwsCallbackRegistration.unregister()
    }

    /// Updates `detectedStorePage` from the currently active browser tab's URL and title.
    /// Clears `detectedStorePage` when navigating away from a store detail page.
    public func updateActivePage(url: String, title: String? = nil) {
        let info = Self.detectChromeWebStorePage(url: url, title: title)
        if detectedStorePage != info {
            detectedStorePage = info
            NotificationCenter.default.post(
                name: .prismChromeWebStorePageDetected,
                object: self,
                userInfo: info.map { ["pageInfo": $0] } ?? [:]
            )
        }
    }

    /// Clears any transient error state displayed in UI.
    public func clearInstallError() {
        if case .failed = installState {
            installState = .idle
        }
    }

    // MARK: - Queries

    /// Returns the installed extension with `id`, if present.
    public func extensionRecord(forID id: String) -> ChromeExtensionRecord? {
        let normalized = id.lowercased()
        return extensions.first(where: { $0.id == normalized })
    }

    /// Returns true if an extension with `id` is already installed.
    public func isInstalled(extensionID id: String) -> Bool {
        extensionRecord(forID: id) != nil
    }

    /// Ordered directory paths of all currently enabled extensions (for CEF `--load-extension`).
    public var enabledExtensionPaths: [String] {
        extensions.filter(\.isEnabled).map(\.installPath)
    }

    /// Enabled extensions pinned to the browser toolbar action strip.
    public var pinnedExtensions: [ChromeExtensionRecord] {
        extensions.filter { $0.isEnabled && $0.isPinnedToToolbar }
    }

    /// Honestly determines whether `record` needs a Prism browser restart for CEF 156's native
    /// `--load-extension` runtime to fully activate its background service worker, native popup
    /// `chrome-extension://` context, or official Chrome Web Store `"key"` identity.
    public func requiresRestartToActivate(_ record: ChromeExtensionRecord) -> Bool {
        guard record.isEnabled else { return false }
        if !record.isUnpacked {
            if !Self.manifestHasKeyField(at: record.installPath) {
                return true
            }
            if missingKeyAtLaunchIDs.contains(record.id)
                || repairedKeyPendingRestartIDs.contains(record.id)
            {
                return true
            }
        }
        if Self.isExtensionLoadedInRuntime(installPath: record.installPath) {
            return false
        }
        if record.hasBackgroundService || record.effectivePopupPath != nil {
            return true
        }
        return false
    }

    /// Alias for `requiresRestartToActivate(_:)`.
    public func extensionNeedsRestart(_ record: ChromeExtensionRecord) -> Bool {
        requiresRestartToActivate(record)
    }

    /// Repairs legacy managed extensions installed without `manifest.json["key"]` by fetching
    /// only the first 64 KiB CRX header (`Range: bytes=0-65535`, accepting HTTP `206` or `200`),
    /// cryptographically verifying `SHA-256(public_key)[0..<16] == record.id`, atomically writing
    /// `"key"` into `manifest.json`, and broadcasting `.prismExtensionsDidChange`.
    /// Returns the number of extensions repaired.
    @discardableResult
    public func repairMissingManifestKeysIfNeeded() async -> Int {
        guard !isRepairingManifestKeys else { return 0 }
        isRepairingManifestKeys = true
        defer { isRepairingManifestKeys = false }

        let targets = extensions.filter { record in
            !record.isUnpacked
                && Self.isValidExtensionID(record.id)
                && !Self.manifestHasKeyField(at: record.installPath)
        }
        guard !targets.isEmpty else { return 0 }

        let chromiumVer = Self.chromiumVersion()
        var repairedCount = 0

        for record in targets {
            guard let downloadURL = Self.buildCRXDownloadURL(
                extensionID: record.id,
                chromiumVersion: chromiumVer
            ) else {
                continue
            }

            var request = URLRequest(url: downloadURL)
            request.httpMethod = "GET"
            request.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chromiumVer) Safari/537.36",
                forHTTPHeaderField: "User-Agent"
            )
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")

            guard let prefixData = await downloadCRXHeaderPrefix(request: request, maxBytes: 65_536),
                  !prefixData.isEmpty
            else {
                continue
            }

            let expectedID = record.id
            let installPath = record.installPath
            let didWriteKey = await Task.detached(priority: .utility) { () -> Bool in
                guard let publicKeyBase64 = ChromeExtensionUnpackWorker.extractCRXPublicKeyBase64(prefixData),
                      ChromeExtensionUnpackWorker.extensionID(fromPublicKeyBase64: publicKeyBase64) == expectedID
                else {
                    return false
                }
                let dirURL = URL(fileURLWithPath: installPath, isDirectory: true)
                do {
                    try ChromeExtensionUnpackWorker.injectPublicKeyIntoManifestIfMissing(
                        publicKeyBase64: publicKeyBase64,
                        in: dirURL
                    )
                    return ChromeExtensionUnpackWorker.manifestHasKeyField(at: installPath)
                } catch {
                    return false
                }
            }.value

            if didWriteKey, extensions.contains(where: { $0.id == record.id }) {
                repairedKeyPendingRestartIDs.insert(record.id)
                repairedCount += 1
            }
        }

        if repairedCount > 0 {
            persistAndBroadcastChanges()
        }
        return repairedCount
    }

    private func downloadCRXHeaderPrefix(
        request: URLRequest,
        maxBytes: Int = 65_536
    ) async -> Data? {
        let taskBox = StreamingCRXDownloadTaskBox()
        let session = urlSession
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let prefixDelegate = StreamingCRXHeaderPrefixDelegate(
                    maxPrefixBytes: maxBytes,
                    continuation: continuation
                )
                let task = session.dataTask(with: request)
                task.delegate = prefixDelegate
                taskBox.store(task)
                task.resume()
            }
        } onCancel: {
            taskBox.cancel()
        }
    }

    // MARK: - Install From Chrome Web Store / CRX Data / Unpacked Folder

    /// Downloads a real `.crx` package from Google's official CRX update endpoint for the given
    /// Chrome Web Store URL or 32-character Extension ID using streaming chunks with ~128 KiB
    /// byte-progress reporting, validates CRX3/CRX2 header & ZIP entries (blocking Zip Slip /
    /// symlinks), injects the extracted CRX public key into `manifest.json` `"key"` when missing,
    /// unpacks into managed storage, and activates it immediately.
    @discardableResult
    public func installFromWebStore(
        input: String,
        sourceURL: String? = nil
    ) async throws -> ChromeExtensionRecord {
        guard let extID = Self.extractExtensionID(from: input) else {
            let error = ChromeExtensionError.invalidExtensionIDOrURL(input)
            installState = .failed(extensionID: nil, message: error.localizedDescription)
            throw error
        }

        let chromiumVer = Self.chromiumVersion()
        guard let downloadURL = Self.buildCRXDownloadURL(extensionID: extID, chromiumVersion: chromiumVer) else {
            let error = ChromeExtensionError.invalidExtensionIDOrURL(extID)
            installState = .failed(extensionID: extID, message: error.localizedDescription)
            throw error
        }

        installState = .downloading(extensionID: extID, receivedBytes: 0, expectedBytes: -1)
        syncChromeWebStoreInstalledStateToCef()

        var request = URLRequest(url: downloadURL)
        request.httpMethod = "GET"
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chromiumVer) Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("*/*", forHTTPHeaderField: "Accept")

        let data: Data
        do {
            data = try await downloadCRXStreaming(
                request: request,
                extensionID: extID
            )
        } catch let extError as ChromeExtensionError {
            installState = .failed(extensionID: extID, message: extError.localizedDescription)
            syncChromeWebStoreInstalledStateToCef()
            throw extError
        } catch {
            let wrapped = ChromeExtensionError.downloadFailed(
                statusCode: nil,
                detail: error.localizedDescription
            )
            installState = .failed(extensionID: extID, message: wrapped.localizedDescription)
            syncChromeWebStoreInstalledStateToCef()
            throw wrapped
        }

        guard !data.isEmpty else {
            let error = ChromeExtensionError.unavailableOnWebStore(extID)
            installState = .failed(extensionID: extID, message: error.localizedDescription)
            throw error
        }

        let resolvedStoreURL: String
        if let sourceURL, !sourceURL.isEmpty {
            resolvedStoreURL = sourceURL
        } else if input.lowercased().hasPrefix("http://") || input.lowercased().hasPrefix("https://") {
            resolvedStoreURL = input.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            resolvedStoreURL = "https://chromewebstore.google.com/detail/\(extID)"
        }

        return try await installFromCRXData(
            data,
            expectedExtensionID: extID,
            sourceStoreURL: resolvedStoreURL
        )
    }

    private func downloadCRXStreaming(
        request: URLRequest,
        extensionID: String
    ) async throws -> Data {
        let taskBox = StreamingCRXDownloadTaskBox()
        let session = urlSession
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let streamDelegate = StreamingCRXDownloadDelegate(
                    extensionID: extensionID,
                    maxBytes: ChromeExtensionUnpackWorker.maxCRXDownloadBytes,
                    progressStrideBytes: 128 * 1024,
                    continuation: continuation,
                    onProgress: { [weak self] received, expected in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if case .downloading(let activeID, let previousReceived, _) = self.installState,
                               activeID == extensionID,
                               received >= previousReceived
                            {
                                self.installState = .downloading(
                                    extensionID: extensionID,
                                    receivedBytes: received,
                                    expectedBytes: expected
                                )
                            }
                        }
                    }
                )
                let task = session.dataTask(with: request)
                task.delegate = streamDelegate
                taskBox.store(task)
                task.resume()
            }
        } onCancel: {
            taskBox.cancel()
        }
    }

    /// Parses, verifies (CRX2/CRX3 + Zip Slip guard), unpacks, and registers a raw `.crx` payload.
    @discardableResult
    public func installFromCRXData(
        _ crxData: Data,
        expectedExtensionID: String? = nil,
        sourceStoreURL: String? = nil
    ) async throws -> ChromeExtensionRecord {
        let normalizedExpectedID = expectedExtensionID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        installState = .extracting(extensionID: normalizedExpectedID ?? "")
        syncChromeWebStoreInstalledStateToCef()

        let preserveEnabled: Bool
        let preservePinned: Bool
        if let normalizedExpectedID, let existing = extensionRecord(forID: normalizedExpectedID) {
            preserveEnabled = existing.isEnabled
            preservePinned = existing.isPinnedToToolbar
        } else {
            preserveEnabled = true
            preservePinned = true
        }

        let storageRoot = storageDirectoryURL
        let preferredLocale = preferredLocaleProvider()

        do {
            let installed = try await Task.detached(priority: .userInitiated) {
                try ChromeExtensionUnpackWorker.installCRXDataToManagedStorage(
                    crxData: crxData,
                    expectedExtensionID: normalizedExpectedID,
                    sourceStoreURL: sourceStoreURL,
                    storageRootURL: storageRoot,
                    preferredLocale: preferredLocale,
                    preserveEnabledState: preserveEnabled,
                    preservePinnedState: preservePinned
                )
            }.value

            installState = .idle
            upsertRecord(installed)
            return installed
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            installState = .failed(extensionID: normalizedExpectedID, message: message)
            syncChromeWebStoreInstalledStateToCef()
            throw error
        }
    }

    /// Loads an unpacked local extension directory containing `manifest.json` directly in place.
    @discardableResult
    public func loadUnpacked(from directoryURL: URL) throws -> ChromeExtensionRecord {
        let standardized = directoryURL.standardizedFileURL
        let generatedID = ChromeExtensionUnpackWorker.generateDeterministicUnpackedID(for: standardized)
        let existing = extensionRecord(forID: generatedID)
        let preserveEnabled = existing?.isEnabled ?? true
        let preservePinned = existing?.isPinnedToToolbar ?? true

        do {
            let record = try ChromeExtensionUnpackWorker.parseManifest(
                in: standardized,
                extensionID: generatedID,
                sourceStoreURL: nil,
                isUnpacked: true,
                isEnabled: preserveEnabled,
                isPinnedToToolbar: preservePinned,
                preferredLocale: preferredLocaleProvider()
            )
            upsertRecord(record)
            installState = .idle
            return record
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            installState = .failed(extensionID: generatedID, message: message)
            throw error
        }
    }

    /// Re-reads `manifest.json` and refreshes content scripts for an already installed extension.
    @discardableResult
    public func reloadExtension(id: String) throws -> ChromeExtensionRecord {
        guard let existing = extensionRecord(forID: id) else {
            let err = ChromeExtensionError.extensionNotFound(id)
            installState = .failed(extensionID: id, message: err.localizedDescription)
            throw err
        }
        do {
            let reloaded = try ChromeExtensionUnpackWorker.parseManifest(
                in: URL(fileURLWithPath: existing.installPath, isDirectory: true),
                extensionID: existing.id,
                sourceStoreURL: existing.sourceStoreURL,
                isUnpacked: existing.isUnpacked,
                isEnabled: existing.isEnabled,
                isPinnedToToolbar: existing.isPinnedToToolbar,
                preferredLocale: preferredLocaleProvider()
            )
            upsertRecord(reloaded)
            installState = .idle
            return reloaded
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            installState = .failed(extensionID: existing.id, message: message)
            throw error
        }
    }

    /// Enables or disables an installed extension and updates `CefBridge` immediately.
    public func setEnabled(_ enabled: Bool, forID id: String) {
        guard let index = extensions.firstIndex(where: { $0.id == id.lowercased() }) else {
            return
        }
        guard extensions[index].isEnabled != enabled else { return }
        extensions[index].isEnabled = enabled
        persistAndBroadcastChanges()
    }

    /// Pins or unpins an installed extension on the browser toolbar action strip and persists the preference.
    public func setPinnedToToolbar(_ pinned: Bool, forID id: String) {
        guard let index = extensions.firstIndex(where: { $0.id == id.lowercased() }) else {
            return
        }
        guard extensions[index].isPinnedToToolbar != pinned else { return }
        extensions[index].isPinnedToToolbar = pinned
        persistAndBroadcastChanges()
    }

    /// Removes an extension from Prism. Managed Chrome Web Store packages are deleted from disk;
    /// unpacked developer folders are unregistered without deleting user source files.
    public func removeExtension(id: String) {
        let normalized = id.lowercased()
        guard let index = extensions.firstIndex(where: { $0.id == normalized }) else {
            return
        }
        let removed = extensions.remove(at: index)
        missingKeyAtLaunchIDs.remove(normalized)
        repairedKeyPendingRestartIDs.remove(normalized)

        if !removed.isUnpacked {
            let managedExtDir = storageDirectoryURL.appendingPathComponent(removed.id, isDirectory: true)
            let canonicalStorage = storageDirectoryURL.standardizedFileURL.resolvingSymlinksInPath()
            let canonicalTarget = managedExtDir.standardizedFileURL.resolvingSymlinksInPath()
            let storagePrefix = canonicalStorage.path.hasSuffix("/") ? canonicalStorage.path : canonicalStorage.path + "/"
            if canonicalTarget.path.hasPrefix(storagePrefix) {
                try? FileManager.default.removeItem(at: canonicalTarget)
            }
        }
        persistAndBroadcastChanges()
    }

    // MARK: - Live CEF & Immediate Content Script Injection Bridge

    /// Synchronizes all currently enabled extensions with `CefBridge`:
    /// 1. Registers directories for CEF 156 `--load-extension=<dir1,dir2,...>` on browser launch;
    /// 2. Compiles and pushes all active `content_scripts` rules for immediate, restart-free
    ///    injection on `OnLoadStart` (`document_start`) and `OnLoadEnd` (`document_end`/`document_idle`).
    public func syncWithCefBridge() {
        // 1. Sync `--load-extension` directory paths.
        let paths = enabledExtensionPaths
        if paths.isEmpty {
            _ = prism_cef_register_extension_paths(nil, 0)
        } else {
            let cStringPointers: [UnsafeMutablePointer<CChar>?] = paths.map { strdup($0) }
            defer {
                for ptr in cStringPointers {
                    if let ptr { free(ptr) }
                }
            }
            let constPointers: [UnsafePointer<CChar>?] = cStringPointers.map { ptr in
                ptr.map { UnsafePointer($0) }
            }
            constPointers.withUnsafeBufferPointer { buf in
                _ = prism_cef_register_extension_paths(buf.baseAddress, buf.count)
            }
        }

        // 2. Build and push immediate content script rules for all enabled extensions.
        struct AllocatedRuleStrings {
            let extID: UnsafeMutablePointer<CChar>
            let extName: UnsafeMutablePointer<CChar>
            let extVersion: UnsafeMutablePointer<CChar>
            let matches: UnsafeMutablePointer<CChar>
            let excludeMatches: UnsafeMutablePointer<CChar>?
            let css: UnsafeMutablePointer<CChar>?
            let js: UnsafeMutablePointer<CChar>?

            func freeAll() {
                free(extID)
                free(extName)
                free(extVersion)
                free(matches)
                if let excludeMatches { free(excludeMatches) }
                if let css { free(css) }
                if let js { free(js) }
            }
        }

        var allocations: [AllocatedRuleStrings] = []
        var cRules: [PrismCefExtensionContentScriptRule] = []

        for ext in extensions where ext.isEnabled {
            for script in ext.contentScripts {
                guard !script.matches.isEmpty else { continue }
                let combinedCSS = ChromeExtensionUnpackWorker.readCombinedAssetText(
                    relativePaths: script.css,
                    extensionDir: ext.installPath,
                    separator: "\n"
                )
                let combinedJS = ChromeExtensionUnpackWorker.readCombinedAssetText(
                    relativePaths: script.js,
                    extensionDir: ext.installPath,
                    separator: "\n;\n"
                )
                guard !combinedCSS.isEmpty || !combinedJS.isEmpty else { continue }

                guard let pID = strdup(ext.id),
                      let pName = strdup(ext.name),
                      let pVer = strdup(ext.version),
                      let pMatches = strdup(script.matches.joined(separator: "\n"))
                else {
                    continue
                }
                let pExclude: UnsafeMutablePointer<CChar>? = script.excludeMatches.isEmpty
                    ? nil
                    : strdup(script.excludeMatches.joined(separator: "\n"))
                let pCSS: UnsafeMutablePointer<CChar>? = combinedCSS.isEmpty ? nil : strdup(combinedCSS)
                let pJS: UnsafeMutablePointer<CChar>? = combinedJS.isEmpty ? nil : strdup(combinedJS)

                let alloc = AllocatedRuleStrings(
                    extID: pID,
                    extName: pName,
                    extVersion: pVer,
                    matches: pMatches,
                    excludeMatches: pExclude,
                    css: pCSS,
                    js: pJS
                )
                allocations.append(alloc)

                let runAt: PrismCefContentScriptRunAt
                switch script.runAt {
                case .documentStart:
                    runAt = .documentStart
                case .documentEnd:
                    runAt = .documentEnd
                case .documentIdle:
                    runAt = .documentIdle
                }

                cRules.append(
                    PrismCefExtensionContentScriptRule(
                        extension_id: UnsafePointer(pID),
                        extension_name: UnsafePointer(pName),
                        extension_version: UnsafePointer(pVer),
                        matches_newline_separated: UnsafePointer(pMatches),
                        exclude_matches_newline_separated: pExclude.map { UnsafePointer($0) },
                        css_utf8: pCSS.map { UnsafePointer($0) },
                        js_utf8: pJS.map { UnsafePointer($0) },
                        run_at: runAt,
                        enabled: true
                    )
                )
            }
        }

        defer {
            for alloc in allocations {
                alloc.freeAll()
            }
        }

        if cRules.isEmpty {
            prism_cef_clear_extension_content_scripts()
        } else {
            cRules.withUnsafeBufferPointer { buf in
                _ = prism_cef_set_extension_content_scripts(buf.baseAddress, buf.count)
            }
        }

        // 3. Synchronize installed / installing extension status JSON for Chrome Web Store pages.
        syncChromeWebStoreInstalledStateToCef()
    }

    /// Serializes Prism's live installed / installing extension states as compact JSON for
    /// Chrome Web Store page UI synchronization (`prism_cef_set_chrome_web_store_installed_extensions_json`).
    public func serializedInstalledExtensionsStateJSON() -> String {
        var payload: [String: [String: Any]] = [:]
        for ext in extensions {
            payload[ext.id.lowercased()] = [
                "installed": true,
                "enabled": ext.isEnabled,
                "requires_restart": requiresRestartToActivate(ext),
                "installing": false,
            ]
        }
        if installState.isBusy, let activeID = installState.activeExtensionID?.lowercased(), !activeID.isEmpty {
            var entry = payload[activeID] ?? [
                "installed": false,
                "enabled": false,
                "requires_restart": false,
            ]
            entry["installing"] = true
            payload[activeID] = entry
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return json
    }

    /// Pushes the latest installed/installing extension map into `CefBridge`.
    public func syncChromeWebStoreInstalledStateToCef() {
        let json = serializedInstalledExtensionsStateJSON()
        json.withCString { ptr in
            prism_cef_set_chrome_web_store_installed_extensions_json(ptr)
        }
    }

    /// Pushes the latest Chrome Web Store button/banner state into a specific browser host immediately
    /// without reloading the page.
    @discardableResult
    public func syncChromeWebStoreUI(on hostHandle: OpaquePointer) -> Bool {
        syncChromeWebStoreInstalledStateToCef()
        return prism_cef_host_sync_chrome_web_store_ui(hostHandle)
    }

    /// Immediately injects all matching enabled extension content scripts into an already-open tab
    /// (for zero-restart activation right after installing or toggling an extension).
    @discardableResult
    public func applyMatchingContentScripts(
        to hostHandle: OpaquePointer,
        pageURL: String
    ) -> Int {
        guard !pageURL.isEmpty else { return 0 }
        return pageURL.withCString { urlPtr in
            let startCount = prism_cef_host_apply_extension_content_scripts(hostHandle, urlPtr, .documentStart)
            let endCount = prism_cef_host_apply_extension_content_scripts(hostHandle, urlPtr, .documentEnd)
            let idleCount = prism_cef_host_apply_extension_content_scripts(hostHandle, urlPtr, .documentIdle)
            return startCount + endCount + idleCount
        }
    }

    // MARK: - Persistence

    private func upsertRecord(_ record: ChromeExtensionRecord) {
        if let idx = extensions.firstIndex(where: { $0.id == record.id }) {
            extensions[idx] = record
        } else {
            extensions.insert(record, at: 0)
        }
        persistAndBroadcastChanges()
    }

    private func persistAndBroadcastChanges() {
        savePersistedExtensions()
        syncWithCefBridge()
        onExtensionsChanged?(extensions)
        NotificationCenter.default.post(name: .prismExtensionsDidChange, object: self)
    }

    private func loadPersistedExtensions() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: registryFileURL.path),
              let data = try? Data(contentsOf: registryFileURL)
        else {
            extensions = []
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([ChromeExtensionRecord].self, from: data) else {
            extensions = []
            return
        }

        // Filter out entries whose backing `manifest.json` no longer exists on disk, and
        // non-destructively backfill newly introduced manifest metadata (e.g. `sidePanelPath`,
        // `hasBackgroundService`) for extensions persisted by earlier versions of Prism.
        var validRecords: [ChromeExtensionRecord] = []
        validRecords.reserveCapacity(decoded.count)
        var missingKeysAtLaunch = Set<String>()
        var didBackfillMetadata = false
        let preferredLocale = preferredLocaleProvider()
        for item in decoded {
            let installDirURL = URL(fileURLWithPath: item.installPath, isDirectory: true)
            let manifestPath = installDirURL.appendingPathComponent("manifest.json").path
            guard fm.fileExists(atPath: manifestPath) else { continue }

            var resolvedItem = item
            if let reparsed = try? ChromeExtensionUnpackWorker.parseManifest(
                in: installDirURL,
                extensionID: item.id,
                sourceStoreURL: item.sourceStoreURL,
                isUnpacked: item.isUnpacked,
                isEnabled: item.isEnabled,
                isPinnedToToolbar: item.isPinnedToToolbar,
                preferredLocale: preferredLocale
            ) {
                let needsUpdate =
                    resolvedItem.sidePanelPath != reparsed.sidePanelPath
                    || resolvedItem.popupPath != reparsed.popupPath
                    || resolvedItem.optionsPage != reparsed.optionsPage
                    || resolvedItem.hasBackgroundService != reparsed.hasBackgroundService
                if needsUpdate {
                    resolvedItem = ChromeExtensionRecord(
                        id: item.id,
                        name: item.name,
                        version: item.version,
                        description: item.description,
                        iconPath: item.iconPath ?? reparsed.iconPath,
                        installPath: item.installPath,
                        manifestVersion: reparsed.manifestVersion,
                        isEnabled: item.isEnabled,
                        contentScripts: reparsed.contentScripts.isEmpty ? item.contentScripts : reparsed.contentScripts,
                        popupPath: reparsed.popupPath,
                        sidePanelPath: reparsed.sidePanelPath,
                        optionsPage: reparsed.optionsPage,
                        permissions: reparsed.permissions.isEmpty ? item.permissions : reparsed.permissions,
                        sourceStoreURL: item.sourceStoreURL,
                        installedAt: item.installedAt,
                        isUnpacked: item.isUnpacked,
                        defaultLocale: reparsed.defaultLocale ?? item.defaultLocale,
                        isPinnedToToolbar: item.isPinnedToToolbar,
                        hasBackgroundService: reparsed.hasBackgroundService
                    )
                    didBackfillMetadata = true
                }
            }

            validRecords.append(resolvedItem)
            if !resolvedItem.isUnpacked && !Self.manifestHasKeyField(at: resolvedItem.installPath) {
                missingKeysAtLaunch.insert(resolvedItem.id)
            }
        }
        extensions = validRecords
        missingKeyAtLaunchIDs = missingKeysAtLaunch
        if didBackfillMetadata {
            savePersistedExtensions()
        }
    }

    private func savePersistedExtensions() {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: storageDirectoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(extensions)
            try data.write(to: registryFileURL, options: .atomic)
        } catch {
            // Non-fatal persistence failure; keep in-memory state intact.
        }
    }
}
