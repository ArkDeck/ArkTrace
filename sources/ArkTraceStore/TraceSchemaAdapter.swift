import ArkTraceCore
import CryptoKit
import Foundation

/// Establishes what an exported TraceStreamer database actually supports
/// (DESIGN §9.1). Required tables missing → `TRACE_SCHEMA_UNSUPPORTED`;
/// additive upstream columns and unrelated new tables are compatible
/// (AT-DB-004).
/// Physical table a counter sample was read from. Upstream reads process
/// counter samples from `process_measure`
/// (`database/sql/ProcessThread.sql.ts:544-560` `queryProcessMemData`) and CPU
/// counter samples from `measure` (`database/sql/Cpu.sql.ts:127-134`). Both
/// tables declare the same columns (`type ts dur value filter_id`), so the
/// only thing that varies per source is which table the FROM clause names and
/// which `EventKey` case its row identity belongs to.
enum CounterSampleTable: String, Sendable {
    case measure = "measure"
    case processMeasure = "process_measure"

    var eventTable: TraceEventTable {
        switch self {
        case .measure: .measure
        case .processMeasure: .processMeasure
        }
    }
}

enum TraceSchemaAdapter {
    static let version = "2"
    private static let semanticProbeLimit = 1_024
    private static let relationshipVMInstructionBudget =
        TraceDatabaseStagingPreparer.relationshipVMInstructionBudget

    struct Validation: Sendable {
        let capabilities: TraceCapabilities
        let schemaFingerprint: String
        /// Absolute trace start/end as stored by TraceStreamer; the Store
        /// keeps absolute times internal and converts at the boundary
        /// (DESIGN §7.1).
        let traceStartTs: Int64
        let traceEndTs: Int64
        let durationNs: Int64
        let dataQuality: TraceDataQuality
        let eventSourceCountsAvailable: Bool
        /// Sample tables proven to join to `cpu_measure_filter`, in read
        /// order. Non-empty exactly when `capabilities.cpuCounters`.
        let cpuCounterSampleTables: [CounterSampleTable]
        /// Sample tables proven to join to `process_measure_filter`, in read
        /// order: upstream's `process_measure` first, then `measure` for
        /// databases that wrote process samples there. Non-empty exactly when
        /// `capabilities.processCounters`.
        let processCounterSampleTables: [CounterSampleTable]
    }

    private enum DeclaredAffinity: String {
        case integer = "INTEGER"
        case text = "TEXT"
        case blob = "BLOB"
        case real = "REAL"
        case numeric = "NUMERIC"

        /// Implements SQLite's declared-type affinity rules. Validation uses
        /// affinity rather than exact spelling so canonical declarations such
        /// as INT and UNSIGNED BIG INT remain compatible.
        init(declaredType: String) {
            let type = declaredType.uppercased()
            if type.contains("INT") {
                self = .integer
            } else if type.contains("CHAR") || type.contains("CLOB")
                || type.contains("TEXT")
            {
                self = .text
            } else if type.isEmpty || type.contains("BLOB") {
                self = .blob
            } else if type.contains("REAL") || type.contains("FLOA")
                || type.contains("DOUB")
            {
                self = .real
            } else {
                self = .numeric
            }
        }
    }

    private struct RequiredColumn {
        let name: String
        let affinity: DeclaredAffinity

        static func integer(_ name: String) -> RequiredColumn {
            RequiredColumn(name: name, affinity: .integer)
        }

        static func text(_ name: String) -> RequiredColumn {
            RequiredColumn(name: name, affinity: .text)
        }
    }

    private struct RequiredTable {
        let name: String
        let columns: [RequiredColumn]
    }

    private static let requiredTables: [RequiredTable] = [
        RequiredTable(
            name: "trace_range",
            columns: [.integer("start_ts"), .integer("end_ts")]
        ),
        RequiredTable(
            name: "process",
            columns: [.integer("ipid"), .integer("pid"), .text("name"), .integer("start_ts")]
        ),
        RequiredTable(
            name: "thread",
            columns: [
                .integer("itid"), .integer("tid"), .text("name"), .integer("start_ts"),
                .integer("ipid"),
            ]
        ),
        RequiredTable(
            name: "sched_slice",
            columns: [
                .integer("id"), .integer("ts"), .integer("dur"), .integer("cpu"),
                .integer("itid"), .integer("ipid"),
            ]
        ),
        RequiredTable(
            name: "thread_state",
            columns: [
                .integer("id"), .integer("ts"), .integer("dur"), .integer("itid"),
                .text("state"),
            ]
        ),
        RequiredTable(
            name: "callstack",
            columns: [
                .integer("id"), .integer("ts"), .integer("dur"), .integer("callid"),
                .text("name"),
            ]
        ),
    ]

    private static let measureColumns: [RequiredColumn] = [
        .integer("ts"), .integer("value"), .integer("filter_id"),
    ]
    private static let measureFilterColumns: [RequiredColumn] = [
        .integer("id"), .text("name"),
    ]

