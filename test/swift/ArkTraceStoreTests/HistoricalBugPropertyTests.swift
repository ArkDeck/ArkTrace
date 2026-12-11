import ArkTraceCore
import Foundation
import XCTest

@testable import ArkTraceStore

/// Deterministic property-based regression suite covering historical bug fixes
/// in `ArkTraceStore`:
/// - `d733adf`: `summaryFacts` NULL `start_ts` preserves directory counts; range-scoped
///   event counts filter in SQL rather than capping on an out-of-range prefix.
/// - `7f0d635`: Counter data-quality issues name the physical table (`measure.*` vs
///   `process_measure.*`), and every emitted scope stays in `machineAllowed`.
/// - `b1d0ec7`: `counterSeries(_:)` discovers quiet series past a busy series page limit.
/// - `ed79496`: `slices(includesArgumentSet: true)` preserves exact `argSetID`s, and
///   `cpuSlices` counts invalid `process.name`/`thread.name` values once (never doubled).
/// - `7a0d9bc`: Density buckets conserve `eventCount` and resolve dominant identity
///   across negative/zero/positive `ipid` values.
/// - `3c048b3`: `TraceSchemaAdapter.validate` observes pre-cancelled tasks.
final class HistoricalBugPropertyTests: XCTestCase {
    private struct SplitMix64 {
        var state: UInt64
        init(seed: UInt64) { self.state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func nextInt(in range: ClosedRange<Int>) -> Int {
            let span = UInt64(range.upperBound - range.lowerBound) + 1
            return range.lowerBound + Int(next() % span)
        }
    }

    private static let dummyParser = TraceParserIdentity(
        name: "trace_streamer",
        reportedVersion: "4.3.7",
        binarySHA256: String(repeating: "a", count: 64),
        upstreamRepository: "https://example.invalid/repo",
        upstreamRevision: String(repeating: "b", count: 40),
        architecture: "arm64",
        adapterVersion: "1",
        buildRecipeVersion: "1"
    )

    private static let dummySource = TraceSourceDescriptor(
        traceSHA256: String(repeating: "c", count: 64),
        sourceByteCount: 128
    )

    private func makePreparedRepository(sql: String) throws -> (SQLiteTraceRepository, URL) {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-prop-store-\(UUID().uuidString).sqlite")
        do {
            let db = try TraceDatabase(url: url, readOnly: false)
            try db.execute(sql)
        }
        _ = try TraceDatabaseStagingPreparer.prepare(databaseURL: url)
        let repo = try SQLiteTraceRepository(
            databaseURL: url,
            parser: Self.dummyParser,
            source: Self.dummySource
        )
        return (repo, url)
    }

