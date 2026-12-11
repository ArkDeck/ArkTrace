// swift-tools-version: 6.3
import PackageDescription

// Swift 6.0 language mode on the Swift 6.4 toolchain (Xcode 27.0). Strict memory safety is
// a per-target opt-in (SE-0458): enabled on every first-party target that owns
// POSIX/SQLite/process boundaries so unsafe pointer use is visible at the call
// site.
//
// Deprecated-declaration promotion deliberately lives in two other places
// instead of a `.treatWarning` here: the app target sets
// SWIFT_WARNINGS_AS_ERRORS_GROUPS = DeprecatedDeclaration, and CI fails the
// SwiftPM build on any warning at all. Xcode builds package dependencies with
// `-suppress-warnings`, which hard-conflicts with `-Werror <group>` from a
// package manifest and breaks the app build outright.
let firstPartySwiftSettings: [SwiftSetting] = [
    .strictMemorySafety()
]

let package = Package(
    name: "ArkTrace",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "ArkTraceCore", targets: ["ArkTraceCore"]),
        .library(name: "ArkTraceParser", targets: ["ArkTraceParser"]),
        .library(name: "ArkTraceStore", targets: ["ArkTraceStore"]),
        .library(name: "ArkTraceRuntime", targets: ["ArkTraceRuntime"]),
        .library(name: "ArkTraceAnalysis", targets: ["ArkTraceAnalysis"]),
        .library(name: "ArkTraceRendering", targets: ["ArkTraceRendering"]),
        .library(name: "ArkTraceAppSupport", targets: ["ArkTraceAppSupport"]),
        .library(name: "ArkTraceCapture", targets: ["ArkTraceCapture"]),
        .library(name: "ArkTraceCLI", targets: ["ArkTraceCLI"]),
        .executable(name: "arktrace", targets: ["arktrace"]),
    ],
    targets: [
        .target(name: "ArkTraceCore", path: "sources/ArkTraceCore", swiftSettings: firstPartySwiftSettings),
        .target(
            name: "ArkTraceParser",
            dependencies: ["ArkTraceCore"],
            path: "sources/ArkTraceParser",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceStore",
            dependencies: ["ArkTraceCore"],
            path: "sources/ArkTraceStore",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceRuntime",
            dependencies: ["ArkTraceCore", "ArkTraceParser", "ArkTraceStore"],
            path: "sources/ArkTraceRuntime",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceAnalysis",
            dependencies: ["ArkTraceCore"],
            path: "sources/ArkTraceAnalysis",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceRendering",
            dependencies: ["ArkTraceCore"],
            path: "sources/ArkTraceRendering",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceAppSupport",
            dependencies: [
                "ArkTraceCore", "ArkTraceParser", "ArkTraceRuntime",
                "ArkTraceAnalysis", "ArkTraceRendering",
            ],
            path: "sources/ArkTraceAppSupport",
            swiftSettings: firstPartySwiftSettings
        ),
        // Deliberately isolated from Core/Runtime/CLI. Device discovery and
        // capture are an explicit GUI capability; analysis products never
        // acquire an HDC dependency by transitivity.
        .target(
            name: "ArkTraceCapture",
            path: "sources/ArkTraceCapture",
            swiftSettings: firstPartySwiftSettings
        ),
        // C target: Swift settings (strict memory safety, warning groups) do
        // not apply. The shim stays deliberately tiny and reviewed by hand.
        .target(
            name: "ArkTraceSignalShim",
            path: "sources/ArkTraceSignalShim",
            publicHeadersPath: "include"
        ),
        .target(
            name: "ArkTraceCLI",
            dependencies: [
                "ArkTraceCore", "ArkTraceParser", "ArkTraceStore", "ArkTraceRuntime",
                "ArkTraceAnalysis", "ArkTraceSignalShim",
            ],
            path: "sources/ArkTraceCLI",
            swiftSettings: firstPartySwiftSettings
        ),
        // Test-only resource target. Keeping it outside the production CLI
        // dependency graph prevents SwiftPM's generated Bundle.module accessor
        // from embedding the build-machine path in the distributable binary.
        .target(
            name: "ArkTraceCLIResourceFixtures",
            path: "sources/ArkTraceCLIResourceFixtures",
            resources: [
                .copy("../../test/fixtures/traces/zlib.htrace"),
                .copy("../../LICENSE"),
                .copy("../../THIRD_PARTY_NOTICES.md"),
                .copy("../../third_party/trace-streamer/license-inventory.json"),
                .copy("../../third_party/trace-streamer/LICENSES"),
            ]
        ),
        .executableTarget(
            name: "arktrace",
            dependencies: ["ArkTraceCLI"],
            path: "sources/arktrace",
            swiftSettings: firstPartySwiftSettings
        ),
        .testTarget(name: "ArkTraceCoreTests", dependencies: ["ArkTraceCore"], path: "test/swift/ArkTraceCoreTests"),
        .testTarget(
            name: "ArkTraceParserTests", dependencies: ["ArkTraceCore", "ArkTraceParser"],
            path: "test/swift/ArkTraceParserTests"),
        .testTarget(
            name: "ArkTraceStoreTests",
            dependencies: ["ArkTraceStore", "ArkTraceCLI"],
            path: "test/swift/ArkTraceStoreTests"
        ),
        .testTarget(
            name: "ArkTraceAnalysisTests", dependencies: ["ArkTraceAnalysis"], path: "test/swift/ArkTraceAnalysisTests"),
        .testTarget(
            name: "ArkTraceRenderingTests",
            dependencies: ["ArkTraceRendering"],
            path: "test/swift/ArkTraceRenderingTests"
        ),
        .testTarget(
            name: "ArkTraceAppSupportTests",
            dependencies: [
                "ArkTraceAppSupport", "ArkTraceCore", "ArkTraceParser",
                "ArkTraceRuntime", "ArkTraceAnalysis", "ArkTraceRendering",
            ],
            path: "test/swift/ArkTraceAppSupportTests"
        ),
        .testTarget(
            name: "ArkTraceCaptureTests",
            dependencies: ["ArkTraceCapture"],
            path: "test/swift/ArkTraceCaptureTests"
        ),
        .testTarget(
            name: "ArkTraceCLITests",
            dependencies: [
                "ArkTraceCLI", "ArkTraceCore", "ArkTraceParser", "ArkTraceStore",
                "ArkTraceRuntime", "ArkTraceCLIResourceFixtures",
            ],
            path: "test/swift/ArkTraceCLITests",
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "ArkTraceIntegrationTests",
            dependencies: [
                "ArkTraceCore", "ArkTraceParser", "ArkTraceStore", "ArkTraceRuntime",
                "ArkTraceAnalysis", "ArkTraceRendering", "ArkTraceAppSupport",
            ],
            path: "test/swift/ArkTraceIntegrationTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
