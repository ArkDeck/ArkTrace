import ArkTraceCore
import Darwin
import Foundation
import SQLite3

private let sqliteTransient = unsafe unsafeBitCast(-1, to: sqlite3_destructor_type.self)

package struct TraceDatabaseFileIdentity: Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }
}

/// Process-local validation memoization is keyed by every stable `fstat` fact
/// that changes when the opened database inode is replaced or written. This is
/// deliberately not serialized: the first open in every process still runs
/// SQLite quick_check and full semantic validation.
struct TraceDatabaseFileSnapshot: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
    let byteCount: Int64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let statusChangeSeconds: Int64
    let statusChangeNanoseconds: Int64
}

private final class SQLiteQueryProgressController {
    private var callbacksRemaining: Int?
    private let observesTaskCancellation: Bool
    private let deadline: ContinuousClock.Instant?
    private let progressHook: (@Sendable () -> Void)?
    private(set) var exhausted = false
    private(set) var cancelled = false
    private(set) var timedOut = false

    init(
        vmStepBudget: Int?,
        callbackInterval: Int32,
        observesTaskCancellation: Bool,
        deadline: ContinuousClock.Instant?,
        progressHook: (@Sendable () -> Void)?
    ) {
        let interval = Int(callbackInterval)
        callbacksRemaining = vmStepBudget.map {
            max(1, ($0 + interval - 1) / interval)
        }
        self.observesTaskCancellation = observesTaskCancellation
        self.deadline = deadline
        self.progressHook = progressHook
    }

    func advance() -> Int32 {
        progressHook?()
        if observesTaskCancellation, Task.isCancelled {
            cancelled = true
            return 1
        }
        if let deadline, ContinuousClock.now >= deadline {
            timedOut = true
            return 1
        }
        guard let remaining = callbacksRemaining else { return 0 }
        callbacksRemaining = remaining - 1
        guard remaining <= 1 else { return 0 }
        exhausted = true
        return 1
    }
}

private let sqliteVMProgressCallback: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = {
    context in
    guard let context = unsafe context else { return 1 }
    return unsafe Unmanaged<SQLiteQueryProgressController>.fromOpaque(context)
        .takeUnretainedValue()
        .advance()
}

/// Minimal SQLite3 wrapper. Not Sendable by design: an instance is owned by a
/// single repository actor (DESIGN §9.2) or a single test.
///
/// `@safe`: the raw `sqlite3*` handle never escapes; every statement is
/// prepared, stepped and finalized inside this file, so callers get a safe
/// interface over the unsafe storage (SE-0458).
@safe
final class TraceDatabase {
    static let maximumSchemaTableCount = 4_096

    struct VMInstructionBudgetExceeded: Error {}

    enum Binding: Sendable {
        case int64(Int64)
        case text(String)
    }

    /// `@safe`: a `Row` is only ever handed to the row callback while the
    /// owning statement is between `sqlite3_step` and reset, and the column
    /// accessors copy every value out before returning.
    @safe
    struct Row {
        let statement: OpaquePointer

        func int64(_ index: Int32) -> Int64? {
            guard unsafe sqlite3_column_type(statement, index) == SQLITE_INTEGER else {
                return nil
            }
            return unsafe sqlite3_column_int64(statement, index)
        }

        func text(_ index: Int32) -> String? {
            guard unsafe sqlite3_column_type(statement, index) == SQLITE_TEXT,
                let bytes = unsafe sqlite3_column_text(statement, index)
            else {
                return nil
            }
            let count = unsafe Int(sqlite3_column_bytes(statement, index))
            let buffer = unsafe UnsafeBufferPointer(start: bytes, count: count)
            return unsafe String(validating: buffer, as: UTF8.self)
        }

        func textBytes(_ index: Int32) -> Data? {
            guard unsafe sqlite3_column_type(statement, index) == SQLITE_TEXT,
                let bytes = unsafe sqlite3_column_text(statement, index)
            else {
                return nil
            }
            let count = unsafe Int(sqlite3_column_bytes(statement, index))
            return unsafe Data(bytes: bytes, count: count)
        }