    /// Commit `d733adf`: Across randomized process tables with NULL `start_ts` rows
    /// and randomized out-of-range prefix events before the target range, `summaryFacts`
    /// never collapses `processCount` to 0 and counts in-range slices accurately past
    /// any out-of-range prefix.
    func testPropertySummaryFactsPreservesNullStartProcessesAndFiltersRangeInSQL() async throws {
        var rng = SplitMix64(seed: 0xD733_ADF0)

        for trial in 0..<12 {
            let nullStartCount = rng.nextInt(in: 1...8)
            let boundedCount = rng.nextInt(in: 1...6)
            let prefixSlices = rng.nextInt(in: 15...40)
            let insideSlices = rng.nextInt(in: 1...12)

            var sql = """
                CREATE TABLE trace_range (start_ts INTEGER, end_ts INTEGER);
                INSERT INTO trace_range VALUES (1000, 10000);
                CREATE TABLE process (ipid INTEGER, pid INTEGER, name TEXT, start_ts INTEGER, end_ts INTEGER);
                CREATE TABLE thread (itid INTEGER, tid INTEGER, name TEXT, start_ts INTEGER, end_ts INTEGER, ipid INTEGER);
                CREATE TABLE sched_slice (id INTEGER, ts INTEGER, dur INTEGER, cpu INTEGER, itid INTEGER, ipid INTEGER);
                CREATE TABLE thread_state (id INTEGER, ts INTEGER, dur INTEGER, cpu INTEGER, itid INTEGER, state TEXT);
                CREATE TABLE callstack (id INTEGER, ts INTEGER, dur INTEGER, callid INTEGER, name TEXT);
                """
            for i in 1...nullStartCount {
                sql += "INSERT INTO process VALUES (\(i), \(100 + i), 'null-start-\(i)', NULL, NULL);\n"
            }
            for i in 1...boundedCount {
                let ipid = nullStartCount + i
                sql += "INSERT INTO process VALUES (\(ipid), \(200 + i), 'bounded-\(i)', 1500, 8000);\n"
            }
            sql += "INSERT INTO thread VALUES (1, 101, 'main', 1000, 10000, 1);\n"
            // Out-of-range prefix slices strictly before [5000, 7000) (trace-relative: [4000, 6000)).
            for i in 1...prefixSlices {
                sql += "INSERT INTO sched_slice VALUES (\(i), \(1100 + i * 10), 5, 0, 1, 1);\n"
            }
            // In-range slices strictly inside [5000, 7000) raw (i.e. [4000, 6000) relative).
            for i in 1...insideSlices {
                let id = prefixSlices + i
                sql += "INSERT INTO sched_slice VALUES (\(id), \(5000 + i * 50), 20, \(i % 4), 1, 1);\n"
            }

            let (repo, url) = try makePreparedRepository(sql: sql)
            defer { try? FileManager.default.removeItem(at: url) }

            let queryRange = try TraceTimeRange.query(startNs: 4_000, endNs: 6_000)
            let facts = try await repo.summaryFacts(
                try TraceSummaryQuery(
                    range: queryRange,
                    maximumRowsPerSection: 100,
                    maximumEventsPerSection: 10,  // Deliberately smaller than `prefixSlices`!
                    deadline: .now.advanced(by: .seconds(5))
                )
            )
            XCTAssertEqual(
                facts.processCount.value, Int64(nullStartCount + boundedCount),
                "trial \(trial): NULL start_ts rows must remain counted in summaryFacts"
            )
            let expectedCapped = Int64(min(insideSlices, 10))
            XCTAssertEqual(
                facts.cpuSliceCount?.value, expectedCapped,
                "trial \(trial): range-scoped count must filter in SQL rather than exhausting budget on prefix"
            )
        }
    }

