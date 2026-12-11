import ArkTraceCore
import ArkTraceRendering
import ArkTraceRuntime
import CryptoKit
import Darwin
import Foundation

/// Per-trace view state persisted beside the cached Ready database: the user's
/// timeline annotations and which lanes they pinned.
///
/// The sidecar carries the trace's **content hash and nothing else** that could
/// identify where the trace came from — no absolute path, no file name, no
/// bookmark (AT-APP-001). Reopening the same bytes finds the same annotations
/// wherever that file now lives.
struct TraceViewStateSidecar: Codable, Hashable, Sendable {
    /// Bumped only on an incompatible layout change. An unreadable or
    /// unrecognised sidecar is treated as "no annotations", never as an error:
    /// bookmarks are convenience, and failing a trace open over them would be
    /// out of proportion.
    static let currentFormatVersion = 1

    let formatVersion: Int
    let traceSHA256: String
    let flags: [TimelineFlag]
    let marks: [TimelineMark]
    /// Pinned lanes, in the order the user arranged them. Optional so a
    /// sidecar written before favourites existed still decodes.
    let favoriteTrackIDs: [String]?
}

/// Reads, writes, and backs up the view-state sidecar for one cache entry.
///
/// The file lives **inside the entry directory**, next to `database.sqlite`,
/// rather than at the trace level. The cache evicts whole entry directories and
/// only `rmdir`s the trace directory above them, so a trace-level file would
/// survive eviction as an orphan the inventory never counts. Entry-level means
/// annotations are removed exactly when the entry they belong to is.
struct TraceViewStateStore: Sendable {
    static let fileName = "view-state.json"
    static let receiptFileName = "receipt.json"
    static let maximumSidecarBytes = 4 * 1024 * 1024
    static let maximumReceiptBytes = 1024
    static let maximumItems = 4096

    let entryURL: URL
    let traceSHA256: String
    let parserKey: String

    /// Nil when the session has no cache entry (an in-memory or uncached open),
    /// in which case annotations simply stay session-scoped.
    init?(cacheDirectory: URL, metadata: TraceCacheMetadata?) {
        guard let metadata else { return nil }
        self.init(
            cacheDirectory: cacheDirectory,
            traceSHA256: metadata.cacheKey.traceSHA256,
            parserKey: metadata.cacheKey.parserKey
        )
    }

    /// Identity comes from a validated opening result. This initializer only
    /// composes the sidecar location; it grants no Ready authority.
    init?(cacheDirectory: URL, traceSHA256: String, parserKey: String) {
        guard ArkTraceIdentityGrammar.isSHA256(traceSHA256),
            ArkTraceIdentityGrammar.isSHA256(parserKey)
        else { return nil }
        self.traceSHA256 = traceSHA256
        self.parserKey = parserKey
        entryURL =
            cacheDirectory
            .appending(path: traceSHA256, directoryHint: .isDirectory)
            .appending(path: parserKey, directoryHint: .isDirectory)
    }

    private var fileURL: URL { entryURL.appending(path: Self.fileName) }

    /// What one trace's persisted view state restores to.
    struct Restored: Equatable, Sendable {
        var annotations = TimelineAnnotations()
        var favoriteTrackIDs: [TimelineTrackID] = []

        var isEmpty: Bool { annotations.isEmpty && favoriteTrackIDs.isEmpty }
    }

    private struct BackupReceiptDocument: Codable, Equatable, Sendable {
        let formatVersion: Int
        let backupIdentifier: String
        let traceSHA256: String
        let parserKey: String
        let documentSHA256: String
        let documentByteCount: UInt64
        let flagCount: Int
        let persistentMarkCount: Int
        let favoriteTrackCount: Int?
    }

    /// Never throws: a missing, truncated, or foreign-versioned sidecar yields
    /// empty state rather than blocking the trace.
    func load() -> Restored {
        guard let data = try? Data(contentsOf: fileURL),
            let sidecar = try? JSONDecoder().decode(
                TraceViewStateSidecar.self, from: data
            ),
            sidecar.formatVersion == TraceViewStateSidecar.currentFormatVersion,
            sidecar.traceSHA256 == traceSHA256
        else { return Restored() }
        return Restored(
            annotations: TimelineAnnotations(
                flags: sidecar.flags, marks: sidecar.marks
            ),
            favoriteTrackIDs: (sidecar.favoriteTrackIDs ?? []).map {
                TimelineTrackID(rawValue: $0)
            }
        )
    }