    static func validate(_ db: TraceDatabase) throws -> Validation {
        let tables = try db.tableNames()
        var columnsByTable: [String: [TraceDatabase.ColumnInfo]] = [:]
        // Up to `maximumSchemaTableCount` PRAGMA round trips. Bounded, but a
        // hostile schema can still make it long enough that a cancel request
        // must not have to wait for the whole introspection to finish.
        for table in tables {
            try Task.checkCancellation()
            columnsByTable[table] = try db.columns(
                of: table,
                observesTaskCancellation: true
            )
        }

        var missing: [String] = []
        var incompatible: [String] = []
        for required in requiredTables {
            guard let columns = columnsByTable[required.name] else {
                missing.append(required.name)
                continue
            }
            let columnsByName = Dictionary(uniqueKeysWithValues: columns.map { ($0.name, $0) })
            for column in required.columns {
                guard let actual = columnsByName[column.name] else {
                    missing.append("\(required.name).\(column.name)")
                    continue
                }
                let actualAffinity = DeclaredAffinity(declaredType: actual.type)
                if actualAffinity != column.affinity {
                    incompatible.append(
                        "\(required.name).\(column.name)"
                            + "(expected=\(column.affinity.rawValue),"
                            + "declaredAffinity=\(actualAffinity.rawValue))"
                    )
                }
            }
        }
        guard missing.isEmpty, incompatible.isEmpty else {
            var details: [String: String] = [:]
            if !missing.isEmpty {
                details["missing"] = missing.sorted().joined(separator: ",")
            }
            if !incompatible.isEmpty {
                details["incompatible"] = incompatible.sorted().joined(separator: ",")
            }
            throw ArkTraceError(
                code: .traceSchemaUnsupported,
                stage: .validating,
                message: "Database schema has missing or incompatible required columns",
                details: details
            )
        }

        let schedulingAvailable = try hasCompatibleRows(
            db,
            table: "sched_slice",
            columns: [.integer("ts"), .integer("dur"), .integer("cpu"), .integer("itid")],
            in: columnsByTable
        )
        let threadStatesAvailable = try hasCompatibleRows(
            db,
            table: "thread_state",
            columns: [
                .integer("ts"), .integer("dur"), .integer("itid"), .text("state"),
            ],
            in: columnsByTable
        )
        let namedSlicesAvailable = try hasCompatibleRows(
            db,
            table: "callstack",
            columns: [
                .integer("ts"), .integer("dur"), .integer("callid"), .text("name"),
            ],
            in: columnsByTable
        )
        // CPU counters stay on `measure` (upstream `Cpu.sql.ts:127-134`).
        // Process counters read `process_measure` first (upstream
        // `ProcessThread.sql.ts:544-560`); `measure` remains a secondary
        // source so databases that wrote process samples there keep working.
        var counterSourceIssues: [TraceDataQualityIssue] = []
        let cpuCounterSampleTables = try counterSampleTables(
            db,
            candidates: [.measure],
            filterTable: "cpu_measure_filter",
            scopeColumn: .integer("cpu"),
            in: columnsByTable,
            unprovenRelationships: &counterSourceIssues
        )
        let processCounterSampleTables = try counterSampleTables(
            db,
            candidates: [.processMeasure, .measure],
            filterTable: "process_measure_filter",
            scopeColumn: .integer("ipid"),
            in: columnsByTable,
            unprovenRelationships: &counterSourceIssues
        )
        let cpuCountersAvailable = !cpuCounterSampleTables.isEmpty
        let processCountersAvailable = !processCounterSampleTables.isEmpty
        if cpuCountersAvailable {
            try validateUniqueCounterFilterIdentity(
                db, filterTable: "cpu_measure_filter"
            )
        }
        if processCountersAvailable {
            try validateUniqueCounterFilterIdentity(
                db, filterTable: "process_measure_filter"
            )
        }
        // Filter identities only become ambiguous when one physical sample
        // table serves both scopes: a row there would join to a filter row in
        // each. Separate sample tables keep the two id spaces independent, so
        // requiring disjointness then would reject a compatible database.
        let sharesSampleTable = cpuCounterSampleTables.contains {
            processCounterSampleTables.contains($0)
        }
        if sharesSampleTable {
            try validateDisjointCounterFilterIdentities(db)
        }
        let capabilities = TraceCapabilities(
            cpuScheduling: schedulingAvailable,
            threadStates: threadStatesAvailable,
            namedSlices: namedSlicesAvailable,
            cpuCounters: cpuCountersAvailable,
            processCounters: processCountersAvailable
        )
        let eventSourceCountsAvailable = hasCompatibleTable(
            "stat",
            columns: [
                .text("event_name"), .text("stat_type"), .integer("count"),
                .text("source"),
            ],
            in: columnsByTable
        )

        let range = try traceRange(db)
        try validateRequiredIdentities(db)
        try validateRequiredRelationships(db)
        let evidence = try qualityEvidence(
            db,
            range: range,
            columnsByTable: columnsByTable
        )
        // A counter source that could not be decided within the budget is a
        // reported degradation, not a silent one.
        let dataQuality =
            counterSourceIssues.isEmpty
            ? evidence
            : TraceDataQuality(issues: evidence.issues + counterSourceIssues)

        return Validation(
            capabilities: capabilities,
            schemaFingerprint: fingerprint(of: columnsByTable),
            traceStartTs: range.start,
            traceEndTs: range.end,
            durationNs: range.duration,
            dataQuality: dataQuality,
            eventSourceCountsAvailable: eventSourceCountsAvailable,
            cpuCounterSampleTables: cpuCounterSampleTables,
            processCounterSampleTables: processCounterSampleTables
        )
    }

