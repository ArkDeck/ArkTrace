import ArkTraceCore
import ArkTraceRendering
import Foundation

/// One document's persistence authority, backed by its cache-entry sidecar
/// store and optional fixed private backup directory.
struct TraceViewStateAccess: Sendable {
    struct Restoration: Sendable {
        let state: TraceViewStateStore.Restored?
        let error: (any Error)?
    }
    private let read: @Sendable () async throws -> TraceViewStateStore.Restored
    private let write: @Sendable (TraceViewStateStore.Restored) async throws -> Void
    private let backup: (@Sendable () async throws -> TraceViewStateBackupPresentation)?
    var canBackup: Bool { backup != nil }

    init(
        load: @escaping @Sendable () async throws -> TraceViewStateStore.Restored,
        save: @escaping @Sendable (TraceViewStateStore.Restored) async throws -> Void,
        backup: (@Sendable () async throws -> TraceViewStateBackupPresentation)? = nil
    ) {
        read = load
        write = save
        self.backup = backup
    }

    init(store: TraceViewStateStore, backupDirectory: URL? = nil) {
        let backupAction: (@Sendable () async throws -> TraceViewStateBackupPresentation)?
        if let backupDirectory {
            backupAction = {
                try store.backup(to: backupDirectory)
            }
        } else {
            backupAction = nil
        }
        self.init(
            load: { store.load() },
            save: { store.save(annotations: $0.annotations, favoriteTrackIDs: $0.favoriteTrackIDs) },
            backup: backupAction
        )
    }

    @concurrent
    func load() async throws -> TraceViewStateStore.Restored {
        precondition(!Thread.isMainThread)
        return try await read()
    }

    /// Restore current saved state. Cancellation remains a document-lifecycle barrier.
    @concurrent
    func restore() async throws -> Restoration {
        precondition(!Thread.isMainThread)
        var notice: (any Error)?
        try Task.checkCancellation()
        var state: TraceViewStateStore.Restored?
        do { state = try await load() } catch {
            try Self.rethrowCancellation(error)
            notice = error
        }
        try Task.checkCancellation()
        return Restoration(state: state, error: notice)
    }

    private static func rethrowCancellation(_ error: any Error) throws {
        if error is CancellationError || (error as? ArkTraceError)?.code == .cancelled { throw error }
    }

    @concurrent
    func save(_ state: TraceViewStateStore.Restored) async throws {
        precondition(!Thread.isMainThread)
        try await write(state)
    }

    @concurrent
    func backupSnapshot() async throws -> TraceViewStateBackupPresentation {
        precondition(!Thread.isMainThread)
        try Task.checkCancellation()
        guard let backup else {
            return TraceViewStateBackupPresentation(status: .notConfigured)
        }
        let result = try await backup()
        try Task.checkCancellation()
        return result
    }
}

/// At most one active write and one latest pending snapshot. There is no
/// debounce delay or task per mutation. Close retains the session lease until
/// the final snapshot has been submitted to the storage adapter.
@MainActor
final class TraceViewStateWriteQueue {
    private let save: @Sendable (TraceViewStateStore.Restored) async throws -> Void
    private let failed: @MainActor @Sendable (any Error) -> Void
    private var pending: TraceViewStateStore.Restored?
    private var worker: Task<Void, Never>?
    private var failure: (any Error)?

    init(
        save: @escaping @Sendable (TraceViewStateStore.Restored) async throws -> Void,
        failed: @escaping @MainActor @Sendable (any Error) -> Void = { _ in }
    ) {
        self.save = save
        self.failed = failed
    }

    func submit(_ state: TraceViewStateStore.Restored) {
        pending = state
        guard worker == nil else { return }
        worker = Task { [self] in
            while let state = pending {
                pending = nil
                do {
                    try await save(state)
                    failure = nil
                } catch {
                    failure = error
                    failed(error)
                }
            }
            worker = nil
        }
    }

    func flush() async throws {
        await worker?.value
        if let failure { throw failure }
    }
}