    /// Writes atomically so a crash mid-write cannot leave a half-file that
    /// would then be discarded on the next open. Empty state removes the
    /// sidecar instead of leaving `[]` behind.
    func save(
        annotations: TimelineAnnotations,
        favoriteTrackIDs: [TimelineTrackID]
    ) {
        // Transient marks are the current selection made visible, not a
        // bookmark; persisting them would resurrect a stale highlight.
        let persistentMarks = annotations.marks.filter(\.isPersistent)
        guard
            !annotations.flags.isEmpty || !persistentMarks.isEmpty
                || !favoriteTrackIDs.isEmpty
        else {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        let sidecar = TraceViewStateSidecar(
            formatVersion: TraceViewStateSidecar.currentFormatVersion,
            traceSHA256: traceSHA256,
            flags: annotations.flags,
            marks: persistentMarks,
            favoriteTrackIDs: favoriteTrackIDs.map(\.rawValue)
        )
        guard let data = try? JSONEncoder().encode(sidecar) else { return }
        let temporary = entryURL.appending(
            path: ".\(Self.fileName).\(UUID().uuidString).tmp"
        )
        do {
            try data.write(to: temporary, options: .atomic)
            // Keep view-state sidecars owner-private across fresh writes and
            // replacements.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temporary, options: .usingNewMetadataOnly)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
        }
    }

    /// Publishes an immutable, path-free backup bundle containing the validated
    /// `view-state.json` and `receipt.json` under `<backupDirectory>/rollback/<id>`.
    /// Backups survive trace cache eviction and are idempotent for identical bytes.
    func backup(to requestedBackupDirectory: URL) throws -> TraceViewStateBackupPresentation {
        try Task.checkCancellation()
        let physicalBackup = try TraceProductPrivateStorage.physicalSystemPath(requestedBackupDirectory)
        let physicalEntry = try TraceProductPrivateStorage.physicalSystemPath(entryURL)
        guard TraceProductViewStateBackupConfiguration.disjoint(physicalEntry, physicalBackup) else {
            throw ArkTraceError(
                code: .invalidArgument,
                stage: .querying,
                message: "Trace view-state backup root overlaps cache storage"
            )
        }

        var sidecarInfo = stat()
        let statResult = fileURL.path.withCString { unsafe Darwin.lstat($0, &sidecarInfo) }
        if statResult != 0 {
            if errno == ENOENT {
                return TraceViewStateBackupPresentation(status: .missing)
            }
            return TraceViewStateBackupPresentation(status: .preserved)
        }
        guard (sidecarInfo.st_mode & S_IFMT) == S_IFREG else {
            return TraceViewStateBackupPresentation(status: .preserved)
        }

        let rawData: Data
        do {
            rawData = try ArkTraceBoundedRegularFile.read(
                at: fileURL,
                maximumByteCount: Self.maximumSidecarBytes
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return TraceViewStateBackupPresentation(status: .preserved)
        }

        guard let sidecar = try? JSONDecoder().decode(TraceViewStateSidecar.self, from: rawData),
            sidecar.formatVersion == TraceViewStateSidecar.currentFormatVersion,
            sidecar.traceSHA256 == traceSHA256,
            sidecar.flags.count <= Self.maximumItems,
            sidecar.marks.count <= Self.maximumItems - sidecar.flags.count,
            (sidecar.favoriteTrackIDs?.count ?? 0) <= Self.maximumItems
        else {
            return TraceViewStateBackupPresentation(status: .preserved)
        }

        try Task.checkCancellation()
        let persistentMarks = sidecar.marks.filter(\.isPersistent)
        let canonical = TraceViewStateSidecar(
            formatVersion: TraceViewStateSidecar.currentFormatVersion,
            traceSHA256: traceSHA256,
            flags: sidecar.flags,
            marks: persistentMarks,
            favoriteTrackIDs: sidecar.favoriteTrackIDs
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let documentBytes: Data
        do {
            documentBytes = try encoder.encode(canonical)
        } catch {
            throw Self.backupFailed("Saved state backup could not be encoded")
        }
        guard documentBytes.count <= Self.maximumSidecarBytes else {
            throw Self.backupFailed("Saved state exceeds backup byte limit")
        }

        let documentSHA256 = SHA256.hash(data: documentBytes).lowercaseHexString()
        let backupIdentifier = Self.backupIdentifier(
            traceSHA256: traceSHA256,
            parserKey: parserKey,
            documentSHA256: documentSHA256
        )
        let receiptDocument = BackupReceiptDocument(
            formatVersion: 1,
            backupIdentifier: backupIdentifier,
            traceSHA256: traceSHA256,
            parserKey: parserKey,
            documentSHA256: documentSHA256,
            documentByteCount: UInt64(documentBytes.count),
            flagCount: sidecar.flags.count,
            persistentMarkCount: persistentMarks.count,
            favoriteTrackCount: sidecar.favoriteTrackIDs?.count
        )
        let receiptBytes: Data
        do {
            receiptBytes = try encoder.encode(receiptDocument)
        } catch {
            throw Self.backupFailed("Saved state backup receipt could not be encoded")
        }
        guard receiptBytes.count <= Self.maximumReceiptBytes else {
            throw Self.backupFailed("Saved state backup receipt exceeds byte limit")
        }

        let presentationReceipt = TraceViewStateBackupPresentation.Receipt(
            backupIdentifier: backupIdentifier,
            documentSHA256: documentSHA256,
            documentByteCount: UInt64(documentBytes.count),
            flagCount: sidecar.flags.count,
            persistentMarkCount: persistentMarks.count,
            favoriteTrackCount: sidecar.favoriteTrackIDs?.count
        )

        let rollbackDirectory = physicalBackup.appending(path: "rollback", directoryHint: .isDirectory)
        let stagingDirectory = rollbackDirectory.appending(path: ".staging", directoryHint: .isDirectory)
        try TraceProductPrivateStorage.preparePrivateDirectory(physicalBackup)
        try TraceProductPrivateStorage.preparePrivateDirectory(rollbackDirectory)
        try TraceProductPrivateStorage.preparePrivateDirectory(stagingDirectory)

        let targetDirectory = rollbackDirectory.appending(
            path: backupIdentifier,
            directoryHint: .isDirectory
        )
        if Self.directoryExists(at: targetDirectory) {
            try Self.verifyPublishedBundle(
                at: targetDirectory,
                expectedDocument: documentBytes,
                expectedReceipt: receiptBytes
            )
            return TraceViewStateBackupPresentation(
                status: .alreadyBackedUp,
                receipt: presentationReceipt,
                directory: targetDirectory
            )
        }

        let stagedDirectory = stagingDirectory.appending(
            path: ".backup-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: stagedDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        var published = false
        defer {
            if !published {
                Self.cleanupStagedDirectory(stagedDirectory)
            }
        }

        try Self.writeReadOnlyFile(documentBytes, to: stagedDirectory.appending(path: Self.fileName))
        try Self.writeReadOnlyFile(receiptBytes, to: stagedDirectory.appending(path: Self.receiptFileName))
        try Task.checkCancellation()

        let renameStatus = stagedDirectory.path.withCString { source in
            targetDirectory.path.withCString { destination in
                unsafe Darwin.renameatx_np(
                    AT_FDCWD, source, AT_FDCWD, destination, UInt32(RENAME_EXCL)
                )
            }
        }
        if renameStatus == 0 {
            published = true
            Self.synchronizeDirectory(rollbackDirectory)
            try Self.verifyPublishedBundle(
                at: targetDirectory,
                expectedDocument: documentBytes,
                expectedReceipt: receiptBytes
            )
            return TraceViewStateBackupPresentation(
                status: .backedUp,
                receipt: presentationReceipt,
                directory: targetDirectory
            )
        }
        if errno == EEXIST {
            try Self.verifyPublishedBundle(
                at: targetDirectory,
                expectedDocument: documentBytes,
                expectedReceipt: receiptBytes
            )
            return TraceViewStateBackupPresentation(
                status: .alreadyBackedUp,
                receipt: presentationReceipt,
                directory: targetDirectory
            )
        }
        throw Self.backupFailed("Saved state backup could not be published")
    }

    static func backupIdentifier(
        traceSHA256: String,
        parserKey: String,
        documentSHA256: String
    ) -> String {
        var preimage = Data("ArkTrace.ViewStateRollback.v1\0".utf8)
        for field in [traceSHA256, parserKey, documentSHA256] {
            preimage.append(Data(field.utf8))
            preimage.append(0)
        }
        return SHA256.hash(data: preimage).lowercaseHexString()
    }

    private static func directoryExists(at url: URL) -> Bool {
        var info = stat()
        return url.path.withCString { unsafe Darwin.lstat($0, &info) } == 0
    }

    private static func writeReadOnlyFile(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.withoutOverwriting])
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
    }

    private static func verifyPublishedBundle(
        at directory: URL,
        expectedDocument: Data,
        expectedReceipt: Data
    ) throws {
        var info = stat()
        guard directory.path.withCString({ unsafe Darwin.lstat($0, &info) }) == 0,
            (info.st_mode & S_IFMT) == S_IFDIR,
            info.st_uid == Darwin.geteuid(),
            (info.st_mode & 0o077) == 0
        else {
            throw backupFailed("Existing saved state backup is invalid")
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard Set(entries) == [Self.fileName, Self.receiptFileName] else {
            throw backupFailed("Existing saved state backup contains unexpected files")
        }
        let actualDocument = try ArkTraceBoundedRegularFile.read(
            at: directory.appending(path: Self.fileName),
            maximumByteCount: Self.maximumSidecarBytes
        )
        let actualReceipt = try ArkTraceBoundedRegularFile.read(
            at: directory.appending(path: Self.receiptFileName),
            maximumByteCount: Self.maximumReceiptBytes
        )
        guard actualDocument == expectedDocument, actualReceipt == expectedReceipt else {
            throw backupFailed("Existing saved state backup does not match current saved state")
        }
    }

    private static func cleanupStagedDirectory(_ directory: URL) {
        let files = FileManager.default
        if let items = try? files.contentsOfDirectory(atPath: directory.path) {
            for item in items {
                let path = directory.appending(path: item).path
                try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            }
        }
        try? files.removeItem(at: directory)
    }

    private static func synchronizeDirectory(_ directory: URL) {
        let fd = directory.path.withCString {
            unsafe Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }
        _ = Darwin.fsync(fd)
    }

    private static func backupFailed(_ message: String) -> ArkTraceError {
        ArkTraceError(code: .queryFailed, stage: .querying, message: message, retryable: true)
    }
}
