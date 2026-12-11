import ArkTraceAnalysis
import ArkTraceCore
import XCTest

/// Deterministic property-based regression suite covering historical bug fixes
/// in `ArkTraceAnalysis`:
/// - `3c94984`: `TraceViewerSearchEngine` strict total ordering with missing
///   identity (`nil`) ordered strictly before `Int64.min` and permutation invariance.
/// - `d733adf` / `a14bc14`: Agreement between `TraceRangeAnalysisEngine` and
///   `TraceDeterministicAnalysisEngine` on thread state distribution, per-CPU
///   thread split summation, and bounded repeatability.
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
        mutating func shuffled<T>(_ input: [T]) -> [T] {
            var copy = input
            guard copy.count > 1 else { return copy }
            for i in stride(from: copy.count - 1, through: 1, by: -1) {
                let j = nextInt(in: 0...i)
                copy.swapAt(i, j)
            }
            return copy
        }
    }

    private actor SyntheticRepository: TraceRepositoryProtocol {
        let traceMetadata: TraceMetadata
        let processRows: [TraceProcess]
        let threadRows: [TraceThread]
        let cpuRows: [CpuSlice]
        let stateRows: [ThreadStateInterval]
        let sliceRows: [TraceSlice]

        init(
            processes: [TraceProcess] = [],
            threads: [TraceThread] = [],
            cpuSlices: [CpuSlice] = [],
            threadStates: [ThreadStateInterval] = [],
            slices: [TraceSlice] = []
        ) {
            traceMetadata = TraceMetadata(
                traceSHA256: String(repeating: "a", count: 64),
                sourceByteCount: 1,
                durationNs: 10_000,
                sourceFormat: "htrace",
                parser: TraceParserIdentity(
                    name: "parser", reportedVersion: "1",
                    binarySHA256: String(repeating: "b", count: 64),
                    upstreamRepository: "https://example.invalid/repo",
                    upstreamRevision: String(repeating: "c", count: 40),
                    architecture: "arm64", adapterVersion: "1", buildRecipeVersion: "1"
                ),
                schemaFingerprint: String(repeating: "d", count: 64),
                capabilities: TraceCapabilities(
                    cpuScheduling: true, threadStates: true, namedSlices: true,
                    cpuCounters: false, processCounters: false
                ),
                dataQuality: TraceDataQuality()
            )
            processRows = processes
            threadRows = threads
            cpuRows = cpuSlices
            stateRows = threadStates
            sliceRows = slices
        }

        func metadata() async throws -> TraceMetadata { traceMetadata }
        func cpuCatalog(_ query: TraceCPUCatalogQuery) async throws -> TraceCPUCatalog { .unavailable }

        func processes(_ query: ProcessQuery) async throws -> BoundedPage<TraceProcess> {
            let filtered = processRows.filter {
                (query.processKey == nil || $0.key == query.processKey)
                    && (query.pid == nil || $0.pid == query.pid)
                    && Self.matches($0.name, query.name, query.nameMatch)
            }
            return BoundedPage(items: Array(filtered.prefix(query.limit)), truncated: filtered.count > query.limit)
        }

        func threads(_ query: ThreadQuery) async throws -> BoundedPage<TraceThread> {
            let filtered = threadRows.filter {
                (query.threadKey == nil || $0.key == query.threadKey)
                    && (query.processKey == nil || $0.processKey == query.processKey)
                    && (query.tid == nil || $0.tid == query.tid)
                    && (query.pid == nil || $0.pid == query.pid)
                    && Self.matches($0.name, query.name, query.nameMatch)
            }
            return BoundedPage(items: Array(filtered.prefix(query.limit)), truncated: filtered.count > query.limit)
        }

        func cpuSlices(_ query: CpuSliceQuery) async throws -> TraceEventPage<CpuSlice> {
            let filtered = cpuRows.filter { $0.range.intersects(query: query.range) }
            return TraceEventPage(items: Array(filtered.prefix(query.limit)), truncated: filtered.count > query.limit)
        }

        func threadStates(_ query: ThreadStateQuery) async throws -> TraceEventPage<ThreadStateInterval> {
            let filtered = stateRows.filter { $0.range.intersects(query: query.range) }
            return TraceEventPage(items: Array(filtered.prefix(query.limit)), truncated: filtered.count > query.limit)
        }

        func slices(_ query: TraceSliceQuery) async throws -> TraceEventPage<TraceSlice> {
            let filtered = sliceRows.filter { slice in
                guard slice.range.intersects(query: query.range) else { return false }
                guard let nameFilter = query.name else { return true }
                switch nameFilter {
                case .exact(let text): return slice.name == text
                case .prefix(let text): return slice.name.hasPrefix(text)
                case .contains(let text): return slice.name.localizedCaseInsensitiveContains(text)
                }
            }
            return TraceEventPage(items: Array(filtered.prefix(query.limit)), truncated: filtered.count > query.limit)
        }

        func counters(_ query: CounterQuery) async throws -> TraceEventPage<CounterSeries> {
            TraceEventPage(items: [], truncated: false)
        }

        func counterSeries(_ query: CounterSeriesQuery) async throws -> TraceEventPage<CounterSeriesDescriptor> {
            TraceEventPage(items: [], truncated: false)
        }

        func frames(_ query: TraceFrameQuery) async throws -> TraceEventPage<TraceFrame> {
            TraceEventPage(items: [], truncated: false)
        }

        func density(_ query: TraceDensityQuery) async throws -> TraceDensityResult {
            TraceDensityResult(buckets: [], dataQuality: TraceDataQuality())
        }

        func summaryFacts(_ query: TraceSummaryQuery) async throws -> TraceSummaryFacts {
            TraceSummaryFacts(
                cpuCount: TraceBoundedCount(value: 4, truncated: false),
                processCount: TraceBoundedCount(value: Int64(processRows.count), truncated: false),
                threadCount: TraceBoundedCount(value: Int64(threadRows.count), truncated: false),
                cpuSliceCount: TraceBoundedCount(value: Int64(cpuRows.count), truncated: false),
                threadStateCount: TraceBoundedCount(value: Int64(stateRows.count), truncated: false),
                namedSliceCount: TraceBoundedCount(value: Int64(sliceRows.count), truncated: false),
                counterSeriesCount: TraceBoundedCount(value: 0, truncated: false),
                eventCountBySource: nil
            )
        }

        func arguments(_ query: TraceArgumentQuery) async throws -> TraceEventPage<TraceEventArgument> {
            TraceEventPage(items: [], truncated: false)
        }

        private static func matches(_ candidate: String?, _ needle: String?, _ match: TraceDirectoryNameMatch) -> Bool {
            guard let needle else { return true }
            guard let candidate else { return false }
            switch match {
            case .exact: return candidate == needle
            case .prefix: return candidate.hasPrefix(needle)
            case .contains: return candidate.localizedCaseInsensitiveContains(needle)
            }
        }
    }

    /// Commit `3c94984`: `TraceViewerSearchEngine` orders missing process/thread identity
    /// (`nil`) strictly before `Int64.min` (no sentinel collision) and produces
    /// permutation-invariant output across arbitrary shuffles of the underlying rows.
    func testPropertySearchOrdersMissingIdentityBeforeInt64MinAndIsPermutationInvariant() async throws {
        var rng = SplitMix64(seed: 0x3C94_9841)
        let candidateIPIDs: [ProcessKey?] = [
            nil, ProcessKey(ipid: .min), ProcessKey(ipid: -5), ProcessKey(ipid: 0), ProcessKey(ipid: 1),
        ]
        let candidateITIDs: [ThreadKey?] = [
            nil, ThreadKey(itid: .min), ThreadKey(itid: -5), ThreadKey(itid: 0), ThreadKey(itid: 1),
        ]

        for trial in 0..<25 {
            var slices: [TraceSlice] = []
            for idx in 0..<14 {
                let pKey = candidateIPIDs[rng.nextInt(in: 0...(candidateIPIDs.count - 1))]
                let tKey = candidateITIDs[rng.nextInt(in: 0...(candidateITIDs.count - 1))]
                slices.append(
                    TraceSlice(
                        key: EventKey(table: .callstack, rowID: Int64(idx + 1)),
                        range: try TraceTimeRange(startNs: 100, endNs: 200),
                        threadKey: tKey,
                        processKey: pKey,
                        name: "worker-shared",
                        category: nil,
                        depth: 0,
                        parentEventKey: nil,
                        isAsync: false,
                        isOpenEnded: false
                    ))
            }
            // Guarantee nil vs Int64.min sentinel cases appear in every trial.
            slices[0] = TraceSlice(
                key: EventKey(table: .callstack, rowID: 100),
                range: try TraceTimeRange(startNs: 100, endNs: 200),
                threadKey: ThreadKey(itid: 99), processKey: nil,
                name: "worker-shared", category: nil, depth: 0, parentEventKey: nil,
                isAsync: false, isOpenEnded: false
            )
            slices[1] = TraceSlice(
                key: EventKey(table: .callstack, rowID: 101),
                range: try TraceTimeRange(startNs: 100, endNs: 200),
                threadKey: nil, processKey: ProcessKey(ipid: .min),
                name: "worker-shared", category: nil, depth: 0, parentEventKey: nil,
                isAsync: false, isOpenEnded: false
            )
            slices[2] = TraceSlice(
                key: EventKey(table: .callstack, rowID: 102),
                range: try TraceTimeRange(startNs: 100, endNs: 200),
                threadKey: ThreadKey(itid: .min), processKey: ProcessKey(ipid: .min),
                name: "worker-shared", category: nil, depth: 0, parentEventKey: nil,
                isAsync: false, isOpenEnded: false
            )

            let repoA = SyntheticRepository(slices: slices)
            let repoB = SyntheticRepository(slices: rng.shuffled(slices))
            let req = try TraceViewerSearchRequest(text: "worker", limit: 50, domains: [.slice])
            let resA = try await TraceViewerSearchEngine(repository: repoA).search(req)
            let resB = try await TraceViewerSearchEngine(repository: repoB).search(req)

            XCTAssertEqual(resA.items, resB.items, "trial \(trial): search output must be permutation-invariant")
            guard let nilProcIdx = resA.items.firstIndex(where: { $0.eventKey?.rowID == 100 }),
                let minProcNilThreadIdx = resA.items.firstIndex(where: { $0.eventKey?.rowID == 101 }),
                let minBothIdx = resA.items.firstIndex(where: { $0.eventKey?.rowID == 102 })
            else {
                XCTFail("trial \(trial): missing sentinel slices")
                return
            }
            XCTAssertLessThan(nilProcIdx, minProcNilThreadIdx, "trial \(trial): nil processKey must precede Int64.min")
            XCTAssertLessThan(minProcNilThreadIdx, minBothIdx, "trial \(trial): nil threadKey must precede Int64.min")
        }
    }

    /// Commits `d733adf` & `a14bc14`: For randomized CPU slices, thread states, and named
    /// slices, `TraceRangeAnalysisEngine` and `TraceDeterministicAnalysisEngine` always agree
    /// on thread state distribution, every top-thread CPU breakdown sums strictly to its
    /// total occupied time, and slice aggregates equal the exact sum of clipped overlaps.
    func testPropertyRangeAndDeterministicAnalysisAgreeAndConserveClippedTime() async throws {
        var rng = SplitMix64(seed: 0xD733_ADF2)
        let range = try TraceTimeRange.query(startNs: 1_000, endNs: 5_000)
        let states: [(String, TraceThreadState)] = [
            ("Running", .running), ("R", .runnable), ("S", .sleeping), ("D", .blocked),
        ]
        let names = ["Render", "Layout", "Commit", "IO"]

        for trial in 0..<25 {
            var cpuSlices: [CpuSlice] = []
            var threadStates: [ThreadStateInterval] = []
            var slices: [TraceSlice] = []

            let count = rng.nextInt(in: 5...40)
            for i in 0..<count {
                let s = Int64(rng.nextInt(in: 500...5_500))
                let d = Int64(rng.nextInt(in: 0...800))
                let r = try TraceTimeRange(startNs: s, endNs: s + d)
                let cpu = Int64(rng.nextInt(in: 0...3))
                let tid = Int64(rng.nextInt(in: 1...6))
                cpuSlices.append(
                    CpuSlice(
                        key: EventKey(table: .schedSlice, rowID: Int64(i + 1)),
                        range: r,
                        cpu: cpu,
                        threadKey: ThreadKey(itid: tid),
                        processKey: ProcessKey(ipid: 1),
                        tid: tid, pid: 1,
                        threadName: "T\(tid)", processName: "P1",
                        endState: "S",
                        priority: 120,
                        isOpenEnded: false
                    ))
                let (rawState, normalizedState) = states[rng.nextInt(in: 0...(states.count - 1))]
                threadStates.append(
                    ThreadStateInterval(
                        key: EventKey(table: .threadState, rowID: Int64(i + 1)),
                        range: r,
                        threadKey: ThreadKey(itid: tid),
                        processKey: ProcessKey(ipid: 1),
                        state: rawState,
                        normalizedState: normalizedState,
                        cpu: cpu, tid: tid, pid: 1,
                        processName: "P1", threadName: "T\(tid)",
                        isOpenEnded: false
                    ))
                slices.append(
                    TraceSlice(
                        key: EventKey(table: .callstack, rowID: Int64(i + 1)),
                        range: r,
                        threadKey: ThreadKey(itid: tid),
                        processKey: ProcessKey(ipid: 1),
                        pid: 1, tid: tid,
                        processName: "P1", threadName: "T\(tid)",
                        name: names[rng.nextInt(in: 0...(names.count - 1))],
                        category: "app",
                        depth: 0,
                        parentEventKey: nil,
                        isAsync: false,
                        isOpenEnded: false
                    ))
            }

            let repo = SyntheticRepository(
                cpuSlices: cpuSlices,
                threadStates: threadStates,
                slices: slices
            )
            let rangeResult = try await TraceRangeAnalysisEngine(repository: repo).analyze(
                try TraceRangeAnalysisRequest(range: range, topThreadLimit: 50, longSliceLimit: 50)
            )
            let detResult = try await TraceDeterministicAnalysisEngine(repository: repo).analyze(
                try TraceDeterministicAnalysisRequest(range: range)
            )

            XCTAssertEqual(
                rangeResult.threadStateDistribution,
                detResult.threadStateDistribution,
                "trial \(trial): range and deterministic thread-state distribution must match"
            )
            for thread in rangeResult.topThreads {
                let splitSum = thread.cpuBreakdown.reduce(Int64(0)) { $0 + $1.occupiedNs }
                XCTAssertEqual(splitSum, thread.occupiedNs, "trial \(trial): per-CPU breakdown must sum to occupiedNs")
            }
            let expectedSliceSum =
                slices
                .filter { $0.range.intersects(query: range) }
                .reduce(Int64(0)) { $0 + $1.range.clippedOverlapNs(with: range) }
            let actualAggSum = rangeResult.sliceNameAggregates.reduce(Int64(0)) { $0 + $1.totalDurationNs }
            XCTAssertEqual(
                actualAggSum, expectedSliceSum, "trial \(trial): slice aggregate total must conserve clipped overlap")
        }
    }
}