        func isNull(_ index: Int32) -> Bool {
            unsafe sqlite3_column_type(statement, index) == SQLITE_NULL
        }
    }

    struct ColumnInfo: Hashable {
        let name: String
        let type: String
        let notNull: Bool
        let primaryKeyIndex: Int
        /// 0 normal, 1 hidden virtual-table column, 2 VIRTUAL generated,
        /// 3 STORED generated, following pragma_table_xinfo.
        let hiddenKind: Int
    }

    @safe
    private final class CachedStatement {
        let handle: OpaquePointer
        init(_ handle: OpaquePointer) { unsafe self.handle = handle }
        deinit { unsafe sqlite3_finalize(handle) }
    }

    private var handle: OpaquePointer
    private let bindingDescriptor: Int32?
    private let queryObserver: (@Sendable (String, Int) -> Void)?
    private var preparedStatementCache: [String: CachedStatement] = [:]
    private static let maximumPreparedStatementCacheCount = 32
    private static let maximumCachedSQLBytes = 4_096
    let fileIdentity: TraceDatabaseFileIdentity?
    let fileSnapshot: TraceDatabaseFileSnapshot?

    /// App Sandbox denies reopening an already-owned file through `/dev/fd`
    /// even though the descriptor is valid. Cache databases are copied into
    /// the product's private storage first, so sandboxed apps open that path
    /// with SQLite NOFOLLOW and verify its complete identity after open.
    /// CLI and non-sandboxed processes keep the stronger descriptor-bound open.
    private static func sandboxedPrivateReadOnlyOpen(
        for url: URL,
        sandboxedApplicationOverride: Bool?
    ) throws -> Bool {
        let isSandboxed =
            sandboxedApplicationOverride
            ?? (ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil)
        guard isSandboxed else {
            return false
        }
        let fileManager = FileManager.default
        let roots = [
            fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first,
            fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
            fileManager.temporaryDirectory,
        ].compactMap { $0?.standardizedFileURL }
        let path = url.standardizedFileURL.path
        guard
            roots.contains(where: { root in
                path == root.path || path.hasPrefix(root.path + "/")
            })
        else {
            throw ArkTraceError(
                code: .traceDatabaseInvalid,
                stage: .openingDatabase,
                message: "Sandboxed Trace database is outside private storage",
                details: ["reason": "sandboxDatabaseOutsidePrivateStorage"]
            )
        }
        return true
    }

