import Foundation
import PrismCoreService

/// ViewModel backing the SwiftUI `ShieldsPopoverView` presented inside an AppKit `NSPopover`.
/// Persists per-origin `ShieldMode` changes directly into Rust `PrismEngine` (SQLite)
/// and notifies the owning window/tab immediately.
@MainActor
public final class ShieldsPopoverViewModel: ObservableObject {
    @Published public private(set) var origin: String
    @Published public private(set) var blockedCount: Int
    @Published public var mode: ShieldMode

    private let coreService: PrismCoreService
    public var onModeChanged: ((String, ShieldMode) -> Void)?

    public init(
        origin: String,
        blockedCount: Int,
        coreService: PrismCoreService,
        onModeChanged: ((String, ShieldMode) -> Void)? = nil
    ) {
        let canonicalOrigin = AddressBarInputResolver.origin(for: origin) == "about:blank" && origin.contains("://")
            ? origin
            : (origin.hasPrefix("http://") || origin.hasPrefix("https://")
                ? AddressBarInputResolver.origin(for: origin)
                : origin)
        self.origin = canonicalOrigin
        self.blockedCount = max(0, blockedCount)
        self.coreService = coreService
        self.mode = coreService.getShieldMode(origin: canonicalOrigin)
        self.onModeChanged = onModeChanged
    }

    public func updateContext(origin: String, blockedCount: Int) {
        let normalized = (origin.hasPrefix("http://") || origin.hasPrefix("https://"))
            ? AddressBarInputResolver.origin(for: origin)
            : origin
        self.origin = normalized
        self.blockedCount = max(0, blockedCount)
        self.mode = coreService.getShieldMode(origin: normalized)
    }

    public func updateBlockedCount(_ count: Int) {
        self.blockedCount = max(0, count)
    }

    /// Applies and persists the new per-origin `ShieldMode` into SQLite via Rust `PrismEngine`.
    public func selectMode(_ newMode: ShieldMode) {
        coreService.setShieldMode(origin: origin, mode: newMode)
        mode = coreService.getShieldMode(origin: origin)
        onModeChanged?(origin, mode)
    }

    /// Reloads the authoritative persisted mode from Rust `PrismEngine`.
    public func refresh() {
        mode = coreService.getShieldMode(origin: origin)
    }
}
