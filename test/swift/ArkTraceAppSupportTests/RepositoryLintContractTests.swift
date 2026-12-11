import Foundation
import XCTest

/// Runs the repository-wide `xcrun swift-format` strict lint and static
/// architecture/boundary verifier inside the SwiftPM test suite so every Swift
/// or manifest edit exercises both gates on the pinned Xcode toolchain.
final class RepositoryLintContractTests: XCTestCase {
    private static let repositoryRoot = URL(filePath: #filePath)
        .deletingLastPathComponent()  // RepositoryLintContractTests.swift
        .deletingLastPathComponent()  // ArkTraceAppSupportTests
        .deletingLastPathComponent()  // swift
        .deletingLastPathComponent()  // test

    private func runScript(executable: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = Self.repositoryRoot
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        try process.run()
        let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(
            process.terminationStatus,
            0,
            "\(([executable] + arguments).joined(separator: " ")) failed:\n\(output)"
        )
    }

    func testSwiftFormatStrictLintPassesAcrossRepository() throws {
        try runScript(
            executable: "/bin/sh",
            arguments: ["hack/lint_swift_format.sh"]
        )
    }

    func testStaticArchitectureAndBoundaryLintPasses() throws {
        try runScript(
            executable: "/usr/bin/env",
            arguments: ["python3", "hack/verify_architecture_lint.py"]
        )
    }
}
