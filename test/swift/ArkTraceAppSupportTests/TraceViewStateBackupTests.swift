import ArkTraceCore
import ArkTraceRendering
import ArkTraceRuntime
import Foundation
import XCTest

@testable import ArkTraceAppSupport

final class TraceViewStateBackupTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let root = URL(filePath: "/private/tmp")
            .appending(path: "arktrace-pure-swift-backup-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeStore(cacheRoot: URL) throws -> TraceViewStateStore {
        let traceSHA = String(repeating: "a", count: 64)
        let parserKey = String(repeating: "b", count: 64)
        let store = try XCTUnwrap(
            TraceViewStateStore(cacheDirectory: cacheRoot, traceSHA256: traceSHA, parserKey: parserKey)
        )
        try FileManager.default.createDirectory(
            at: store.entryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return store
    }

    func testStandaloneProfileIncludesDisjointBackupDirectory() throws {
        let bundle = URL(filePath: "/Applications/ArkTrace.app")
        let configuration = TraceProductConfiguration.arkTrace(bundleURL: bundle)
        let backup = try XCTUnwrap(configuration.viewStateBackup)
        XCTAssertEqual(backup.backupDirectory.lastPathComponent, "view-state-backups")
        XCTAssertTrue(
            TraceProductViewStateBackupConfiguration.disjoint(
                configuration.cacheDirectory, backup.backupDirectory
            )
        )
        XCTAssertTrue(
            TraceProductViewStateBackupConfiguration.disjoint(
                configuration.stagingDirectory, backup.backupDirectory
            )
        )
    }

    func testBackupMissingBackedUpAlreadyBackedUpAndSurvivesCacheEviction() async throws {
        let root = try temporaryRoot()
        let cacheRoot = root.appending(path: "traces", directoryHint: .isDirectory)
        let backupRoot = root.appending(path: "backups", directoryHint: .isDirectory)
        let store = try makeStore(cacheRoot: cacheRoot)
        let access = TraceViewStateAccess(store: store, backupDirectory: backupRoot)
        XCTAssertTrue(access.canBackup)

        let missing = try await access.backupSnapshot()
        XCTAssertEqual(missing.status, .missing)
        XCTAssertNil(missing.receipt)
        XCTAssertNil(missing.directory)

        let annotations = TimelineAnnotations(
            flags: [TimelineFlag(id: 1, timestampNs: 42, label: "frame drop", colorIndex: 2)],
            marks: [
                TimelineMark(
                    id: 2,
                    range: try TraceTimeRange.query(startNs: 10, endNs: 80),
                    label: "window", colorIndex: 1, isPersistent: true
                ),
                TimelineMark(
                    id: 3,
                    range: try TraceTimeRange.query(startNs: 100, endNs: 200),
                    label: "transient", colorIndex: 0, isPersistent: false
                ),
            ]
        )
        let favorites = [TimelineTrackID(rawValue: "cpu:0"), TimelineTrackID(rawValue: "thread-state:7")]
        try await access.save(.init(annotations: annotations, favoriteTrackIDs: favorites))

        let first = try await access.backupSnapshot()
        XCTAssertEqual(first.status, .backedUp)
        let receipt = try XCTUnwrap(first.receipt)
        let directory = try XCTUnwrap(first.directory)
        XCTAssertEqual(receipt.flagCount, 1)
        XCTAssertEqual(receipt.persistentMarkCount, 1)
        XCTAssertEqual(receipt.favoriteTrackCount, 2)
        XCTAssertEqual(receipt.backupIdentifier.count, 64)
        XCTAssertEqual(receipt.documentSHA256.count, 64)
        XCTAssertGreaterThan(receipt.documentByteCount, 0)
        XCTAssertEqual(directory.lastPathComponent, receipt.backupIdentifier)
        XCTAssertEqual(directory.deletingLastPathComponent().lastPathComponent, "rollback")

        let second = try await access.backupSnapshot()
        XCTAssertEqual(second.status, .alreadyBackedUp)
        XCTAssertEqual(second.receipt, receipt)
        XCTAssertEqual(second.directory, directory)

        // Evicting the trace cache entry must not affect the separate backup bundle.
        try FileManager.default.removeItem(at: store.entryURL)
        let backupDocument = try Data(contentsOf: directory.appending(path: TraceViewStateStore.fileName))
        let backupReceipt = try Data(contentsOf: directory.appending(path: TraceViewStateStore.receiptFileName))
        XCTAssertEqual(UInt64(backupDocument.count), receipt.documentByteCount)
        XCTAssertFalse(backupReceipt.isEmpty)
        let documentText = try XCTUnwrap(String(data: backupDocument, encoding: .utf8))
        XCTAssertFalse(documentText.contains("/private/tmp"))
        XCTAssertFalse(documentText.contains("transient"))
    }

    func testBackupPreservesCorruptForeignOrSymlinkedSidecarWithoutOverwriting() async throws {
        let root = try temporaryRoot()
        let cacheRoot = root.appending(path: "traces", directoryHint: .isDirectory)
        let backupRoot = root.appending(path: "backups", directoryHint: .isDirectory)
        let store = try makeStore(cacheRoot: cacheRoot)
        let access = TraceViewStateAccess(store: store, backupDirectory: backupRoot)
        let sidecarURL = store.entryURL.appending(path: TraceViewStateStore.fileName)

        let corruptBytes = Data("{not valid json".utf8)
        try corruptBytes.write(to: sidecarURL)
        let corruptResult = try await access.backupSnapshot()
        XCTAssertEqual(corruptResult.status, .preserved)
        XCTAssertNil(corruptResult.receipt)
        XCTAssertEqual(try Data(contentsOf: sidecarURL), corruptBytes)

        let foreign = TraceViewStateSidecar(
            formatVersion: TraceViewStateSidecar.currentFormatVersion,
            traceSHA256: String(repeating: "f", count: 64),
            flags: [TimelineFlag(id: 1, timestampNs: 1, label: "foreign", colorIndex: 0)],
            marks: [],
            favoriteTrackIDs: nil
        )
        let foreignBytes = try JSONEncoder().encode(foreign)
        try foreignBytes.write(to: sidecarURL)
        let foreignResult = try await access.backupSnapshot()
        XCTAssertEqual(foreignResult.status, .preserved)
        XCTAssertEqual(try Data(contentsOf: sidecarURL), foreignBytes)

        try FileManager.default.removeItem(at: sidecarURL)
        let target = root.appending(path: "outside.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: sidecarURL, withDestinationURL: target)
        let symlinkResult = try await access.backupSnapshot()
        XCTAssertEqual(symlinkResult.status, .preserved)
    }

    func testStartupPreparationCreatesPrivateRootsAndPreflightsBundledParser() async throws {
        let root = try temporaryRoot()
        let bundle = root.appending(path: "ArkTrace.app", directoryHint: .isDirectory)
        let helper = bundle.appending(path: "Contents/Helpers/trace_streamer")
        let manifest = bundle.appending(path: "Contents/Resources/TraceStreamer/manifest.json")
        try FileManager.default.createDirectory(
            at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("parser fixture".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: helper.path)
        try Data("{}".utf8).write(to: manifest)

        let storage = root.appending(path: "storage", directoryHint: .isDirectory)
        let backup = root.appending(path: "backups", directoryHint: .isDirectory)
        let configuration = try TraceProductConfiguration(
            bundleURL: bundle,
            cacheDirectory: storage.appending(path: "traces", directoryHint: .isDirectory),
            stagingDirectory: storage.appending(path: "staging", directoryHint: .isDirectory),
            recentDocumentsKey: "ArkTrace.StartupTest.Recent",
            signpostSubsystem: "dev.arktrace.startup.tests",
            bundledParser: .arkTrace,
            viewStateBackup: try TraceProductViewStateBackupConfiguration(backupDirectory: backup)
        )

        try await configuration.prepareForProductStartup()
        for dir in [configuration.cacheDirectory, configuration.stagingDirectory, backup] {
            let attributes = try FileManager.default.attributesOfItem(atPath: dir.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        }

        // Non-private existing permissions must fail closed without repairing them.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: backup.path)
        do {
            try await configuration.prepareForProductStartup()
            XCTFail("expected non-private directory to be rejected")
        } catch let error as ArkTraceError {
            XCTAssertEqual(error.code, .traceCacheCorrupt)
            XCTAssertEqual(error.stage, .preparing)
        }
        let after = try FileManager.default.attributesOfItem(atPath: backup.path)
        XCTAssertEqual((after[.posixPermissions] as? NSNumber)?.intValue, 0o755)
    }

    func testStartupPreparationRejectsMissingParserBeforeCreatingDirectories() async throws {
        let root = try temporaryRoot()
        let bundle = root.appending(path: "MissingParser.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let storage = root.appending(path: "storage", directoryHint: .isDirectory)
        let configuration = try TraceProductConfiguration(
            bundleURL: bundle,
            cacheDirectory: storage.appending(path: "traces", directoryHint: .isDirectory),
            stagingDirectory: storage.appending(path: "staging", directoryHint: .isDirectory),
            recentDocumentsKey: "ArkTrace.StartupTest.Recent",
            signpostSubsystem: "dev.arktrace.startup.tests",
            bundledParser: .arkTrace
        )

        do {
            try await configuration.prepareForProductStartup()
            XCTFail("expected missing bundled parser to fail startup preflight")
        } catch let error as ArkTraceError {
            XCTAssertEqual(error.code, .traceStreamerUnavailable)
            XCTAssertEqual(error.stage, .preparing)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: configuration.cacheDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: configuration.stagingDirectory.path))
    }

    func testPrivateDirectoryCreationTraversesSearchOnlyAncestors() throws {
        let root = try temporaryRoot()
        let ancestor = root.appending(path: "search-only", directoryHint: .isDirectory)
        let admittedParent = ancestor.appending(path: "owned", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: admittedParent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o100], ofItemAtPath: ancestor.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ancestor.path) }

        let target = admittedParent.appending(path: "product/staging", directoryHint: .isDirectory)
        try TraceProductPrivateStorage.preparePrivateDirectory(target)
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber,
            NSNumber(value: 0o700)
        )
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: ancestor.path)[.posixPermissions] as? NSNumber,
            NSNumber(value: 0o100)
        )
    }
}
