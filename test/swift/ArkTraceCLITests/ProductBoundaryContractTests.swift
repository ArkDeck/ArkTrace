import ArkTraceCore
import Foundation
import XCTest

@testable import ArkTraceCLI

/// Executable product-boundary contracts replacing prose-only CLI, budget,
/// tool-selection, and error-surface rules.
final class ProductBoundaryContractTests: XCTestCase {
    private let parser = CLIArgumentParser()

    func testCLIRefusesForbiddenCommandsAndHostOnlyBoundaries() {
        let forbiddenCommands = [
            "sql",
            "raw-sql",
            "exec",
            "capture",
            "hdc",
            "devices",
            "cache",
            "purge",
            "clear-cache",
            "upload",
            "deploy",
            "flash",
        ]
        for command in forbiddenCommands {
            XCTAssertThrowsError(
                try parser.parse([command]),
                "CLI must never expose forbidden command '\(command)'"
            )
        }
    }

    func testDeveloperParserOverrideRejectsRelativeOrPathResolvedBinary() {
        for rejected in ["trace_streamer", "./trace_streamer", "../bin/trace_streamer", "bin/trace_streamer"] {
            XCTAssertThrowsError(
                try parser.parse(["--trace-streamer", rejected, "doctor"]),
                "Parser override '\(rejected)' must require an explicit absolute path"
            )
        }
        XCTAssertNoThrow(
            try parser.parse(["--trace-streamer", "/opt/tools/trace_streamer", "doctor"])
        )
    }

    func testDefaultBudgetsAndUnboundedRawQueryRejection() {
        XCTAssertEqual(CLILimits.defaultMaxRows, 10_000)
        XCTAssertEqual(CLILimits.defaultMaxEvents, 10_000)
        XCTAssertEqual(CLILimits.defaultMaxOutputBytes, 8 * 1_024 * 1_024)

        XCTAssertThrowsError(
            try parser.parse(["query", "/tmp/sample.htrace", "--kind", "cpu-slices"]),
            "Raw event query without explicit bounded time range must be rejected"
        )
    }

    func testErrorCatalogEnforcesClosedCodesAndNonRetryablePermanentFailures() {
        XCTAssertEqual(ArkTraceError.Code.allCases.count, 17)
        let permanentCodes: [ArkTraceError.Code] = [
            .invalidArgument,
            .traceFileNotFound,
            .traceFileUnreadable,
            .traceFormatUnsupported,
            .traceStreamerIdentityMismatch,
            .traceSchemaUnsupported,
            .traceDatabaseInvalid,
            .queryFailed,
            .analysisUnsupported,
            .internalError,
        ]
        for code in permanentCodes {
            let policy = ArkTraceError.publicContractPolicy(for: code)
            XCTAssertEqual(
                policy.retryability,
                .fixed(false),
                "\(code.rawValue) must remain non-retryable by default"
            )
        }
    }
}
