import PrismAppCore

// Pure native Swift 6 + AppKit entry point for Project Prism for macOS.
MainActor.assumeIsolated {
    PrismAppCoreEntry.runApplication()
}