    /// Commits `7f0d635` & `b1d0ec7`: `counterSeries(_:)` discovers all quiet series
    /// regardless of how many samples a busy series emits, and invalid rows in
    /// `process_measure` vs `measure` tag quality issues with the exact physical table
    /// name inside `TraceDataQualityScope.machineAllowed`.
    func testPropertyCounterSeriesDiscoveryAndPhysicalTableQualityScopes() async throws {
        var rng = SplitMix64(seed: 0xB1D0_EC70)

        for trial in 0..<10 {
            let busySamples = rng.nextInt(in: 20...60)
            let quietSeriesCount = rng.nextInt(in: 2...6)
            let useProcessMeasure = (trial % 2 == 0)

            var sql = """
                CREATE TABLE trace_range (start_ts INTEGER, end_ts INTEGER);
                INSERT INTO trace_range VALUES (1000, 10000);
                CREATE TABLE process (ipid INTEGER, pid INTEGER, name TEXT, start_ts INTEGER, end_ts INTEGER);
                INSERT INTO process VALUES (1, 100, 'app', 1000, 10000);
                CREATE TABLE thread (itid INTEGER, tid INTEGER, name TEXT, start_ts INTEGER, end_ts INTEGER, ipid INTEGER);
                INSERT INTO thread VALUES (1, 100, 'main', 1000, 10000, 1);
                CREATE TABLE sched_slice (id INTEGER, ts INTEGER, dur INTEGER, cpu INTEGER, itid INTEGER, ipid INTEGER);
                INSERT INTO sched_slice VALUES (1, 1100, 100, 0, 1, 1);
                CREATE TABLE thread_state (id INTEGER, ts INTEGER, dur INTEGER, cpu INTEGER, itid INTEGER, state TEXT);
                CREATE TABLE callstack (id INTEGER, ts INTEGER, dur INTEGER, callid INTEGER, name TEXT);
                CREATE TABLE cpu_measure_filter (id INTEGER, name TEXT, cpu INTEGER);
                CREATE TABLE process_measure_filter (id INTEGER, name TEXT, ipid INTEGER);
                CREATE TABLE measure (ts INTEGER, value INTEGER, filter_id INTEGER);
                """
            if useProcessMeasure {
                sql += "CREATE TABLE process_measure (ts INTEGER, value INTEGER, filter_id INTEGER);\n"
            }
            let tableName = useProcessMeasure ? "process_measure" : "measure"
            let filterTable = useProcessMeasure ? "process_measure_filter" : "cpu_measure_filter"
            let targetCol = useProcessMeasure ? "1" : "0"
            // Filter 1 is busy; filters 2...(1+quietSeriesCount) are quiet.
            sql += "INSERT INTO \(filterTable) VALUES (1, 'busy', \(targetCol));\n"
            for q in 1...quietSeriesCount {
                sql += "INSERT INTO \(filterTable) VALUES (\(1 + q), 'quiet-\(q)', \(targetCol));\n"
            }
            for i in 0..<busySamples {
                sql += "INSERT INTO \(tableName) VALUES (\(1100 + i * 10), \(i), 1);\n"
            }
            for q in 1...quietSeriesCount {
                sql += "INSERT INTO \(tableName) VALUES (\(5000 + q * 10), \(q), \(1 + q));\n"
            }
            // Inject one invalid value row (TEXT in value column) into the active physical table.
            sql += "INSERT INTO \(tableName) VALUES (6000, 'bad-value', 1);\n"

            let (repo, url) = try makePreparedRepository(sql: sql)
            defer { try? FileManager.default.removeItem(at: url) }

            let range = try TraceTimeRange.query(startNs: 0, endNs: 9_000)
            let discovered = try await repo.counterSeries(
                try CounterSeriesQuery(range: range, limit: 100, deadline: .now.advanced(by: .seconds(5)))
            )
            XCTAssertEqual(
                discovered.items.count, 1 + quietSeriesCount,
                "trial \(trial): counterSeries must discover all quiet series regardless of busy sample count"
            )

            let samples = try await repo.counters(
                CounterQuery(range: range, limit: 200, deadline: .now.advanced(by: .seconds(5)))
            )
            let expectedScope = "\(tableName).value"
            XCTAssertTrue(
                samples.dataQuality.issues.contains { $0.scope == expectedScope },
                "trial \(trial): invalid value in \(tableName) must report scope \(expectedScope), got \(samples.dataQuality.issues)"
            )
            for issue in samples.dataQuality.issues {
                if let scope = issue.scope {
                    XCTAssertTrue(
                        TraceDataQualityScope.machineAllowed.contains(scope),
                        "trial \(trial): emitted scope \(scope) must belong to machineAllowed"
                    )
                }
            }
        }
    }