    private static func hasCompatibleTable(
        _ name: String,
        columns required: [RequiredColumn],
        in columnsByTable: [String: [TraceDatabase.ColumnInfo]]
    ) -> Bool {
        guard let columns = columnsByTable[name] else { return false }
        let columnsByName = Dictionary(uniqueKeysWithValues: columns.map { ($0.name, $0) })
        return required.allSatisfy { requiredColumn in
            guard let actual = columnsByName[requiredColumn.name] else { return false }
            return DeclaredAffinity(declaredType: actual.type) == requiredColumn.affinity
        }
    }

    private static func hasRows(_ db: TraceDatabase, table: String) throws -> Bool {
        guard TraceDatabase.isSafeIdentifier(table) else { return false }
        return try db.query(
            "SELECT 1 FROM \(table) LIMIT 1",
            stage: .validating,
            observesTaskCancellation: true
        ) { _ in true }.isEmpty == false
    }

    private static func hasCompatibleRows(
        _ db: TraceDatabase,
        table: String,
        columns: [RequiredColumn],
        in columnsByTable: [String: [TraceDatabase.ColumnInfo]]
    ) throws -> Bool {
        guard hasCompatibleTable(table, columns: columns, in: columnsByTable) else {
            return false
        }
        return try hasRows(db, table: table)
    }

    /// Outcome of probing one counter sample source.
    ///
    /// ``unproven`` is distinct from ``absent`` on purpose. "Absent" is a fact
    /// about the database; "unproven" is a fact about the probe, and the two
    /// must not be confused when the result is reported.
    private enum CounterSourceProbe {
        case proven
        case absent
        case unproven
    }

    /// Counter capability requires an actual relationship, not merely two
    /// non-empty tables. The VM budget bounds adversarial work without making
    /// capability depend on whichever rows SQLite happens to return in the
    /// first 1,024 physical records.
    ///
    /// Exceeding the budget yields ``CounterSourceProbe/unproven`` rather than
    /// an error. Proving a *negative* over an unindexed sample table is linear
    /// in its row count and cannot early-exit, so a database whose `measure`
    /// table simply has nothing to do with `process_measure_filter` costs the
    /// full scan to rule out — the pinned upstream `pbreader.htrace` fixture is
    /// exactly that shape (58 540 `measure` rows, zero of them related). Making
    /// that fatal would refuse to open a valid trace over an *optional*
    /// capability, which AT-DB-004's optional semantics rule out. The caller
    /// records the unproven relationship as a data-quality issue so the
    /// degradation is visible instead of silent.
    private static func probeCounterSource(
        _ db: TraceDatabase,
        sampleTable: CounterSampleTable,
        filterTable: String,
        scopeColumn: RequiredColumn,
        in columnsByTable: [String: [TraceDatabase.ColumnInfo]]
    ) throws -> CounterSourceProbe {
        guard TraceDatabase.isSafeIdentifier(filterTable),
            hasCompatibleTable(
                sampleTable.rawValue, columns: measureColumns, in: columnsByTable
            ),
            hasCompatibleTable(
                filterTable,
                columns: measureFilterColumns + [scopeColumn],
                in: columnsByTable
            )
        else {
            return .absent
        }
        do {
            // The sample table drives the join. Neither table is indexed on
            // the join column, so SQLite builds an automatic index over
            // whichever side is inner; with the filter table inner that is the
            // small one (tens of rows) instead of the sample table (tens of
            // thousands), and `LIMIT 1` stops at the first related sample.
            // Reversing this exceeds the VM budget on real traces.
            let related =
                try db.query(
                    """
                    SELECT 1
                    FROM \(sampleTable.rawValue) AS sampled_measure
                    CROSS JOIN \(filterTable) AS sampled_filter
                        ON sampled_filter.id = sampled_measure.filter_id
                    WHERE typeof(sampled_measure.filter_id) = 'integer'
                        AND typeof(sampled_filter.id) = 'integer'
                    LIMIT 1
                    """,
                    vmStepBudget: relationshipVMInstructionBudget,
                    stage: .validating,
                    observesTaskCancellation: true
                ) { _ in true }.isEmpty == false
            return related ? .proven : .absent
        } catch is TraceDatabase.VMInstructionBudgetExceeded {
            return .unproven
        }
    }

    /// Resolves which physical tables actually carry samples for one counter
    /// scope. Probing every candidate keeps capability and query agreed on the
    /// same set: a scope is available exactly when at least one source proves
    /// the relationship, and the query layer reads exactly the sources listed
    /// here.
    private static func counterSampleTables(
        _ db: TraceDatabase,
        candidates: [CounterSampleTable],
        filterTable: String,
        scopeColumn: RequiredColumn,
        in columnsByTable: [String: [TraceDatabase.ColumnInfo]],
        unprovenRelationships: inout [TraceDataQualityIssue]
    ) throws -> [CounterSampleTable] {
        var resolved: [CounterSampleTable] = []
        for candidate in candidates {
            switch try probeCounterSource(
                db,
                sampleTable: candidate,
                filterTable: filterTable,
                scopeColumn: scopeColumn,
                in: columnsByTable
            ) {
            case .proven:
                resolved.append(candidate)
            case .absent:
                continue
            case .unproven:
                unprovenRelationships.append(
                    TraceDataQualityIssue(
                        category: .probeTruncated,
                        scope: "schema.counterSource",
                        message:
                            "\(candidate.rawValue).filter_id->\(filterTable).id "
                            + "could not be decided within the validation budget; "
                            + "that source is not read"
                    )
                )
            }
        }
        return resolved
    }

