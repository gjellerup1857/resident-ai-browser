// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let cefRoot = packageRoot.appendingPathComponent("ThirdParty/CEF")
let cefFrameworkPath = cefRoot.appendingPathComponent("Chromium Embedded Framework.framework").path
let cefReleaseFrameworkPath = cefRoot.appendingPathComponent("Release/Chromium Embedded Framework.framework").path
let cefHeaderPath = cefRoot.appendingPathComponent("include/cef_app.h").path
let cefWrapperLibPath = cefRoot.appendingPathComponent("build/libcef_dll_wrapper/libcef_dll_wrapper.a").path
let hasPrebuiltCef =
    (FileManager.default.fileExists(atPath: cefFrameworkPath)
        || FileManager.default.fileExists(atPath: cefReleaseFrameworkPath))
    && FileManager.default.fileExists(atPath: cefHeaderPath)
let hasCefWrapperLib = FileManager.default.fileExists(atPath: cefWrapperLibPath)
let enableLiveCef = hasPrebuiltCef && hasCefWrapperLib

var cefCSettings: [CSetting] = []
var cefCxxSettings: [CXXSetting] = []
var cefLinkerSettings: [LinkerSetting] = [
    .linkedFramework("AppKit"),
    .linkedFramework("Foundation"),
]

if enableLiveCef {
    cefCSettings.append(contentsOf: [
        .define("PRISM_HAS_CEF", to: "1"),
        .define("WRAPPING_CEF_SHARED", to: "1"),
        .define("CEF_USE_SANDBOX", to: "0"),
        .unsafeFlags(["-I", cefRoot.path]),
    ])
    cefCxxSettings.append(contentsOf: [
        .define("PRISM_HAS_CEF", to: "1"),
        .define("WRAPPING_CEF_SHARED", to: "1"),
        .define("CEF_USE_SANDBOX", to: "0"),
        .unsafeFlags(["-I", cefRoot.path]),
    ])
    // Link only libcef_dll_wrapper.a and system frameworks; Chromium Embedded Framework.framework
    // is loaded dynamically at runtime via CefScopedLibraryLoader (dlopen) so main app, helpers,
    // and `swift test` never crash in dyld on missing framework paths.
    cefLinkerSettings.append(contentsOf: [
        .unsafeFlags([cefWrapperLibPath]),
        .linkedFramework("Cocoa"),
        .linkedFramework("CoreFoundation"),
        .linkedFramework("QuartzCore"),
        .linkedFramework("IOKit"),
        .linkedFramework("Security"),
    ])
}

// CommandLineTools-only macOS environments ship Swift Testing in
// `/Library/Developer/CommandLineTools/Library/Developer/{Frameworks,usr/lib}`,
// which SwiftPM omits from `-F` and `@rpath` when Xcode.app is not installed.
let cltFrameworksDir = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
let cltUsrLibDir = "/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
let cltTestingFramework = "\(cltFrameworksDir)/Testing.framework"
let hasCltSwiftTesting = FileManager.default.fileExists(atPath: cltTestingFramework)

let testSwiftSettings: [SwiftSetting] = hasCltSwiftTesting
    ? [.unsafeFlags(["-F", cltFrameworksDir])]
    : []
// All testTargets link into a single SwiftPM test bundle; attach `-rpath` once to avoid duplicate `-rpath` linker warnings.
let testFrameworkSearchLinkerSettings: [LinkerSetting] = hasCltSwiftTesting
    ? [.unsafeFlags(["-F", cltFrameworksDir])]
    : []
let testBundleRpathLinkerSettings: [LinkerSetting] = hasCltSwiftTesting
    ? [.unsafeFlags(["-F", cltFrameworksDir, "-Xlinker", "-rpath", "-Xlinker", cltFrameworksDir, "-Xlinker", "-rpath", "-Xlinker", cltUsrLibDir])]
    : []

let package = Package(
    name: "PrismMacOS",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "PrismApp", targets: ["PrismApp"]),
        .library(name: "PrismCoreBindings", targets: ["PrismCoreBindings"]),
        .library(name: "PrismSecurity", targets: ["PrismSecurity"]),
        .library(name: "PrismCoreService", targets: ["PrismCoreService"]),
        .library(name: "CefBridge", targets: ["CefBridge"]),
        .library(name: "PrismAppCore", targets: ["PrismAppCore"]),
    ],
    targets: [
        .binaryTarget(
            name: "PrismCoreFFI",
            path: "Frameworks/PrismCore.xcframework"
        ),
        .target(
            name: "PrismCoreBindings",
            dependencies: ["PrismCoreFFI"],
            path: "Sources/PrismCoreBindings",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreServices"),
                .linkedLibrary("iconv"),
                .linkedLibrary("z"),
            ]
        ),
        .target(
            name: "CefBridge",
            path: "CefBridge",
            publicHeadersPath: "include",
            cSettings: cefCSettings,
            cxxSettings: cefCxxSettings,
            linkerSettings: cefLinkerSettings
        ),
        .target(
            name: "PrismSecurity",
            dependencies: [],
            path: "Sources/PrismSecurity",
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("LocalAuthentication"),
            ]
        ),
        .target(
            name: "PrismCoreService",
            dependencies: [
                "PrismCoreBindings",
                "PrismSecurity",
            ],
            path: "Sources/PrismCoreService"
        ),
        .target(
            name: "PrismAppCore",
            dependencies: [
                "PrismCoreService",
                "PrismSecurity",
                "PrismCoreBindings",
                "CefBridge",
            ],
            path: "Sources/PrismAppCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .executableTarget(
            name: "PrismApp",
            dependencies: [
                "PrismAppCore",
                "PrismCoreService",
                "PrismSecurity",
                "PrismCoreBindings",
                "CefBridge",
            ],
            path: "Sources/PrismApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .testTarget(
            name: "CefBridgeTests",
            dependencies: [
                "CefBridge",
                "PrismCoreService",
            ],
            path: "Tests/CefBridgeTests",
            swiftSettings: testSwiftSettings,
            linkerSettings: testFrameworkSearchLinkerSettings
        ),
        .testTarget(
            name: "PrismSecurityTests",
            dependencies: [
                "PrismSecurity",
                "PrismCoreService",
                "PrismCoreBindings",
            ],
            path: "Tests/PrismSecurityTests",
            swiftSettings: testSwiftSettings,
            linkerSettings: testBundleRpathLinkerSettings
        ),
        .testTarget(
            name: "PrismAppTests",
            dependencies: [
                "PrismAppCore",
                "PrismCoreService",
                "PrismSecurity",
                "CefBridge",
            ],
            path: "Tests/PrismAppTests",
            swiftSettings: testSwiftSettings,
            linkerSettings: testFrameworkSearchLinkerSettings
        ),
    ],
    cxxLanguageStandard: .cxx20
)