    /// Commit `ed79496` & `7a0d9bc`: `slices(includesArgumentSet: true)` preserves exact
    /// `argSetID`s, `cpuSlices` counts invalid joined `process.name`/`thread.name` values
    /// exactly once per row, and density buckets conserve total `eventCount` across
    /// negative/zero/positive `ipid`s.
    func testPropertyArgSetRoundTripSingleInvalidNameCountAndDensityConservation() async throws {
        var rng = SplitMix64(seed: 0xED79_4960)

        for trial in 0..<10 {
            let sliceCount = rng.nextInt(in: 4...12)
            let invalidSchedRows = rng.nextInt(in: 2...8)
            var expectedArgSetByRow: [Int64: Int64?] = [:]

            var sql = """
                CREATE TABLE trace_range (start_ts INTEGER, end_ts INTEGER);
                INSERT INTO trace_range VALUES (1000, 10000);
                CREATE TABLE process (ipid INTEGER, pid INTEGER, name TEXT, start_ts INTEGER, end_ts INTEGER);
                INSERT INTO process VALUES (-2, 200, 'neg-proc', 1000, 10000);
                INSERT INTO process VALUES (0, 0, 'swapper', 1000, 10000);
                INSERT INTO process VALUES (1, 100, X'deadbeef', 1000, 10000);
                CREATE TABLE thread (itid INTEGER, tid INTEGER, name TEXT, start_ts INTEGER, end_ts INTEGER, ipid INTEGER);
                INSERT INTO thread VALUES (1, 100, X'cafe', 1000, 10000, 1);
                INSERT INTO thread VALUES (2, 200, 'neg-thread', 1000, 10000, -2);
                CREATE TABLE sched_slice (id INTEGER, ts INTEGER, dur INTEGER, cpu INTEGER, itid INTEGER, ipid INTEGER);
                CREATE TABLE thread_state (id INTEGER, ts INTEGER, dur INTEGER, cpu INTEGER, itid INTEGER, state TEXT);
                CREATE TABLE callstack (id INTEGER, ts INTEGER, dur INTEGER, callid INTEGER, name TEXT, argsetid INTEGER);
                """
            for i in 1...invalidSchedRows {
                sql += "INSERT INTO sched_slice VALUES (\(i), \(1100 + i * 20), 10, 0, 1, 1);\n"
            }
            // Add valid rows with negative ipid to verify density conservation.
            sql += "INSERT INTO sched_slice VALUES (100, 3000, 500, 0, 2, -2);\n"
            for i in 1...sliceCount {
                let rowID = Int64(i)
                let argSetID: Int64? = (rng.next() % 2 == 0) ? Int64(rng.nextInt(in: 1...500)) : nil
                expectedArgSetByRow[rowID] = argSetID
                let argSQL = argSetID.map(String.init) ?? "NULL"
                sql += "INSERT INTO callstack VALUES (\(rowID), \(1200 + i * 30), 15, 1, 'fn-\(i)', \(argSQL));\n"
            }

            let (repo, url) = try makePreparedRepository(sql: sql)
            defer { try? FileManager.default.removeItem(at: url) }

            let range = try TraceTimeRange.query(startNs: 0, endNs: 9_000)
            let withArgs = try await repo.slices(
                TraceSliceQuery(
                    range: range, includesArgumentSet: true, limit: 100, deadline: .now.advanced(by: .seconds(5)))
            )
            let withoutArgs = try await repo.slices(
                TraceSliceQuery(
                    range: range, includesArgumentSet: false, limit: 100, deadline: .now.advanced(by: .seconds(5)))
            )
            XCTAssertEqual(withArgs.items.count, sliceCount)
            for slice in withArgs.items {
                XCTAssertEqual(slice.argSetID, expectedArgSetByRow[slice.key.rowID] ?? nil, "trial \(trial)")
            }
            for slice in withoutArgs.items {
                XCTAssertNil(slice.argSetID, "trial \(trial): includesArgumentSet=false must omit argSetID")
            }

            let cpus = try await repo.cpuSlices(
                CpuSliceQuery(range: range, cpu: 0, limit: 100, deadline: .now.advanced(by: .seconds(5)))
            )
            let droppedIssues = cpus.dataQuality.issues.filter {
                $0.category == .droppedValue && $0.scope == "sched_slice.value"
            }
            // Each of the `invalidSchedRows` has 1 invalid `p.name` + 1 invalid `t.name` = 2
            // dropped values per row (before `ed79496` they were double-counted to 4 per row).
            XCTAssertEqual(
                droppedIssues.reduce(Int64(0)) { $0 + ($1.count ?? 0) }, Int64(invalidSchedRows * 2),
                "trial \(trial): invalid p.name and t.name must each be counted once per row, never doubled"
            )

            let density = try await repo.density(
                try TraceDensityQuery(
                    range: range, source: .cpu(0), bucketCount: 16, deadline: .now.advanced(by: .seconds(5)))
            )
            let bucketSum = density.buckets.reduce(Int64(0)) { $0 + $1.eventCount }
            XCTAssertEqual(
                bucketSum, Int64(invalidSchedRows + 1), "trial \(trial): density buckets must conserve eventCount")
        }
    }