    /// A measure identity must resolve to exactly one filter row. Duplicate
    /// IDs would duplicate the same EventKey and make name/unit selection
    /// depend on SQLite's plan order, so ambiguity is a schema failure.
    private static func validateUniqueCounterFilterIdentity(
        _ db: TraceDatabase,
        filterTable: String
    ) throws {
        guard TraceDatabase.isSafeIdentifier(filterTable) else { return }
        do {
            let duplicate = try db.query(
                """
                SELECT 1 FROM (
                    SELECT id FROM \(filterTable)
                    WHERE typeof(id) = 'integer'
                    GROUP BY id HAVING COUNT(*) > 1
                    LIMIT 1
                )
                """,
                vmStepBudget: relationshipVMInstructionBudget,
                stage: .validating,
                observesTaskCancellation: true
            ) { _ in true }
            guard duplicate.isEmpty else {
                throw ArkTraceError(
                    code: .traceSchemaUnsupported,
                    stage: .validating,
                    message: "Counter filter identity is ambiguous",
                    details: [
                        "reason": "duplicateFilterIdentity",
                        "table": filterTable,
                    ]
                )
            }
        } catch is TraceDatabase.VMInstructionBudgetExceeded {
            throw ArkTraceError(
                code: .traceSchemaUnsupported,
                stage: .validating,
                message: "Counter filter identity validation exceeds budget",
                details: [
                    "reason": "vmStepBudgetExceeded",
                    "relationship": "\(filterTable).id->unique",
                ]
            )
        }
    }

    private static func validateDisjointCounterFilterIdentities(
        _ db: TraceDatabase
    ) throws {
        do {
            let ambiguous = try db.query(
                """
                SELECT 1
                FROM cpu_measure_filter AS cpu
                INNER JOIN process_measure_filter AS process
                    ON cpu.id = process.id
                WHERE typeof(cpu.id) = 'integer'
                    AND typeof(process.id) = 'integer'
                LIMIT 1
                """,
                vmStepBudget: relationshipVMInstructionBudget,
                stage: .validating,
                observesTaskCancellation: true
            ) { _ in true }
            guard ambiguous.isEmpty else {
                throw ArkTraceError(
                    code: .traceSchemaUnsupported,
                    stage: .validating,
                    message: "Counter filter identity is ambiguous across scopes",
                    details: ["reason": "duplicateFilterIdentity"]
                )
            }
        } catch is TraceDatabase.VMInstructionBudgetExceeded {
            throw ArkTraceError(
                code: .traceSchemaUnsupported,
                stage: .validating,
                message: "Counter filter scope validation exceeds budget",
                details: [
                    "reason": "vmStepBudgetExceeded",
                    "relationship": "counterFilter.id->scope",
                ]
            )
        }
    }

    private static func traceRange(
        _ db: TraceDatabase
    ) throws -> (start: Int64, end: Int64, duration: Int64) {
        let rows = try db.query(
            "SELECT start_ts, end_ts FROM trace_range LIMIT 2",
            stage: .validating,
            observesTaskCancellation: true
        ) { row in
            (row.int64(0), row.int64(1))
        }
        guard rows.count == 1, let start = rows[0].0, let end = rows[0].1, end > start else {
            throw ArkTraceError(
                code: .traceDatabaseInvalid,
                stage: .validating,
                message: "trace_range must contain exactly one row with end_ts > start_ts",
                details: ["rowCount": String(rows.count)]
            )
        }
        let (duration, overflow) = end.subtractingReportingOverflow(start)
        guard !overflow, duration > 0 else {
            throw ArkTraceError(
                code: .traceDatabaseInvalid,
                stage: .validating,
                message: "trace_range duration exceeds supported Int64 nanoseconds"
            )
        }
        let effectiveStart =
            try credibleTraceStart(
                db,
                declaredStart: start,
                declaredEnd: end
            ) ?? start
        let (effectiveDuration, effectiveOverflow) = end.subtractingReportingOverflow(
            effectiveStart
        )
        guard !effectiveOverflow, effectiveDuration > 0 else {
            throw ArkTraceError(
                code: .traceDatabaseInvalid,
                stage: .validating,
                message: "effective trace range exceeds supported Int64 nanoseconds"
            )
        }
        return (effectiveStart, end, effectiveDuration)
    }

