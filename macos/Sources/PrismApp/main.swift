import CefBridge
import Darwin
import PrismAppCore

// Early CEF subprocess gate: if launched as a Chromium Helper process (--type=...),
// run CefExecuteProcess via CefScopedLibraryLoader::LoadInHelper() and exit immediately
// before instantiating NSApplication or opening any browser window.
let subprocessExitCode = prism_cef_execute_subprocess_if_needed(
    CommandLine.argc,
    CommandLine.unsafeArgv
)
if subprocessExitCode >= 0 {
    Darwin.exit(subprocessExitCode)
}

// Pure native Swift 6 + AppKit entry point for Project Prism for macOS.
// Install PrismCefApplication (conforming to CefAppProtocol) prior to NSApplication.shared.
MainActor.assumeIsolated {
    prism_cef_install_nsapplication()
    PrismAppCoreEntry.runApplication()
}