    init(
        url: URL,
        readOnly: Bool,
        createIfMissing: Bool = true,
        sandboxedApplicationOverride: Bool? = nil,
        queryObserver: (@Sendable (String, Int) -> Void)? = nil
    ) throws {
        var db: OpaquePointer?
        // macOS exposes /var through a symlink. Resolve parent components but
        // deliberately preserve the final component so SQLITE_OPEN_NOFOLLOW
        // rejects a database-file symlink without rejecting canonical temp roots.
        let parent = url.deletingLastPathComponent()
        var canonicalParent = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved = parent.path.withCString {
            unsafe Darwin.realpath($0, &canonicalParent)
        }
        let openURL =
            unsafe resolved.map {
                unsafe URL(filePath: String(cString: $0), directoryHint: .isDirectory)
                    .appending(path: url.lastPathComponent)
            } ?? url
        let bindingDescriptor: Int32?
        let sqliteOpenPath: String
        let fileIdentity: TraceDatabaseFileIdentity?
        let fileSnapshot: TraceDatabaseFileSnapshot?
        let sandboxedPrivateOpen =
            readOnly
            ? try Self.sandboxedPrivateReadOnlyOpen(
                for: openURL,
                sandboxedApplicationOverride: sandboxedApplicationOverride
            )
            : false
        if readOnly {
            let descriptor = openURL.path.withCString {
                unsafe Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard descriptor >= 0 else {
                throw ArkTraceError(
                    code: .traceDatabaseInvalid,
                    stage: .openingDatabase,
                    message: "Cannot open SQLite database"
                )
            }
            var info = stat()
            guard unsafe Darwin.fstat(descriptor, &info) == 0,
                (info.st_mode & S_IFMT) == S_IFREG
            else {
                _ = Darwin.close(descriptor)
                throw ArkTraceError(
                    code: .traceDatabaseInvalid,
                    stage: .openingDatabase,
                    message: "Cannot open SQLite database"
                )
            }
            bindingDescriptor = descriptor
            sqliteOpenPath = sandboxedPrivateOpen ? openURL.path : "/dev/fd/\(descriptor)"
            fileIdentity = TraceDatabaseFileIdentity(
                device: UInt64(info.st_dev),
                inode: UInt64(info.st_ino)
            )
            fileSnapshot = TraceDatabaseFileSnapshot(
                device: UInt64(info.st_dev),
                inode: UInt64(info.st_ino),
                byteCount: Int64(info.st_size),
                modificationSeconds: Int64(info.st_mtimespec.tv_sec),
                modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                statusChangeSeconds: Int64(info.st_ctimespec.tv_sec),
                statusChangeNanoseconds: Int64(info.st_ctimespec.tv_nsec)
            )
        } else {
            bindingDescriptor = nil
            sqliteOpenPath = openURL.path
            fileIdentity = nil
            fileSnapshot = nil
        }
        var flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        if !readOnly, createIfMissing {
            flags |= SQLITE_OPEN_CREATE
        }
        if readOnly || !createIfMissing {
            flags |= SQLITE_OPEN_NOFOLLOW
        }
        let rc = unsafe sqlite3_open_v2(sqliteOpenPath, &db, flags, nil)
        guard rc == SQLITE_OK, let db = unsafe db else {
            if let db = unsafe db {
                unsafe sqlite3_close_v2(db)
            }
            if let bindingDescriptor { _ = Darwin.close(bindingDescriptor) }
            throw ArkTraceError(
                code: .traceDatabaseInvalid,
                stage: .openingDatabase,
                message: "Cannot open SQLite database",
                details: ["sqliteCode": String(rc)]
            )
        }
        if sandboxedPrivateOpen {
            var reopened = stat()
            let stable =
                openURL.path.withCString {
                    unsafe Darwin.lstat($0, &reopened)
                } == 0
                && (reopened.st_mode & S_IFMT) == S_IFREG
                && fileSnapshot
                    == TraceDatabaseFileSnapshot(
                        device: UInt64(reopened.st_dev),
                        inode: UInt64(reopened.st_ino),
                        byteCount: Int64(reopened.st_size),
                        modificationSeconds: Int64(reopened.st_mtimespec.tv_sec),
                        modificationNanoseconds: Int64(reopened.st_mtimespec.tv_nsec),
                        statusChangeSeconds: Int64(reopened.st_ctimespec.tv_sec),
                        statusChangeNanoseconds: Int64(reopened.st_ctimespec.tv_nsec)
                    )
            guard stable else {
                unsafe sqlite3_close_v2(db)
                if let bindingDescriptor { _ = Darwin.close(bindingDescriptor) }
                throw ArkTraceError(
                    code: .traceDatabaseInvalid,
                    stage: .openingDatabase,
                    message: "Trace database changed while it was opened",
                    details: ["reason": "databaseIdentityChangedDuringOpen"]
                )
            }
        }
        unsafe self.handle = db
        self.bindingDescriptor = bindingDescriptor
        self.fileIdentity = fileIdentity
        self.fileSnapshot = fileSnapshot
        self.queryObserver = queryObserver
    }

    deinit {
        preparedStatementCache.removeAll()
        unsafe sqlite3_close_v2(handle)
        if let bindingDescriptor { _ = Darwin.close(bindingDescriptor) }
    }

    func query<T>(
        _ sql: String,
        bindings: [Binding] = [],
        vmStepBudget: Int? = nil,
        vmStepObserver: ((Int) -> Void)? = nil,
        stage: ArkTraceError.Stage = .querying,
        observesTaskCancellation: Bool = false,
        deadline: ContinuousClock.Instant? = nil,
        progressHook: (@Sendable () -> Void)? = nil,
        map: (Row) throws -> T
    ) throws -> [T] {
        queryObserver?(sql, bindings.count)
        if observesTaskCancellation {
            try Task.checkCancellation()
        }
        if let deadline, ContinuousClock.now >= deadline {
            throw Self.timeout(stage: stage)
        }
        let statement: OpaquePointer
        let cacheable = vmStepObserver == nil && sql.utf8.count <= Self.maximumCachedSQLBytes
        if cacheable, let cached = preparedStatementCache[sql] {
            unsafe statement = cached.handle
        } else {
            var prepared: OpaquePointer?
            guard unsafe sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK,
                let prepared = unsafe prepared
            else {
                throw unsafe ArkTraceError(
                    code: Self.failureCode(for: stage),
                    stage: stage,
                    message: "Failed to prepare internal SQLite statement",
                    details: ["sqliteCode": String(sqlite3_errcode(handle))]
                )
            }
            unsafe statement = prepared
            if cacheable {
                if preparedStatementCache.count >= Self.maximumPreparedStatementCacheCount {
                    _ = preparedStatementCache.popFirst()
                }
                preparedStatementCache[sql] = unsafe CachedStatement(prepared)
            }
        }
        defer {
            if let vmStepObserver {
                unsafe vmStepObserver(Int(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0)))
            }
            if cacheable {
                _ = unsafe sqlite3_reset(statement)
                _ = unsafe sqlite3_clear_bindings(statement)
            } else {
                unsafe sqlite3_finalize(statement)
            }
        }

        // Keep fine 100-step granularity whenever a VM step budget or test
        // progress hook is installed; ordinary queries check every 4,096 VM
        // steps (~sub-millisecond latency) to avoid tens of thousands of
        // C-to-Swift clock syscalls per scan.
        let progressInterval: Int32 = (vmStepBudget != nil || progressHook != nil) ? 100 : 4_096
        let progressController: SQLiteQueryProgressController?
        if vmStepBudget != nil || observesTaskCancellation || deadline != nil
            || progressHook != nil
        {
            progressController = SQLiteQueryProgressController(
                vmStepBudget: vmStepBudget.map { max(1, $0) },
                callbackInterval: progressInterval,
                observesTaskCancellation: observesTaskCancellation,
                deadline: deadline,
                progressHook: progressHook
            )
        } else {
            progressController = nil
        }
        if let progressController {
            unsafe sqlite3_progress_handler(
                handle,
                progressInterval,
                sqliteVMProgressCallback,
                Unmanaged.passUnretained(progressController).toOpaque()
            )
        }
        defer {
            if progressController != nil {
                unsafe sqlite3_progress_handler(handle, 0, nil, nil)
            }
            // SQLite holds an unretained pointer to the controller for the
            // whole statement, so its lifetime must outlive the step loop and
            // end only after the handler is detached. Matches `execute`.
            withExtendedLifetime(progressController) {}
        }

        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch binding {
            case .int64(let value):
                rc = unsafe sqlite3_bind_int64(statement, index, value)
            case .text(let value):
                rc = unsafe sqlite3_bind_text(statement, index, value, -1, sqliteTransient)
            }
            guard rc == SQLITE_OK else {
                throw ArkTraceError(
                    code: Self.failureCode(for: stage),
                    stage: stage,
                    message: "Failed to bind internal SQLite parameter",
                    details: ["sqliteCode": String(rc)]
                )
            }
        }