    /// TraceStreamer 4.3.7 can very occasionally decode the first few Hitrace
    /// callstack packets with a timestamp from a different clock epoch. Its
    /// exported `trace_range.start_ts` then follows that isolated value and a
    /// seconds-long capture appears to last for hours, compressing every real
    /// event into an invisible strip at the right edge of the timeline.
    ///
    /// This is deliberately a conservative, bounded correction rather than a
    /// general replacement for the upstream range. We inspect at most 1,024
    /// insertion-order timestamps from each of the three required timed event
    /// tables, require at least two independent tables to agree, and only
    /// ignore the declared start when it is both over a minute away and at
    /// least eight times farther from the consensus than the remaining trace.
    /// The existing quality probe then reports the excluded early timestamps
    /// as clamped values instead of silently hiding the parser defect.
    private static func credibleTraceStart(
        _ db: TraceDatabase,
        declaredStart: Int64,
        declaredEnd: Int64
    ) throws -> Int64? {
        let tables = ["sched_slice", "thread_state", "callstack"]
        let samplesByTable = try tables.compactMap { table -> [Int64]? in
            let values = try db.query(
                """
                SELECT ts
                FROM \(table)
                WHERE typeof(ts) = 'integer'
                LIMIT \(semanticProbeLimit)
                """,
                stage: .validating,
                observesTaskCancellation: true
            ) { $0.int64(0) }.compactMap { $0 }.filter {
                $0 >= declaredStart && $0 <= declaredEnd
            }
            return values.isEmpty ? nil : values
        }
        guard samplesByTable.count >= 2 else { return nil }

        let tableMedians = samplesByTable.map { values in
            let sorted = values.sorted()
            return sorted[sorted.count / 2]
        }.sorted()
        let anchor = tableMedians[tableMedians.count / 2]
        let (earlyGap, earlyOverflow) = anchor.subtractingReportingOverflow(declaredStart)
        let (remainingSpan, remainingOverflow) = declaredEnd.subtractingReportingOverflow(anchor)
        let minute: Int64 = 60_000_000_000
        guard !earlyOverflow, !remainingOverflow,
            earlyGap > minute, remainingSpan > 0,
            earlyGap / remainingSpan >= 8
        else { return nil }

        let (doubledSpan, doubledOverflow) = remainingSpan.multipliedReportingOverflow(by: 2)
        let lookback = doubledOverflow ? Int64.max : max(1_000_000_000, doubledSpan)
        let (proposedLowerBound, lowerOverflow) = anchor.subtractingReportingOverflow(lookback)
        let lowerBound = lowerOverflow ? declaredStart : max(declaredStart, proposedLowerBound)
        let credibleByTable = samplesByTable.compactMap { values -> [Int64]? in
            let credible = values.filter { $0 >= lowerBound && $0 <= declaredEnd }
            return credible.isEmpty ? nil : credible
        }
        guard credibleByTable.count >= 2 else { return nil }
        return credibleByTable.flatMap { $0 }.min()
    }

    /// Required identities must use SQLite's INTEGER storage class. SQLite's
    /// numeric accessors coerce NULL/TEXT/REAL (for example, `"abc"` to 0),
    /// which would merge unrelated rows into a forged identity. Validation is
    /// a bounded opening probe; every query repeats the strict storage-class
    /// check before constructing a domain key.
    private static func validateRequiredIdentities(_ db: TraceDatabase) throws {
        let probes = [
            (
                table: "process",
                predicate: "typeof(ipid) <> 'integer' OR typeof(pid) <> 'integer'"
            ),
            (
                table: "thread",
                predicate:
                    "typeof(itid) <> 'integer' OR typeof(tid) <> 'integer' "
                    + "OR (ipid IS NOT NULL AND typeof(ipid) <> 'integer')"
            ),
            (
                table: "sched_slice",
                predicate:
                    "typeof(id) <> 'integer' "
                    + "OR (itid IS NOT NULL AND typeof(itid) <> 'integer') "
                    + "OR (ipid IS NOT NULL AND typeof(ipid) <> 'integer')"
            ),
            (
                table: "thread_state",
                predicate:
                    "typeof(id) <> 'integer' "
                    + "OR (itid IS NOT NULL AND typeof(itid) <> 'integer')"
            ),
            (
                table: "callstack",
                predicate: "typeof(id) <> 'integer' OR typeof(callid) <> 'integer'"
            ),
        ]
        for probe in probes {
            let invalid = try db.query(
                """
                SELECT 1 FROM (
                    SELECT * FROM \(probe.table)
                    LIMIT \(semanticProbeLimit) OFFSET 0
                ) AS sampled
                WHERE \(probe.predicate)
                LIMIT 1
                """,
                stage: .validating,
                observesTaskCancellation: true
            ) { _ in true }
            guard invalid.isEmpty else {
                throw ArkTraceError(
                    code: .traceDatabaseInvalid,
                    stage: .validating,
                    message: "Required trace identity is not an SQLite INTEGER",
                    details: ["table": probe.table]
                )
            }
        }
    }

    /// Bounded probes catch broken joins early without turning every open into
    /// an unbounded referential scan. Zero is an upstream sentinel and NULL is
    /// an allowed absent reference; nonzero sampled references must resolve.
    private static func validateRequiredRelationships(_ db: TraceDatabase) throws {
        let probes = [
            (sourceTable: "thread", sourceColumn: "ipid", targetTable: "process", targetColumn: "ipid"),
            (sourceTable: "sched_slice", sourceColumn: "itid", targetTable: "thread", targetColumn: "itid"),
            (sourceTable: "sched_slice", sourceColumn: "ipid", targetTable: "process", targetColumn: "ipid"),
            (sourceTable: "thread_state", sourceColumn: "itid", targetTable: "thread", targetColumn: "itid"),
        ]
        for probe in probes {
            let relationship =
                "\(probe.sourceTable).\(probe.sourceColumn)"
                + "->\(probe.targetTable).\(probe.targetColumn)"
            let broken: [Bool]
            do {
                broken = try db.query(
                    """
                    SELECT 1
                    FROM (
                        SELECT \(probe.sourceColumn) AS identity
                        FROM \(probe.sourceTable)
                        LIMIT \(semanticProbeLimit) OFFSET 0
                    ) AS sampled
                    LEFT JOIN \(probe.targetTable) AS target
                        ON target.\(probe.targetColumn) = sampled.identity
                    WHERE typeof(sampled.identity) = 'integer'
                        AND sampled.identity <> 0
                        AND target.\(probe.targetColumn) IS NULL
                    LIMIT 1
                    """,
                    vmStepBudget: relationshipVMInstructionBudget,
                    stage: .validating,
                    observesTaskCancellation: true
                ) { _ in true }
            } catch is TraceDatabase.VMInstructionBudgetExceeded {
                throw ArkTraceError(
                    code: .traceSchemaUnsupported,
                    stage: .validating,
                    message: "Required identity relationship exceeds validation budget",
                    details: [
                        "reason": "vmStepBudgetExceeded",
                        "relationship": relationship,
                    ]
                )
            }
            guard broken.isEmpty else {
                throw ArkTraceError(
                    code: .traceSchemaUnsupported,
                    stage: .validating,
                    message: "Required trace identity relationship is broken",
                    details: ["relationship": relationship]
                )
            }
        }
    }

