import ArkTraceCore
import Foundation
import XCTest

@testable import ArkTraceAppSupport

/// Executable product composition and local-first distribution contracts.
final class ProductCompositionBoundaryTests: XCTestCase {
    func testDistributionConstantsPinLocalFirstMacOSBaseline() {
        XCTAssertEqual(ArkTraceAppDistribution.minimumSystemVersion, "26.0")
        XCTAssertTrue(ArkTraceAppDistribution.appleSiliconOnly)
        XCTAssertFalse(
            ArkTraceAppDistribution.permitsNetworkUpload,
            "Trace parsing, analysis, and viewing must remain strictly local-first"
        )
    }

    func testBundledParserLocationRejectsTraversalAndEmptyComponents() {
        let invalidPaths = [
            "",
            "/Contents/Helpers/trace_streamer",
            "../trace_streamer",
            "Contents/../Helpers/trace_streamer",
            "./trace_streamer",
            "Contents//trace_streamer",
        ]
        for candidate in invalidPaths {
            XCTAssertThrowsError(
                try TraceBundledParserLocation(
                    executableRelativePath: candidate,
                    manifestRelativePath: "Contents/Resources/TraceStreamer/manifest.json"
                ),
                "Parser relative path '\(candidate)' must be rejected"
            )
        }
    }

    func testProductConfigurationRejectsUnsafeStorageRootsAndOverlappingBackups() throws {
        let parserLocation = try TraceBundledParserLocation(
            executableRelativePath: "Contents/Helpers/trace_streamer",
            manifestRelativePath: "Contents/Resources/TraceStreamer/manifest.json"
        )
        let home = FileManager.default.homeDirectoryForCurrentUser

        XCTAssertThrowsError(
            try TraceProductConfiguration(
                bundleURL: URL(filePath: "/Applications/Consumer.app"),
                cacheDirectory: URL(filePath: "/traces"),
                stagingDirectory: URL(filePath: "/staging"),
                recentDocumentsKey: "consumer.recents",
                signpostSubsystem: "com.example.consumer",
                bundledParser: parserLocation
            ),
            "Filesystem root parent must be rejected"
        )

        XCTAssertThrowsError(
            try TraceProductConfiguration(
                bundleURL: URL(filePath: "/Applications/Consumer.app"),
                cacheDirectory: home.appending(path: "traces"),
                stagingDirectory: home.appending(path: "staging"),
                recentDocumentsKey: "consumer.recents",
                signpostSubsystem: "com.example.consumer",
                bundledParser: parserLocation
            ),
            "User home directory parent must be rejected"
        )

        let overlappingBackup = try TraceProductViewStateBackupConfiguration(
            backupDirectory: URL(filePath: "/tmp/arktrace-consumer/traces/backups")
        )
        XCTAssertThrowsError(
            try TraceProductConfiguration(
                bundleURL: URL(filePath: "/Applications/Consumer.app"),
                cacheDirectory: URL(filePath: "/tmp/arktrace-consumer/traces"),
                stagingDirectory: URL(filePath: "/tmp/arktrace-consumer/staging"),
                recentDocumentsKey: "consumer.recents",
                signpostSubsystem: "com.example.consumer",
                bundledParser: parserLocation,
                viewStateBackup: overlappingBackup
            ),
            "Backup directory overlapping cache/staging storage must be rejected"
        )
    }
}