        var results: [T] = []
        var steppedRows = 0
        let checkEveryRow = progressHook != nil
        while true {
            if checkEveryRow || (steppedRows & 255) == 0 {
                if observesTaskCancellation {
                    try Task.checkCancellation()
                }
                if let deadline, ContinuousClock.now >= deadline {
                    unsafe sqlite3_interrupt(handle)
                    throw Self.timeout(stage: stage)
                }
            }
            switch unsafe sqlite3_step(statement) {
            case SQLITE_ROW:
                steppedRows += 1
                unsafe results.append(try map(Row(statement: statement)))
            case SQLITE_DONE:
                if observesTaskCancellation {
                    try Task.checkCancellation()
                }
                if let deadline, ContinuousClock.now >= deadline {
                    throw Self.timeout(stage: stage)
                }
                return results
            case let rc:
                if rc == SQLITE_INTERRUPT {
                    if progressController?.cancelled == true
                        || (observesTaskCancellation && Task.isCancelled)
                    {
                        throw CancellationError()
                    }
                    if progressController?.timedOut == true
                        || deadline.map({ ContinuousClock.now >= $0 }) == true
                    {
                        throw Self.timeout(stage: stage)
                    }
                    if progressController?.exhausted == true {
                        throw VMInstructionBudgetExceeded()
                    }
                }
                throw ArkTraceError(
                    code: Self.failureCode(for: stage),
                    stage: stage,
                    message: "Statement failed with SQLite code \(rc)"
                )
            }
        }
    }

    /// DDL/insert helper for staging migrations and test fixtures only.
    /// Never receives caller-supplied values (AT-DB-006).
    func execute(
        _ sql: String,
        stage: ArkTraceError.Stage = .openingDatabase,
        observesTaskCancellation: Bool = false
    ) throws {
        let progressController: SQLiteQueryProgressController?
        if observesTaskCancellation {
            try Task.checkCancellation()
            let controller = SQLiteQueryProgressController(
                vmStepBudget: nil,
                callbackInterval: 1_000,
                observesTaskCancellation: true,
                deadline: nil,
                progressHook: nil
            )
            progressController = controller
            unsafe sqlite3_progress_handler(
                handle,
                1_000,
                sqliteVMProgressCallback,
                Unmanaged.passUnretained(controller).toOpaque()
            )
        } else {
            progressController = nil
        }
        defer {
            if observesTaskCancellation {
                unsafe sqlite3_progress_handler(handle, 0, nil, nil)
            }
        }
        let rc = withExtendedLifetime(progressController) {
            unsafe sqlite3_exec(handle, sql, nil, nil, nil)
        }
        if rc == SQLITE_INTERRUPT,
            progressController?.cancelled == true || (observesTaskCancellation && Task.isCancelled)
        {
            throw CancellationError()
        }
        guard rc == SQLITE_OK else {
            throw ArkTraceError(
                code: .traceDatabaseInvalid,
                stage: stage,
                message: "Failed to execute internal SQLite statement",
                details: ["sqliteCode": String(rc)]
            )
        }
    }

    private static func timeout(stage: ArkTraceError.Stage) -> ArkTraceError {
        ArkTraceError(
            code: .queryTimeout,
            stage: stage,
            message: "Trace query deadline was reached",
            retryable: true
        )
    }

    /// QUERY_FAILED is reserved for the public querying stage. Failures in
    /// validation, indexing, or database opening describe an invalid database
    /// transaction and must retain a code/stage tuple accepted by AT-ERR-003.
    private static func failureCode(for stage: ArkTraceError.Stage) -> ArkTraceError.Code {
        switch stage {
        case .querying:
            return .queryFailed
        case .validating, .indexing, .openingDatabase:
            return .traceDatabaseInvalid
        case .request, .preparing, .hashing, .cacheLookup, .parsing, .analyzing, .encoding:
            // These are not valid TraceDatabase operation stages. Keep an
            // accidental internal caller from manufacturing a public tuple
            // whose code and stage contradict each other.
            return .internalError
        }
    }

    func flush() throws {
        let rc = unsafe sqlite3_db_cacheflush(handle)
        guard rc == SQLITE_OK else {
            throw ArkTraceError(
                code: .traceDatabaseInvalid,
                stage: .indexing,
                message: "Failed to flush staging SQLite pages",
                details: ["sqliteCode": String(rc)]
            )
        }
    }

    /// The parser output is a private, disposable staging database until the
    /// caller validates, indexes and atomically promotes it. A memory journal
    /// therefore preserves in-process rollback without paying disk-journal
    /// and fsync costs for every index B-tree. The larger page cache and memory
    /// temp store are bounded and connection-local.
    func configureForPrivateIndexBuild() throws {
        let modes = try query(
            "PRAGMA journal_mode = MEMORY",
            stage: .indexing,
            observesTaskCancellation: true
        ) { $0.text(0)?.lowercased() }
        guard modes.first == "memory" else {
            throw ArkTraceError(
                code: .traceDatabaseInvalid,
                stage: .indexing,
                message: "Failed to configure private index journal"
            )
        }
        try execute(
            """
            PRAGMA synchronous = OFF;
            PRAGMA temp_store = MEMORY;
            PRAGMA cache_size = -131072;
            PRAGMA locking_mode = EXCLUSIVE;
            """,
            stage: .indexing,
            observesTaskCancellation: true
        )
    }

    /// Ready databases reopen with conservative defaults and never retain the
    /// staging-only memory-journal policy in their persistent header.
    func restoreAfterPrivateIndexBuild() throws {
        try execute(
            """
            PRAGMA locking_mode = NORMAL;
            PRAGMA synchronous = FULL;
            PRAGMA temp_store = DEFAULT;
            PRAGMA cache_size = -2000;
            """,
            stage: .indexing
        )
        let modes = try query(
            "PRAGMA journal_mode = DELETE",
            stage: .indexing
        ) { $0.text(0)?.lowercased() }
        guard modes.first == "delete" else {
            throw ArkTraceError(
                code: .traceDatabaseInvalid,
                stage: .indexing,
                message: "Failed to restore Ready database journal"
            )
        }
    }

    func quickCheckIsOK(
        stage: ArkTraceError.Stage = .validating,
        progressHook: (@Sendable () -> Void)? = nil
    ) throws -> Bool {
        let result = try query(
            "PRAGMA quick_check(1)",
            stage: stage,
            observesTaskCancellation: true,
            progressHook: progressHook
        ) { $0.text(0) }
        return result.first == "ok"
    }

    func tableNames() throws -> Set<String> {
        let sampledNames = try query(
            """
            SELECT name FROM sqlite_master
            WHERE type = 'table'
            LIMIT \(Self.maximumSchemaTableCount + 1)
            """,
            stage: .validating,
            observesTaskCancellation: true
        ) { $0.text(0) }
        guard sampledNames.count <= Self.maximumSchemaTableCount else {
            throw ArkTraceError(
                code: .traceSchemaUnsupported,
                stage: .validating,
                message: "Database schema contains too many tables",
                details: [
                    "maximum": String(Self.maximumSchemaTableCount),
                    "observedAtLeast": String(Self.maximumSchemaTableCount + 1),
                ]
            )
        }
        return Set(
            sampledNames.compactMap { $0 }
        )
    }

    /// `PRAGMA table_info` cannot bind identifiers. Names discovered from
    /// sqlite_master are quoted by doubling embedded quotes so every legal
    /// SQLite table participates in the schema fingerprint.
    func columns(
        of table: String,
        stage: ArkTraceError.Stage = .validating,
        observesTaskCancellation: Bool = false,
        deadline: ContinuousClock.Instant? = nil
    ) throws -> [ColumnInfo] {
        let quotedTable = "\"\(table.replacingOccurrences(of: "\"", with: "\"\""))\""
        return try query(
            "PRAGMA table_xinfo(\(quotedTable))",
            stage: stage,
            observesTaskCancellation: observesTaskCancellation,
            deadline: deadline
        ) { row in
            ColumnInfo(
                name: row.text(1) ?? "",
                type: row.text(2) ?? "",
                notNull: (row.int64(3) ?? 0) != 0,
                primaryKeyIndex: Int(row.int64(5) ?? 0),
                hiddenKind: Int(row.int64(6) ?? 0)
            )
        }
    }

    /// How a bounded sampling prefix keeps a stable order.
    ///
    /// The two cases occupy different syntactic slots -- `NOT INDEXED`
    /// qualifies the table name, `ORDER BY` follows the WHERE clause -- so
    /// they are deliberately not one interchangeable string. Splicing the
    /// wrong one into the wrong slot is a syntax error rather than a silent
    /// loss of ordering.
    enum BoundedSamplingStrategy: Equatable {
        /// Ordinary rowid table with an unshadowed row identity alias.
        case rowIDOrder(alias: String)
        /// WITHOUT ROWID storage, or an ordinary table whose every rowid alias
        /// is shadowed. Physical B-tree/record order is already stable and
        /// avoids a temp sort.
        case physicalOrder

        /// Text that must directly follow the table name.
        var tableQualifier: String {
            switch self {
            case .rowIDOrder: ""
            case .physicalOrder: "NOT INDEXED"
            }
        }

        /// Text that must follow the WHERE clause, before LIMIT.
        var orderClause: String {
            switch self {
            case .rowIDOrder(let alias): "ORDER BY \(alias) ASC"
            case .physicalOrder: ""
            }
        }
    }

    /// Returns a deterministic bounded-prefix scan without assuming every
    /// compatible SQLite table exposes a hidden `rowid`.
    func boundedSamplingStrategy(
        of table: String,
        deadline: ContinuousClock.Instant? = nil
    ) throws -> BoundedSamplingStrategy {
        guard Self.isSafeIdentifier(table) else {
            throw ArkTraceError(
                code: .traceSchemaUnsupported,
                stage: .querying,
                message: "Summary sampling table is unsupported"
            )
        }
        let info = try tableRowIDInfo(of: table, deadline: deadline)
        guard let withoutRowID = info.withoutRowID else {
            throw ArkTraceError(
                code: .traceSchemaUnsupported,
                stage: .querying,
                message: "Summary sampling table identity is unavailable"
            )
        }
        if withoutRowID == 0, let rowIDAlias = info.rowIDAlias {
            return .rowIDOrder(alias: rowIDAlias)
        }
        // WITHOUT ROWID storage is already a stable primary-key B-tree, but
        // pragma_table_xinfo does not expose each declared ASC/DESC direction.
        // NOT INDEXED forces its physical record order and avoids a temp sort.
        // It also preserves additive compatibility when all rowid aliases of
        // an ordinary table are shadowed.
        return .physicalOrder
    }

    /// Returns an unshadowed SQLite row identity alias for ordinary tables.
    /// Generated/hidden additive columns participate through table_xinfo, so
    /// callers never mistake a user column for SQLite's stable record ID.
    func unshadowedRowIDAlias(
        of table: String,
        deadline: ContinuousClock.Instant? = nil
    ) throws -> String? {
        guard Self.isSafeIdentifier(table) else {
            throw ArkTraceError(
                code: .traceSchemaUnsupported,
                stage: .querying,
                message: "Event identity table is unsupported"
            )
        }
        let info = try tableRowIDInfo(of: table, deadline: deadline)
        guard info.withoutRowID == 0 else { return nil }
        return info.rowIDAlias
    }

    private func tableRowIDInfo(
        of table: String,
        deadline: ContinuousClock.Instant?
    ) throws -> (withoutRowID: Int64?, rowIDAlias: String?) {
        let columns = try columns(
            of: table,
            stage: .querying,
            observesTaskCancellation: true,
            deadline: deadline
        )
        let names = Set(columns.map { $0.name.lowercased() })
        let tableRows = try query(
            """
            SELECT wr FROM pragma_table_list(?)
            WHERE schema = 'main' AND name = ? AND type = 'table'
            LIMIT 2
            """,
            bindings: [.text(table), .text(table)],
            vmStepBudget: 10_000,
            stage: .querying,
            observesTaskCancellation: true,
            deadline: deadline
        ) { $0.int64(0) }
        guard tableRows.count == 1, let withoutRowID = tableRows[0] else {
            return (nil, nil)
        }
        let alias =
            withoutRowID == 0
            ? ["rowid", "_rowid_", "oid"].first { !names.contains($0) }
            : nil
        return (withoutRowID, alias)
    }

    static func isSafeIdentifier(_ name: String) -> Bool {
        !name.isEmpty
            && name.utf8.allSatisfy { byte in
                (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                    || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
                    || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                    || byte == UInt8(ascii: "_")
            }
    }
}