    private struct TimeColumn {
        let table: String
        let column: String
    }

    private struct StorageColumn {
        let table: String
        let column: String
        let expectedType: String
        let allowsNull: Bool
    }

    /// Samples at most `semanticProbeLimit` rows per time column. The warnings
    /// make safe clamping/dropping observable while keeping open-time work
    /// independent of total trace size (DESIGN §7.1, AT-QUERY-008).
    private static func qualityEvidence(
        _ db: TraceDatabase,
        range: (start: Int64, end: Int64, duration: Int64),
        columnsByTable: [String: [TraceDatabase.ColumnInfo]]
    ) throws -> TraceDataQuality {
        let candidates = [
            TimeColumn(table: "process", column: "start_ts"),
            TimeColumn(table: "process", column: "end_ts"),
            TimeColumn(table: "thread", column: "start_ts"),
            TimeColumn(table: "thread", column: "end_ts"),
            TimeColumn(table: "sched_slice", column: "ts"),
            TimeColumn(table: "sched_slice", column: "dur"),
            TimeColumn(table: "thread_state", column: "ts"),
            TimeColumn(table: "thread_state", column: "dur"),
            TimeColumn(table: "callstack", column: "ts"),
            TimeColumn(table: "callstack", column: "dur"),
            TimeColumn(table: "measure", column: "ts"),
            TimeColumn(table: "process_measure", column: "ts"),
        ]
        var issues: [TraceDataQualityIssue] = []
        func record(
            _ category: TraceDataQualityIssue.Category,
            scope: String,
            count: Int64?,
            message: String
        ) {
            issues.append(
                TraceDataQualityIssue(
                    category: category,
                    scope: scope,
                    count: count,
                    message: message
                )
            )
        }
        for candidate in candidates {
            guard
                columnsByTable[candidate.table]?.contains(where: {
                    $0.name == candidate.column
                }) == true
            else {
                continue
            }
            let result = try timeQualityProbe(db, column: candidate, range: range)
            let qualifiedName = "\(candidate.table).\(candidate.column)"
            if result.nonInteger > 0 {
                record(
                    .droppedValue,
                    scope: qualifiedName,
                    count: result.nonInteger,
                    message: "\(qualifiedName): \(result.nonInteger) sampled non-INTEGER value(s) ignored"
                )
            }
            // Negative duration is the valid open-ended sentinel from
            // AT-TIME-005. It is preserved by the shared event predicate and
            // must not be mislabeled as ignored/corrupt data.
            if candidate.column != "dur", result.beforeStart > 0 {
                record(
                    .clampedValue,
                    scope: qualifiedName,
                    count: result.beforeStart,
                    message:
                        "\(qualifiedName): \(result.beforeStart) sampled value(s) precede trace start and are clamped"
                )
            }
            if candidate.column != "dur", result.afterEnd > 0 {
                record(
                    .clampedValue,
                    scope: qualifiedName,
                    count: result.afterEnd,
                    message: "\(qualifiedName): \(result.afterEnd) sampled value(s) exceed trace end and are clamped"
                )
            }
            if result.truncated {
                record(
                    .probeTruncated,
                    scope: qualifiedName,
                    count: nil,
                    message: "\(qualifiedName): quality probe truncated after \(semanticProbeLimit) rows; "
                        + "remaining values were not inspected"
                )
            }
        }

        let storageCandidates = [
            StorageColumn(
                table: "sched_slice", column: "cpu",
                expectedType: "integer", allowsNull: false
            ),
            StorageColumn(
                table: "thread_state", column: "cpu",
                expectedType: "integer", allowsNull: true
            ),
            StorageColumn(
                table: "callstack", column: "depth",
                expectedType: "integer", allowsNull: true
            ),
            StorageColumn(
                table: "callstack", column: "parent_id",
                expectedType: "integer", allowsNull: true
            ),
            StorageColumn(
                table: "callstack", column: "cookie",
                expectedType: "integer", allowsNull: true
            ),
            StorageColumn(
                table: "measure", column: "filter_id",
                expectedType: "integer", allowsNull: false
            ),
            StorageColumn(
                table: "measure", column: "value",
                expectedType: "integer", allowsNull: false
            ),
            StorageColumn(
                table: "measure", column: "dur",
                expectedType: "integer", allowsNull: true
            ),
            // `process_measure` carries every process counter sample on a real
            // capture, where `measure` is empty. Probing only `measure` would
            // make open-time quality evidence blind to the table the queries
            // actually read (AT-DB-005, AT-QUERY-008).
            StorageColumn(
                table: "process_measure", column: "filter_id",
                expectedType: "integer", allowsNull: false
            ),
            StorageColumn(
                table: "process_measure", column: "value",
                expectedType: "integer", allowsNull: false
            ),
            StorageColumn(
                table: "process_measure", column: "dur",
                expectedType: "integer", allowsNull: true
            ),
            StorageColumn(
                table: "cpu_measure_filter", column: "id",
                expectedType: "integer", allowsNull: false
            ),
            StorageColumn(
                table: "cpu_measure_filter", column: "name",
                expectedType: "text", allowsNull: false
            ),
            StorageColumn(
                table: "cpu_measure_filter", column: "cpu",
                expectedType: "integer", allowsNull: false
            ),
            StorageColumn(
                table: "cpu_measure_filter", column: "unit",
                expectedType: "text", allowsNull: true
            ),
            StorageColumn(
                table: "process_measure_filter", column: "id",
                expectedType: "integer", allowsNull: false
            ),
            StorageColumn(
                table: "process_measure_filter", column: "name",
                expectedType: "text", allowsNull: false
            ),
            StorageColumn(
                table: "process_measure_filter", column: "ipid",
                expectedType: "integer", allowsNull: false
            ),
            StorageColumn(
                table: "process_measure_filter", column: "unit",
                expectedType: "text", allowsNull: true
            ),
            StorageColumn(
                table: "stat", column: "count",
                expectedType: "integer", allowsNull: false
            ),
            StorageColumn(
                table: "stat", column: "source",
                expectedType: "text", allowsNull: false
            ),
            StorageColumn(
                table: "stat", column: "event_name",
                expectedType: "text", allowsNull: false
            ),
            StorageColumn(
                table: "stat", column: "stat_type",
                expectedType: "text", allowsNull: false
            ),
        ]
        for candidate in storageCandidates {
            guard
                columnsByTable[candidate.table]?.contains(where: {
                    $0.name == candidate.column
                }) == true
            else { continue }
            let result = try storageQualityProbe(db, column: candidate)
            let qualifiedName = "\(candidate.table).\(candidate.column)"
            if result.incompatible > 0 {
                record(
                    .droppedValue,
                    scope: qualifiedName,
                    count: result.incompatible,
                    message: "\(qualifiedName): \(result.incompatible) sampled incompatible storage value(s) ignored"
                )
            }
            if result.truncated {
                record(
                    .probeTruncated,
                    scope: qualifiedName,
                    count: nil,
                    message: "\(qualifiedName): quality probe truncated after \(semanticProbeLimit) rows; "
                        + "remaining values were not inspected"
                )
            }
        }
        // Optional stat schemas may omit source/name. The specialized probe
        // reads all four columns; missing ones disable it rather than turning
        // an otherwise compatible trace into a SQL preparation failure.
        if ["stat_type", "count", "source", "event_name"].allSatisfy({ name in
            columnsByTable["stat"]?.contains(where: { $0.name == name }) == true
        }) {
            let result = try statQualityProbe(db)
            if result.nonReceived > 0 {
                record(
                    .droppedValue,
                    scope: "stat.stat_type",
                    count: result.nonReceived,
                    message:
                        "stat.stat_type: \(result.nonReceived) sampled non-received row(s) excluded from event counts"
                )
            }
            if result.negativeCount > 0 {
                record(
                    .invalidValue,
                    scope: "stat.count",
                    count: result.negativeCount,
                    message: "stat.count: \(result.negativeCount) sampled negative value(s) excluded from event counts"
                )
            }
            if result.invalidSourceLength > 0 {
                record(
                    .invalidValue,
                    scope: "stat.source",
                    count: result.invalidSourceLength,
                    message:
                        "stat.source: \(result.invalidSourceLength) sampled empty or oversized value(s) excluded from event counts"
                )
            }
            if result.invalidEventNameLength > 0 {
                record(
                    .invalidValue,
                    scope: "stat.event_name",
                    count: result.invalidEventNameLength,
                    message:
                        "stat.event_name: \(result.invalidEventNameLength) sampled oversized value(s) excluded from event counts"
                )
            }
            if result.truncated {
                record(
                    .probeTruncated,
                    scope: "stat",
                    count: nil,
                    message:
                        "stat quality probe truncated after \(semanticProbeLimit) rows; remaining values were not inspected"
                )
            }
        }
        return TraceDataQuality(issues: issues)
    }

