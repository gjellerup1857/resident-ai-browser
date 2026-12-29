import Foundation

/// Discovers local Brave, Google Chrome, Arc, and Safari profiles under a macOS user home directory.
///
/// Security invariants:
/// - Scans ONLY bookmark, sidebar, history, and public favicon cache files (`Bookmarks`, `History`,
///   `Favicons`, `StorableSidebar.json`, `Bookmarks.plist`, `History.db`).
/// - NEVER inspects, opens, or surfaces `Login Data`, `Cookies`, `Web Data`, or browser credentials.
/// - Supports custom `homeDirectory` injection so tests execute in complete filesystem isolation.
public struct BrowserProfileDiscovery: Sendable {
    public let homeDirectory: URL

    /// Directory basenames inside Chromium user data folders that never hold user bookmark/history profiles.
    private static let ignoredChromiumSubdirectories: Set<String> = [
        "system profile",
        "guest profile",
        "crashpad",
        "shadercache",
        "grshadercache",
        "graphiteDawnCache".lowercased(),
        "component_crx_cache",
        "extensions_crx_cache",
        "widevinecdm",
        "safebrowsing",
        "safe browsing",
        "optimizationhints",
        "crowd deny",
        "pnacl",
        "snapshots",
        "bravewallet",
        "ondeviceheadsuggestmodel",
        "p3aconfig",
        "meipreload",
        "safetytips",
        "certificaterevocation",
        "filetypespolicies",
        "filetypepolicies",
        "pkimetadata",
        "gpupersistentcache",
        "nativemessaginghosts",
        "sslerrorassistant",
        "ssle",
        "hyphen-data",
        "zxcvbnData".lowercased(),
        "autofillstates",
        "first party sets",
        "origin_trials",
        "tpcd",
        "subresource filter",
        "trust token key commitments",
    ]

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectory = homeDirectory
    }

    /// Discovers all installed browser profiles for Brave, Chrome, Arc, and Safari in deterministic order.
    public func discoverProfiles() -> [DetectedBrowserProfile] {
        var results: [DetectedBrowserProfile] = []
        results.append(contentsOf: discoverBraveProfiles())
        results.append(contentsOf: discoverChromeProfiles())
        results.append(contentsOf: discoverArcProfiles())
        if let safariProfile = discoverSafariProfile() {
            results.append(safariProfile)
        }
        return results
    }

    // MARK: - Brave Browser

    private func discoverBraveProfiles() -> [DetectedBrowserProfile] {
        let braveRoot = homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("BraveSoftware", isDirectory: true)
            .appendingPathComponent("Brave-Browser", isDirectory: true)

        return discoverChromiumProfiles(
            under: braveRoot,
            browser: .brave,
            sharedSidebarPath: nil
        )
    }

    // MARK: - Google Chrome

    private func discoverChromeProfiles() -> [DetectedBrowserProfile] {
        let chromeRoot = homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Google", isDirectory: true)
            .appendingPathComponent("Chrome", isDirectory: true)

        return discoverChromiumProfiles(
            under: chromeRoot,
            browser: .chrome,
            sharedSidebarPath: nil
        )
    }

    // MARK: - Arc Browser

    private func discoverArcProfiles() -> [DetectedBrowserProfile] {
        let arcBase = homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Arc", isDirectory: true)

        let topLevelSidebar = arcBase.appendingPathComponent("StorableSidebar.json")
        let topLevelSidebarStatus = MigrationFileSecurity.probeReadAccess(at: topLevelSidebar)
        let resolvedTopLevelSidebar: URL? = (topLevelSidebarStatus == .notFound) ? nil : topLevelSidebar
        let topLevelSidebarDenied = (topLevelSidebarStatus == .permissionDenied)

        let userDataDir = arcBase.appendingPathComponent("User Data", isDirectory: true)
        var profiles = discoverChromiumProfiles(
            under: userDataDir,
            browser: .arc,
            sharedSidebarPath: resolvedTopLevelSidebar,
            sharedSidebarPermissionDenied: topLevelSidebarDenied
        )

        // If Arc has a StorableSidebar.json at the top level even without User Data profiles yet,
        // still expose a Default Arc profile so users can migrate Spaces / Pinned Tabs / Top Apps.
        if profiles.isEmpty, let sidebarURL = resolvedTopLevelSidebar {
            profiles.append(
                DetectedBrowserProfile(
                    id: "arc:Default",
                    browser: .arc,
                    profileName: "Default",
                    bookmarksPath: nil,
                    historyPath: nil,
                    sidebarPath: sidebarURL,
                    requiresFullDiskAccess: topLevelSidebarDenied
                )
            )
        }

        return profiles
    }

    // MARK: - Safari

    private func discoverSafariProfile() -> DetectedBrowserProfile? {
        let safariDir = homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Safari", isDirectory: true)

        let dirStatus = MigrationFileSecurity.probeReadAccess(at: safariDir)
        let bookmarksURL = safariDir.appendingPathComponent("Bookmarks.plist")
        let historyURL = safariDir.appendingPathComponent("History.db")

        switch dirStatus {
        case .notFound:
            return nil

        case .permissionDenied:
            // macOS TCC blocked directory listing of ~/Library/Safari; surface the profile gracefully
            // with `requiresFullDiskAccess = true` so the UI guides the user without crashing.
            return DetectedBrowserProfile(
                id: "safari:Default",
                browser: .safari,
                profileName: "Default",
                bookmarksPath: bookmarksURL,
                historyPath: historyURL,
                sidebarPath: nil,
                requiresFullDiskAccess: true
            )

        case .readable:
            let bookmarksStatus = MigrationFileSecurity.probeReadAccess(at: bookmarksURL)
            let historyStatus = MigrationFileSecurity.probeReadAccess(at: historyURL)

            let resolvedBookmarks: URL? = (bookmarksStatus == .notFound) ? nil : bookmarksURL
            let resolvedHistory: URL? = (historyStatus == .notFound) ? nil : historyURL

            guard resolvedBookmarks != nil || resolvedHistory != nil else {
                return nil
            }

            let needsFDA = (bookmarksStatus == .permissionDenied) || (historyStatus == .permissionDenied)
            return DetectedBrowserProfile(
                id: "safari:Default",
                browser: .safari,
                profileName: "Default",
                bookmarksPath: resolvedBookmarks,
                historyPath: resolvedHistory,
                sidebarPath: nil,
                requiresFullDiskAccess: needsFDA
            )
        }
    }

    // MARK: - Shared Chromium Profile Scanner

    private func discoverChromiumProfiles(
        under rootDirectory: URL,
        browser: MigrationBrowserKind,
        sharedSidebarPath: URL?,
        sharedSidebarPermissionDenied: Bool = false
    ) -> [DetectedBrowserProfile] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        // Sort deterministically with `Default` first, then lexicographical order.
        let sortedDirectories = entries
            .filter { url in
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { return false }
                return !Self.ignoredChromiumSubdirectories.contains(url.lastPathComponent.lowercased())
            }
            .sorted { lhs, rhs in
                let lName = lhs.lastPathComponent
                let rName = rhs.lastPathComponent
                if lName == "Default" && rName != "Default" { return true }
                if rName == "Default" && lName != "Default" { return false }
                return lName.localizedStandardCompare(rName) == .orderedAscending
            }

        var profiles: [DetectedBrowserProfile] = []
        var attachedSharedSidebar = false

        for profileDir in sortedDirectories {
            let profileName = profileDir.lastPathComponent
            let bookmarksCandidate = profileDir.appendingPathComponent("Bookmarks")
            let historyCandidate = profileDir.appendingPathComponent("History")
            let faviconsCandidate = profileDir.appendingPathComponent("Favicons")
            let profileLocalSidebar = profileDir.appendingPathComponent("StorableSidebar.json")

            let bookmarksStatus = MigrationFileSecurity.probeReadAccess(at: bookmarksCandidate)
            let historyStatus = MigrationFileSecurity.probeReadAccess(at: historyCandidate)
            let faviconsStatus = MigrationFileSecurity.probeReadAccess(at: faviconsCandidate)
            let localSidebarStatus = (browser == .arc)
                ? MigrationFileSecurity.probeReadAccess(at: profileLocalSidebar)
                : .notFound

            let bookmarksPath: URL? = (bookmarksStatus == .notFound) ? nil : bookmarksCandidate
            let historyPath: URL? = (historyStatus == .notFound) ? nil : historyCandidate
            // Only attach Favicons when readable; missing/unreadable favicon cache must never block bookmark import.
            let faviconsPath: URL? = (faviconsStatus == .readable) ? faviconsCandidate : nil

            var sidebarPath: URL?
            var sidebarDenied = false
            if browser == .arc {
                if localSidebarStatus != .notFound {
                    sidebarPath = profileLocalSidebar
                    sidebarDenied = (localSidebarStatus == .permissionDenied)
                } else if !attachedSharedSidebar, let sharedSidebarPath {
                    sidebarPath = sharedSidebarPath
                    sidebarDenied = sharedSidebarPermissionDenied
                    attachedSharedSidebar = true
                }
            }

            guard bookmarksPath != nil || historyPath != nil || sidebarPath != nil else {
                continue
            }

            let requiresFDA = (bookmarksStatus == .permissionDenied)
                || (historyStatus == .permissionDenied)
                || sidebarDenied

            profiles.append(
                DetectedBrowserProfile(
                    id: "\(browser.rawValue):\(profileName)",
                    browser: browser,
                    profileName: profileName,
                    bookmarksPath: bookmarksPath,
                    historyPath: historyPath,
                    sidebarPath: sidebarPath,
                    requiresFullDiskAccess: requiresFDA,
                    faviconsPath: faviconsPath
                )
            )
        }

        return profiles
    }
}