    /// Commit `3c94984`: `TraceEventIntersection.intersects` matches arbitrary-precision
    /// `Int128` half-open interval math across 1,000 random & extreme signed `Int64`
    /// values (including `Int64.min`, `Int64.max`, instant `dur == 0`, open-ended `dur < 0`)
    /// with zero overflow traps.
    func testPropertyEventIntersectionMatchesExactInt128Semantics() {
        var rng = SplitMix64(seed: 0x3C94_9840)
        let specials: [Int64] = [.min, .min + 1, -1_000_000, -2, -1, 0, 1, 2, 1_000_000, .max - 1, .max]
        func nextBoundary() -> Int64 {
            if rng.next() % 3 == 0 {
                return specials[Int(rng.next() % UInt64(specials.count))]
            }
            return Int64(bitPattern: rng.next())
        }
        for trial in 0..<1_000 {
            let ts = nextBoundary()
            let dur = nextBoundary()
            let qs = nextBoundary()
            let qe = nextBoundary()
            let te = nextBoundary()
            let actual = TraceEventIntersection.intersects(
                eventStartNs: ts, durationNs: dur, queryStartNs: qs, queryEndNs: qe, traceEndNs: te
            )
            let ts128 = Int128(ts), dur128 = Int128(dur)
            let qs128 = Int128(qs), qe128 = Int128(qe), te128 = Int128(te)
            let expected: Bool
            if qs128 >= qe128 {
                expected = false
            } else if dur128 < 0 {
                expected = ts128 < qe128 && te128 > qs128
            } else if dur128 == 0 {
                expected = qs128 <= ts128 && ts128 < qe128
            } else {
                expected = ts128 < qe128 && (ts128 + dur128) > qs128
            }
            XCTAssertEqual(actual, expected, "trial \(trial): ts=\(ts) dur=\(dur) q=[\(qs),\(qe)) te=\(te)")
        }
    }

    /// Commit `3c048b3`: Pre-cancelled schema validation always fails with cancellation
    /// rather than completing successfully.
    func testPropertySchemaValidationObservesCancellation() async throws {
        let sql = """
            CREATE TABLE trace_range (start_ts INTEGER, end_ts INTEGER);
            INSERT INTO trace_range VALUES (1000, 2000);
            CREATE TABLE process (ipid INTEGER, pid INTEGER, name TEXT, start_ts INTEGER, end_ts INTEGER);
            INSERT INTO process VALUES (1, 100, 'p', 1000, 2000);
            CREATE TABLE thread (itid INTEGER, tid INTEGER, name TEXT, start_ts INTEGER, end_ts INTEGER, ipid INTEGER);
            INSERT INTO thread VALUES (1, 100, 't', 1000, 2000, 1);
            CREATE TABLE sched_slice (id INTEGER, ts INTEGER, dur INTEGER, cpu INTEGER, itid INTEGER, ipid INTEGER);
            INSERT INTO sched_slice VALUES (1, 1100, 100, 0, 1, 1);
            """
        let url = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-prop-cancel-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let db = try TraceDatabase(url: url, readOnly: false)
            try db.execute(sql)
        }
        let guaranteed = Task<Bool, Never> {
            try? await Task.sleep(for: .seconds(10))
            guard Task.isCancelled else { return false }
            do {
                let db = try TraceDatabase(url: url, readOnly: true)
                _ = try TraceSchemaAdapter.validate(db)
                return false
            } catch is CancellationError {
                return true
            } catch let error as ArkTraceError where error.code == .cancelled {
                return true
            } catch {
                return false
            }
        }
        guaranteed.cancel()
        let observedCancel = await guaranteed.value
        XCTAssertTrue(observedCancel, "Pre-cancelled TraceSchemaAdapter.validate must throw cancellation")
    }
}