    private static func storageQualityProbe(
        _ db: TraceDatabase,
        column: StorageColumn
    ) throws -> (incompatible: Int64, truncated: Bool) {
        let allowedNull = column.allowsNull ? " OR typeof(value) = 'null'" : ""
        let rows = try db.query(
            """
            SELECT COUNT(*), COALESCE(SUM(CASE
                WHEN NOT (typeof(value) = ?\(allowedNull)) THEN 1 ELSE 0 END), 0)
            FROM (
                SELECT \(column.column) AS value FROM \(column.table)
                LIMIT \(semanticProbeLimit + 1) OFFSET 0
            ) AS sampled
            """,
            bindings: [.text(column.expectedType)],
            stage: .validating,
            observesTaskCancellation: true
        ) { row in (row.int64(0) ?? 0, row.int64(1) ?? 0) }
        let counts = rows[0]
        return (min(counts.1, Int64(semanticProbeLimit)), counts.0 > semanticProbeLimit)
    }

    private static func statQualityProbe(
        _ db: TraceDatabase
    ) throws -> (
        nonReceived: Int64,
        negativeCount: Int64,
        invalidSourceLength: Int64,
        invalidEventNameLength: Int64,
        truncated: Bool
    ) {
        let rows = try db.query(
            """
            SELECT COUNT(*),
                COALESCE(SUM(CASE WHEN typeof(stat_type) = 'text'
                    AND stat_type <> 'received' THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN typeof(count) = 'integer'
                    AND count < 0 THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN typeof(source) = 'text'
                    AND length(CAST(source AS BLOB)) NOT BETWEEN 1 AND 256
                    THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN typeof(event_name) = 'text'
                    AND length(CAST(event_name AS BLOB)) > 256
                    THEN 1 ELSE 0 END), 0)
            FROM (
                SELECT stat_type, count, source, event_name FROM stat
                LIMIT \(semanticProbeLimit + 1) OFFSET 0
            ) AS sampled
            """,
            stage: .validating,
            observesTaskCancellation: true
        ) { row in
            (
                row.int64(0) ?? 0, row.int64(1) ?? 0, row.int64(2) ?? 0,
                row.int64(3) ?? 0, row.int64(4) ?? 0
            )
        }
        let counts = rows[0]
        let cap = Int64(semanticProbeLimit)
        return (
            min(counts.1, cap), min(counts.2, cap), min(counts.3, cap),
            min(counts.4, cap), counts.0 > cap
        )
    }

    private static func timeQualityProbe(
        _ db: TraceDatabase,
        column: TimeColumn,
        range: (start: Int64, end: Int64, duration: Int64)
    ) throws -> (
        nonInteger: Int64,
        beforeStart: Int64,
        afterEnd: Int64,
        truncated: Bool
    ) {
        let isDuration = column.column == "dur"
        let lowerBound: Int64 = isDuration ? 0 : range.start
        let upperBound: Int64 = isDuration ? .max : range.end
        let rows = try db.query(
            """
            SELECT
                COUNT(*),
                COALESCE(SUM(CASE
                    WHEN typeof(value) NOT IN ('integer', 'null') THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE
                    WHEN typeof(value) = 'integer' AND value < ? THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE
                    WHEN typeof(value) = 'integer' AND value > ? THEN 1 ELSE 0 END), 0)
            FROM (
                SELECT \(column.column) AS value
                FROM \(column.table)
                LIMIT \(semanticProbeLimit + 1) OFFSET 0
            ) AS sampled
            """,
            bindings: [.int64(lowerBound), .int64(upperBound)],
            stage: .validating,
            observesTaskCancellation: true
        ) { row in
            (
                row.int64(0) ?? 0,
                row.int64(1) ?? 0,
                row.int64(2) ?? 0,
                row.int64(3) ?? 0
            )
        }
        let counts = rows[0]
        let cap = Int64(semanticProbeLimit)
        return (
            min(counts.1, cap),
            min(counts.2, cap),
            min(counts.3, cap),
            counts.0 > cap
        )
    }

    /// Fingerprint over sorted table/column/type/notnull/pk descriptions
    /// (DESIGN §9.1). Every variable-length UTF-8 field carries an unsigned
    /// 64-bit length, so legal delimiter/newline bytes cannot create the same
    /// preimage for different schemas. Additive upstream columns produce a
    /// new fingerprint but remain capability-compatible.
    private static func fingerprint(
        of columnsByTable: [String: [TraceDatabase.ColumnInfo]]
    ) -> String {
        let records =
            columnsByTable
            .flatMap { table, columns in
                columns.map { column in
                    var record = Data()
                    appendLengthPrefixedUTF8(table, to: &record)
                    appendLengthPrefixedUTF8(column.name, to: &record)
                    appendLengthPrefixedUTF8(column.type, to: &record)
                    record.append(column.notNull ? 1 : 0)
                    appendUInt64(UInt64(column.primaryKeyIndex), to: &record)
                    if column.hiddenKind != 0 {
                        // Preserve the locked v2 fingerprint for ordinary
                        // columns while making hidden/generated kinds part of
                        // the uniquely length-delimited record.
                        record.append(0x48)
                        appendUInt64(UInt64(column.hiddenKind), to: &record)
                    }
                    return record
                }
            }
            .sorted { $0.lexicographicallyPrecedes($1) }

        var preimage = Data("ArkTraceSchemaFingerprint".utf8)
        preimage.append(0)
        preimage.append(2)
        appendUInt64(UInt64(records.count), to: &preimage)
        for record in records {
            appendUInt64(UInt64(record.count), to: &preimage)
            preimage.append(record)
        }
        let digest = SHA256.hash(data: preimage)
        return digest.lowercaseHexString()
    }

    private static func appendLengthPrefixedUTF8(_ value: String, to data: inout Data) {
        let bytes = Data(value.utf8)
        appendUInt64(UInt64(bytes.count), to: &data)
        data.append(bytes)
    }

    private static func appendUInt64(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }
}
