import ArkTraceCore
import Foundation

package struct TraceViewerSearchRequest: Sendable {
    /// Which directories a query is allowed to answer from.
    ///
    /// The viewer asks two different questions with two different fields, and
    /// they must not answer each other: the sidebar's filter finds a process
    /// and stays in the sidebar, so the toolbar field searches what happens
    /// *inside* the trace — threads and slices. Keeping the domain in the
    /// request rather than filtering results afterwards also keeps the cost
    /// down: an excluded domain is a query that is never issued.
    public struct Domains: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        /// Process name, PID, and `ipid:` identity.
        public static let process = Domains(rawValue: 1 << 0)
        /// Thread name, TID, and `itid:` identity.
        public static let thread = Domains(rawValue: 1 << 1)
        /// Slice name.
        public static let slice = Domains(rawValue: 1 << 2)
        public static let all: Domains = [.process, .thread, .slice]
    }

    public let text: String
    public let limit: Int
    public let timeout: Duration
    public let domains: Domains

    public init(
        text: String,
        limit: Int = 100,
        timeout: Duration = .seconds(5),
        domains: Domains = .all
    ) throws {
        guard !text.isEmpty, text.utf8.count <= 256 else {
            throw ArkTraceError(
                code: .invalidArgument,
                stage: .request,
                message: "Search text must contain 1...256 UTF-8 bytes"
            )
        }
        guard (1...1_000).contains(limit), timeout > .zero, timeout <= .seconds(30) else {
            throw ArkTraceError(
                code: .invalidArgument,
                stage: .request,
                message: "Search limit or timeout is invalid"
            )
        }
        guard !domains.isEmpty else {
            throw ArkTraceError(
                code: .invalidArgument,
                stage: .request,
                message: "Search must cover at least one domain"
            )
        }
        self.text = text
        self.limit = limit
        self.timeout = timeout
        self.domains = domains
    }
}

package struct TraceViewerSearchEngine: Sendable {
    private let repository: any TraceRepositoryProtocol

    public init(repository: any TraceRepositoryProtocol) {
        self.repository = repository
    }

    public func search(_ request: TraceViewerSearchRequest) async throws -> TraceSearchResults {
        do {
            let deadline = ContinuousClock.now.advanced(by: request.timeout)
            try Self.check(deadline)
            let metadata = try await repository.metadata()
            try Self.check(deadline)
            let perKindLimit = min(1_001, request.limit + 1)
            let normalized = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let wantsProcesses = request.domains.contains(.process)
            let wantsThreads = request.domains.contains(.thread)
            let explicitProcessKey =
                wantsProcesses
                ? Self.prefixedIdentity(normalized, prefix: "ipid:") : nil
            let explicitThreadKey =
                wantsThreads
                ? Self.prefixedIdentity(normalized, prefix: "itid:") : nil
            var processes =
                wantsProcesses
                ? try await repository.processes(
                    ProcessQuery(
                        name: request.text,
                        nameMatch: .contains,
                        limit: perKindLimit,
                        deadline: deadline
                    )
                )
                : BoundedPage(items: [], truncated: false)
            var threads =
                wantsThreads
                ? try await repository.threads(
                    ThreadQuery(
                        name: request.text,
                        nameMatch: .contains,
                        limit: perKindLimit,
                        deadline: deadline
                    )
                )
                : BoundedPage(items: [], truncated: false)
            if let numeric = Int64(request.text) {
                if wantsProcesses {
                    let pidMatches = try await repository.processes(
                        ProcessQuery(pid: numeric, limit: perKindLimit, deadline: deadline)
                    )
                    processes = Self.merged(processes, pidMatches, key: { $0.key })
                }
                if wantsThreads {
                    let tidMatches = try await repository.threads(
                        ThreadQuery(tid: numeric, limit: perKindLimit, deadline: deadline)
                    )
                    threads = Self.merged(threads, tidMatches, key: { $0.key })
                }
            }
            if let explicitProcessKey {
                let matches = try await repository.processes(
                    ProcessQuery(
                        processKey: ProcessKey(ipid: explicitProcessKey),
                        limit: perKindLimit,
                        deadline: deadline
                    )
                )
                processes = Self.merged(processes, matches, key: { $0.key })
            }
            if let explicitThreadKey {
                let matches = try await repository.threads(
                    ThreadQuery(
                        threadKey: ThreadKey(itid: explicitThreadKey),
                        limit: perKindLimit,
                        deadline: deadline
                    )
                )
                threads = Self.merged(threads, matches, key: { $0.key })
            }
            let fullRange = try TraceTimeRange.query(startNs: 0, endNs: metadata.durationNs)
            let slices =
                request.domains.contains(.slice)
                ? try await repository.slices(
                    TraceSliceQuery(
                        range: fullRange,
                        name: .contains(request.text),
                        limit: perKindLimit,
                        deadline: deadline
                    )
                )
                : TraceEventPage<TraceSlice>(items: [], truncated: false)
            try Self.check(deadline)

            var results: [TraceSearchResult] = []
            results.reserveCapacity(
                min(request.limit + 1, processes.items.count + threads.items.count + slices.items.count)
            )
            results.append(
                contentsOf: processes.items.map {
                    TraceSearchResult(
                        kind: .process,
                        title: $0.name ?? "PID \($0.pid)",
                        subtitle: "PID \($0.pid) · ipid \($0.key.ipid)",
                        processKey: $0.key,
                        threadKey: nil,
                        eventKey: nil,
                        range: Self.lifecycle(start: $0.startNs, end: $0.endNs)
                    )
                })
            results.append(
                contentsOf: threads.items.map {
                    TraceSearchResult(
                        kind: .thread,
                        title: $0.name ?? "TID \($0.tid)",
                        subtitle: "TID \($0.tid) · itid \($0.key.itid)",
                        processKey: $0.processKey,
                        threadKey: $0.key,
                        eventKey: nil,
                        range: Self.lifecycle(start: $0.startNs, end: $0.endNs)
                    )
                })
            results.append(
                contentsOf: slices.items.map {
                    TraceSearchResult(
                        kind: .slice,
                        title: $0.name,
                        subtitle: $0.category,
                        processKey: $0.processKey,
                        threadKey: $0.threadKey,
                        eventKey: $0.key,
                        range: $0.range
                    )
                })
            results.sort(by: Self.ordered)
            try Self.check(deadline)
            let truncated =
                processes.truncated || threads.truncated || slices.truncated
                || results.count > request.limit
            return TraceSearchResults(
                items: Array(results.prefix(request.limit)),
                truncated: truncated
            )
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw ArkTraceError(
                    code: .cancelled,
                    stage: .analyzing,
                    message: "Trace search was cancelled",
                    retryable: true
                )
            }
            throw error
        }
    }

    private static func merged<Element: Sendable, Key: Hashable>(
        _ lhs: BoundedPage<Element>,
        _ rhs: BoundedPage<Element>,
        key: (Element) -> Key
    ) -> BoundedPage<Element> {
        var seen: Set<Key> = []
        let items = (lhs.items + rhs.items).filter { seen.insert(key($0)).inserted }
        return BoundedPage(items: items, truncated: lhs.truncated || rhs.truncated)
    }

    private static func lifecycle(start: Int64?, end: Int64?) -> TraceTimeRange? {
        guard let start else { return nil }
        return try? TraceTimeRange(startNs: start, endNs: max(start, end ?? start))
    }

    private static func prefixedIdentity(_ text: String, prefix: String) -> Int64? {
        guard text.lowercased().hasPrefix(prefix) else { return nil }
        return Int64(text.dropFirst(prefix.count))
    }

    private static func ordered(_ lhs: TraceSearchResult, _ rhs: TraceSearchResult) -> Bool {
        func rank(_ kind: TraceSearchResultKind) -> Int {
            switch kind {
            case .process: 0
            case .thread: 1
            case .slice: 2
            }
        }
        let left = rank(lhs.kind)
        let right = rank(rhs.kind)
        if left != right { return left < right }
        if !lhs.title.utf8.elementsEqual(rhs.title.utf8) {
            return lhs.title.utf8.lexicographicallyPrecedes(rhs.title.utf8)
        }
        if lhs.processKey?.ipid != rhs.processKey?.ipid {
            return identityOrdered(lhs.processKey?.ipid, rhs.processKey?.ipid)
        }
        if lhs.threadKey?.itid != rhs.threadKey?.itid {
            return identityOrdered(lhs.threadKey?.itid, rhs.threadKey?.itid)
        }
        return identityOrdered(lhs.eventKey?.rowID, rhs.eventKey?.rowID)
    }

    private static func identityOrdered(_ lhs: Int64?, _ rhs: Int64?) -> Bool {
        // Absence is distinct from every valid signed identity, including
        // Int64.min. A sentinel collision would break the sort's total order.
        guard let lhs else { return rhs != nil }
        guard let rhs else { return false }
        return lhs < rhs
    }

    private static func check(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw ArkTraceError(
                code: .queryTimeout,
                stage: .analyzing,
                message: "Trace search deadline was reached",
                retryable: true
            )
        }
    }
}

package struct TraceRangeAnalysisRequest: Sendable {
    public let range: TraceTimeRange
    public let maximumSlices: Int
    public let maximumStateIntervals: Int
    public let topThreadLimit: Int
    public let longSliceLimit: Int
    public let minimumLongSliceDurationNs: Int64
    public let timeout: Duration

    public init(
        range: TraceTimeRange,
        maximumSlices: Int = 20_000,
        maximumStateIntervals: Int = 20_000,
        topThreadLimit: Int = 10,
        longSliceLimit: Int = 20,
        minimumLongSliceDurationNs: Int64 = 0,
        timeout: Duration = .seconds(10)
    ) throws {
        guard range.startNs < range.endNs,
            (1...20_000).contains(maximumSlices),
            (1...20_000).contains(maximumStateIntervals),
            (1...100).contains(topThreadLimit),
            (1...1_000).contains(longSliceLimit),
            minimumLongSliceDurationNs >= 0,
            timeout > .zero,
            timeout <= .seconds(60)
        else {
            throw ArkTraceError(
                code: .invalidArgument,
                stage: .request,
                message: "Range analysis bounds are invalid"
            )
        }
        self.range = range
        self.maximumSlices = maximumSlices
        self.maximumStateIntervals = maximumStateIntervals
        self.topThreadLimit = topThreadLimit
        self.longSliceLimit = longSliceLimit
        self.minimumLongSliceDurationNs = minimumLongSliceDurationNs
        self.timeout = timeout
    }
}

public struct TraceCPUUtilization: Hashable, Codable, Sendable {
    public let cpu: Int64
    public let rawRunningNs: Int64
    public let occupiedNs: Int64
    public let sliceCount: Int
    public let utilization: Double
}

/// One thread's time on one CPU, the `cpu${i}` columns upstream's
/// `sheet/cpu/TabPaneCpuByThread.ts` shows beside the total.
public struct TraceThreadCPUShare: Hashable, Codable, Sendable {
    public let cpu: Int64
    public let occupiedNs: Int64
    public let sliceCount: Int
}

public struct TraceTopThread: Hashable, Codable, Sendable {
    public let threadKey: ThreadKey
    public let tid: Int64?
    public let pid: Int64?
    public let name: String?
    public let occupiedNs: Int64
    public let shareOfOneCPU: Double
    public let sliceCount: Int
    /// Ascending by CPU. A regrouping of the same page the totals come from,
    /// not a second query, so `occupiedNs` is exactly the sum of these and a
    /// truncated page truncates both identically.
    public let cpuBreakdown: [TraceThreadCPUShare]
}

public struct TraceLongSlice: Hashable, Codable, Sendable {
    public let key: EventKey
    public let range: TraceTimeRange
    public let name: String
    public let category: String?
    public let processKey: ProcessKey?
    public let threadKey: ThreadKey?
    public let pid: Int64?
    public let tid: Int64?
    public let processName: String?
    public let threadName: String?

    private enum CodingKeys: String, CodingKey {
        case key, range, name, category, processKey, threadKey, pid, tid
        case processName, threadName
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(key, forKey: .key)
        try values.encode(range, forKey: .range)
        try values.encode(name, forKey: .name)
        if let category {
            try values.encode(category, forKey: .category)
        } else {
            try values.encodeNil(forKey: .category)
        }
        if let processKey {
            try values.encode(processKey, forKey: .processKey)
        } else {
            try values.encodeNil(forKey: .processKey)
        }
        if let threadKey {
            try values.encode(threadKey, forKey: .threadKey)
        } else {
            try values.encodeNil(forKey: .threadKey)
        }
        if let pid { try values.encode(pid, forKey: .pid) } else { try values.encodeNil(forKey: .pid) }
        if let tid { try values.encode(tid, forKey: .tid) } else { try values.encodeNil(forKey: .tid) }
        if let processName {
            try values.encode(processName, forKey: .processName)
        } else {
            try values.encodeNil(forKey: .processName)
        }
        if let threadName {
            try values.encode(threadName, forKey: .threadName)
        } else {
            try values.encodeNil(forKey: .threadName)
        }
    }
}

/// Named slices grouped by name over a selected range — upstream's
/// `component/trace/sheet/process/TabPaneSlices.ts:395-398` columns. It answers
/// "what cost the most in total", which a list of individually-longest slices
/// cannot: ten thousand short calls outrank one long one.
///
/// Durations are clipped to the selected range (DESIGN §12.2), so a slice
/// crossing a boundary contributes only the part inside it. Instants
/// (`dur == 0`) count as occurrences and contribute no time (AT-TIME-006).
///
/// `selfTime` is deliberately absent. Computing it needs each slice's direct
/// children, and a bounded page can be missing them, which inflates self time
/// silently. An unlabelled wrong number is worse than no number, so the column
/// waits until it can be computed exactly or labelled as bounded.
public struct TraceSliceNameAggregate: Hashable, Codable, Sendable {
    public let name: String
    /// Sum of range-clipped durations across every counted occurrence.
    public let totalDurationNs: Int64
    /// `totalDurationNs / occurrences`, truncated. Instants pull it down
    /// because they are counted but contribute no time.
    public let averageDurationNs: Int64
    public let occurrences: Int
    /// Earliest occurrence in the range, in event order. The table row jumps
    /// here, so the aggregate carries enough identity to reveal it without a
    /// second query.
    public let firstEventKey: EventKey
    public let firstRange: TraceTimeRange
    public let firstThreadKey: ThreadKey?

    public init(
        name: String,
        totalDurationNs: Int64,
        averageDurationNs: Int64,
        occurrences: Int,
        firstEventKey: EventKey,
        firstRange: TraceTimeRange,
        firstThreadKey: ThreadKey?
    ) {
        self.name = name
        self.totalDurationNs = totalDurationNs
        self.averageDurationNs = averageDurationNs
        self.occurrences = occurrences
        self.firstEventKey = firstEventKey
        self.firstRange = firstRange
        self.firstThreadKey = firstThreadKey
    }
}

public struct TraceRangeAnalysis: Hashable, Codable, Sendable {
    public let range: TraceTimeRange
    public let cpuUtilization: [TraceCPUUtilization]
    public let topThreads: [TraceTopThread]
    public let longSlices: [TraceLongSlice]
    /// Same rows the CLI's deterministic analysis reports, computed by the
    /// same reduction over the same bounded interval page.
    public let threadStateDistribution: [TraceThreadStateDistribution]
    public let sliceNameAggregates: [TraceSliceNameAggregate]
    public let cpuUtilizationTruncated: Bool
    public let topThreadsTruncated: Bool
    public let longSlicesTruncated: Bool
    public let threadStateDistributionTruncated: Bool
    /// True when the aggregate was reduced over a bounded page rather than
    /// every matching slice. Consumers **must** present the totals as a lower
    /// bound when this is set; showing a bounded sum as an exact total is the
    /// one thing this section must never do.
    public let sliceNameAggregatesTruncated: Bool
    public let truncated: Bool
    public let dataQuality: TraceDataQuality
}

package struct TraceRangeAnalysisEngine: Sendable {
    private struct ThreadAccumulator {
        var tid: Int64?
        var pid: Int64?
        var name: String?
        var occupiedNs: Int64 = 0
        var count: Int = 0
        /// Keyed by CPU. Bounded by the machine's core count, not by the page.
        var perCPU: [Int64: (occupiedNs: Int64, count: Int)] = [:]
    }

    private let repository: any TraceRepositoryProtocol

    public init(repository: any TraceRepositoryProtocol) {
        self.repository = repository
    }

    public func analyze(_ request: TraceRangeAnalysisRequest) async throws -> TraceRangeAnalysis {
        do {
            let deadline = ContinuousClock.now.advanced(by: request.timeout)
            try Self.check(deadline)
            // CPU utilization and top threads are two reductions over one scheduling
            // page, not two Store budgets: `TraceRangeAnalysisRequest` exposes a
            // single `maximumSlices`, so the two queries could only ever be
            // byte-identical. Same rule the deterministic engine states — one
            // immutable page per distinct query; distinct limits or filters would
            // stay independent. The truncation flags stay per-section because
            // `topThreads` is additionally cut by `topThreadLimit` after reduction.
            // The three distinct queries go out in one batch, which the Store
            // answers concurrently; three is far inside
            // `TraceRepositoryEventBatch.maximumQueryCount`.
            let pages = try await repository.eventBatch(
                TraceRepositoryEventBatch(
                    cpuSlices: [
                        CpuSliceQuery(
                            range: request.range,
                            limit: request.maximumSlices,
                            deadline: deadline
                        )
                    ],
                    // Same query shape and limit the deterministic analysis uses,
                    // so the shared reduction below sees the identical interval set
                    // and the App and CLI cannot disagree (DESIGN §4.3 invariant 3).
                    threadStates: [
                        ThreadStateQuery(
                            range: request.range,
                            limit: request.maximumStateIntervals,
                            deadline: deadline
                        )
                    ],
                    slices: [
                        TraceSliceQuery(
                            range: request.range,
                            minimumDurationNs: request.minimumLongSliceDurationNs,
                            limit: request.maximumSlices,
                            deadline: deadline
                        )
                    ]
                )
            )
            let cpuPage = pages.cpuSlices[0]
            let statePage = pages.threadStates[0]
            let namedPage = pages.slices[0]
            try Self.check(deadline)
            var cpu: [Int64: (raw: Int64, count: Int)] = [:]
            var threads: [ThreadKey: ThreadAccumulator] = [:]
            for (index, slice) in cpuPage.items.enumerated() {
                if index.isMultiple(of: 256) { try Self.check(deadline) }
                let overlap = slice.range.clippedOverlapNs(with: request.range)
                if let existingIndex = cpu.index(forKey: slice.cpu) {
                    var currentCPU = cpu.values[existingIndex]
                    currentCPU.raw = Self.saturatedAdd(currentCPU.raw, overlap)
                    currentCPU.count = Self.saturatedIncrement(currentCPU.count)
                    cpu.values[existingIndex] = currentCPU
                } else {
                    cpu[slice.cpu] = (Self.saturatedAdd(0, overlap), 1)
                }
                if let key = slice.threadKey {
                    var value = threads.removeValue(forKey: key) ?? ThreadAccumulator()
                    value.tid = value.tid ?? slice.tid
                    value.pid = value.pid ?? slice.pid
                    value.name = value.name ?? slice.threadName
                    value.occupiedNs = Self.saturatedAdd(value.occupiedNs, overlap)
                    value.count = Self.saturatedIncrement(value.count)
                    var perCPU = value.perCPU[slice.cpu] ?? (0, 0)
                    perCPU.occupiedNs = Self.saturatedAdd(perCPU.occupiedNs, overlap)
                    perCPU.count = Self.saturatedIncrement(perCPU.count)
                    value.perCPU[slice.cpu] = perCPU
                    threads[key] = value
                }
            }
            let cpuRows = cpu.map {
                let raw = max(0, $0.value.raw)
                let occupied = min(request.range.durationNs, raw)
                return TraceCPUUtilization(
                    cpu: $0.key,
                    rawRunningNs: raw,
                    occupiedNs: occupied,
                    sliceCount: $0.value.count,
                    utilization: Double(occupied) / Double(request.range.durationNs)
                )
            }.sorted { $0.cpu < $1.cpu }
            let topRows = threads.map {
                TraceTopThread(
                    threadKey: $0.key,
                    tid: $0.value.tid,
                    pid: $0.value.pid,
                    name: $0.value.name,
                    occupiedNs: $0.value.occupiedNs,
                    shareOfOneCPU: Double($0.value.occupiedNs)
                        / Double(request.range.durationNs),
                    sliceCount: $0.value.count,
                    cpuBreakdown: $0.value.perCPU
                        .map {
                            TraceThreadCPUShare(
                                cpu: $0.key, occupiedNs: $0.value.occupiedNs,
                                sliceCount: $0.value.count
                            )
                        }
                        .sorted { $0.cpu < $1.cpu }
                )
            }.sorted {
                if $0.occupiedNs != $1.occupiedNs { return $0.occupiedNs > $1.occupiedNs }
                return $0.threadKey.itid < $1.threadKey.itid
            }
            let longRows = Self.topLongSlices(namedPage.items, limit: request.longSliceLimit).map {
                TraceLongSlice(
                    key: $0.key,
                    range: $0.range,
                    name: $0.name,
                    category: $0.category,
                    processKey: $0.processKey,
                    threadKey: $0.threadKey,
                    pid: $0.pid,
                    tid: $0.tid,
                    processName: $0.processName,
                    threadName: $0.threadName
                )
            }
            let stateRows = try TraceDeterministicAnalysisEngine.stateDistribution(
                statePage.items, request.range, deadline
            )
            let sliceAggregates = try Self.sliceNameAggregates(
                namedPage.items, request.range, deadline
            )
            try Self.check(deadline)
            var issues =
                cpuPage.dataQuality.issues
                + namedPage.dataQuality.issues
                + statePage.dataQuality.issues
            let overlapCPUCount = cpuRows.reduce(into: 0) {
                if $1.rawRunningNs > request.range.durationNs { $0 += 1 }
            }
            if overlapCPUCount > 0 {
                issues.append(
                    TraceDataQualityIssue(
                        category: .invalidValue,
                        scope: "sched_slice.overlap",
                        count: Int64(overlapCPUCount),
                        message: "Raw scheduled time exceeded the selected range"
                    )
                )
            }
            if cpuPage.truncated {
                issues.append(
                    TraceDataQualityIssue(
                        category: .probeTruncated,
                        scope: "viewer.range.cpuUtilization",
                        message: "CPU utilization reached its independent slice budget"
                    )
                )
            }
            if cpuPage.truncated {
                issues.append(
                    TraceDataQualityIssue(
                        category: .probeTruncated,
                        scope: "viewer.range.topThreads",
                        message: "Top threads reached their independent slice budget"
                    )
                )
            }
            if namedPage.truncated || namedPage.items.count > request.longSliceLimit {
                issues.append(
                    TraceDataQualityIssue(
                        category: .probeTruncated,
                        scope: "viewer.range.longSlices",
                        message: "Long slices reached their independent candidate budget"
                    )
                )
            }
            if statePage.truncated {
                issues.append(
                    TraceDataQualityIssue(
                        category: .probeTruncated,
                        scope: "viewer.range.threadStateDistribution",
                        message:
                            "Thread state distribution reached its independent interval budget"
                    )
                )
            }
            if namedPage.truncated {
                issues.append(
                    TraceDataQualityIssue(
                        category: .probeTruncated,
                        scope: "viewer.range.sliceNameAggregates",
                        message:
                            "Slice totals are a lower bound: the slice page reached its budget"
                    )
                )
            }
            let longTruncated =
                namedPage.truncated
                || namedPage.items.count > request.longSliceLimit
            return TraceRangeAnalysis(
                range: request.range,
                cpuUtilization: cpuRows,
                topThreads: Array(topRows.prefix(request.topThreadLimit)),
                longSlices: longRows,
                threadStateDistribution: stateRows,
                sliceNameAggregates: sliceAggregates,
                cpuUtilizationTruncated: cpuPage.truncated,
                topThreadsTruncated: cpuPage.truncated
                    || topRows.count > request.topThreadLimit,
                longSlicesTruncated: longTruncated,
                threadStateDistributionTruncated: statePage.truncated,
                // The aggregate reduces the same page the long-slice list uses, so
                // a truncated page means the totals are a lower bound.
                sliceNameAggregatesTruncated: namedPage.truncated,
                truncated: cpuPage.truncated || longTruncated || statePage.truncated,
                dataQuality: TraceDataQuality(issues: issues)
            )
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw ArkTraceError(
                    code: .cancelled,
                    stage: .analyzing,
                    message: "Range analysis was cancelled",
                    retryable: true
                )
            }
            throw error
        }
    }

    /// Groups a bounded slice page by name. Clipped overlap keeps a slice that
    /// straddles the selection from contributing time it did not spend inside
    /// it (DESIGN §12.2, AT-TIME-003/004); an instant is counted but adds no
    /// duration (AT-TIME-006).
    static func sliceNameAggregates(
        _ slices: [TraceSlice],
        _ range: TraceTimeRange,
        _ deadline: ContinuousClock.Instant
    ) throws -> [TraceSliceNameAggregate] {
        struct Accumulator {
            var totalDurationNs: Int64 = 0
            var occurrences: Int = 0
            var firstKey: EventKey
            var firstRange: TraceTimeRange
            var firstThreadKey: ThreadKey?
        }
        var values: [String: Accumulator] = [:]
        values.reserveCapacity(min(slices.count, 512))
        for (index, slice) in slices.enumerated() {
            if index.isMultiple(of: 512) { try check(deadline) }
            let overlap = slice.range.clippedOverlapNs(with: range)
            if let existingIndex = values.index(forKey: slice.name) {
                var current = values.values[existingIndex]
                current.totalDurationNs = saturatedAdd(current.totalDurationNs, overlap)
                current.occurrences = Self.saturatedIncrement(current.occurrences)
                // "First" is by event order, so the jump target is stable
                // regardless of the order the page happened to arrive in.
                if eventPrecedes(slice, current.firstKey, current.firstRange) {
                    current.firstKey = slice.key
                    current.firstRange = slice.range
                    current.firstThreadKey = slice.threadKey
                }
                values.values[existingIndex] = current
            } else {
                values[slice.name] = Accumulator(
                    totalDurationNs: max(0, overlap),
                    occurrences: 1,
                    firstKey: slice.key,
                    firstRange: slice.range,
                    firstThreadKey: slice.threadKey
                )
            }
        }
        try check(deadline)
        return values.map { name, value in
            TraceSliceNameAggregate(
                name: name,
                totalDurationNs: value.totalDurationNs,
                averageDurationNs: value.occurrences > 0
                    ? value.totalDurationNs / Int64(value.occurrences) : 0,
                occurrences: value.occurrences,
                firstEventKey: value.firstKey,
                firstRange: value.firstRange,
                firstThreadKey: value.firstThreadKey
            )
        }.sorted {
            if $0.totalDurationNs != $1.totalDurationNs {
                return $0.totalDurationNs > $1.totalDurationNs
            }
            if $0.occurrences != $1.occurrences { return $0.occurrences > $1.occurrences }
            if !$0.name.utf8.elementsEqual($1.name.utf8) {
                return $0.name.utf8.lexicographicallyPrecedes($1.name.utf8)
            }
            return $0.firstEventKey.rowID < $1.firstEventKey.rowID
        }
    }

    private static func longSlicePrecedes(_ lhs: TraceSlice, _ rhs: TraceSlice) -> Bool {
        if lhs.range.durationNs != rhs.range.durationNs {
            return lhs.range.durationNs > rhs.range.durationNs
        }
        if lhs.key.table.rawValue != rhs.key.table.rawValue {
            return lhs.key.table.rawValue < rhs.key.table.rawValue
        }
        return lhs.key.rowID < rhs.key.rowID
    }

    private static func topLongSlices(_ slices: [TraceSlice], limit: Int) -> [TraceSlice] {
        guard limit > 0, !slices.isEmpty else { return [] }
        if slices.count <= limit {
            return slices.sorted(by: longSlicePrecedes)
        }
        // Maintain a max-heap by *worst* (i.e. heap[0] is the worst element
        // among the top `limit` kept so far, so a candidate replaces heap[0]
        // iff `longSlicePrecedes(candidate, heap[0])`).
        var heap: [TraceSlice] = []
        heap.reserveCapacity(limit)
        func siftUp(_ start: Int) {
            var child = start
            while child > 0 {
                let parent = (child - 1) / 2
                if longSlicePrecedes(heap[parent], heap[child]) {
                    heap.swapAt(parent, child)
                    child = parent
                } else {
                    break
                }
            }
        }
        func siftDown(_ start: Int) {
            var parent = start
            let count = heap.count
            while true {
                let left = parent * 2 + 1
                if left >= count { break }
                let right = left + 1
                var worst = left
                if right < count, longSlicePrecedes(heap[left], heap[right]) {
                    worst = right
                }
                if longSlicePrecedes(heap[parent], heap[worst]) {
                    heap.swapAt(parent, worst)
                    parent = worst
                } else {
                    break
                }
            }
        }
        for slice in slices {
            if heap.count < limit {
                heap.append(slice)
                siftUp(heap.count - 1)
            } else if longSlicePrecedes(slice, heap[0]) {
                heap[0] = slice
                siftDown(0)
            }
        }
        return heap.sorted(by: longSlicePrecedes)
    }

    private static func eventPrecedes(
        _ candidate: TraceSlice,
        _ currentKey: EventKey,
        _ currentRange: TraceTimeRange
    ) -> Bool {
        if candidate.range.startNs != currentRange.startNs {
            return candidate.range.startNs < currentRange.startNs
        }
        if candidate.key.table.rawValue != currentKey.table.rawValue {
            return candidate.key.table.rawValue < currentKey.table.rawValue
        }
        return candidate.key.rowID < currentKey.rowID
    }

    private static func saturatedAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int64.max : value
    }

    /// A clamped `+ 1`. Writing it as a `min` against `Int.max` reads as a
    /// saturating bump but is not one: the addition is evaluated first and
    /// traps before `min` can clamp anything.
    private static func saturatedIncrement(_ value: Int) -> Int {
        let (result, overflow) = value.addingReportingOverflow(1)
        return overflow ? Int.max : result
    }

    private static func check(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw ArkTraceError(
                code: .queryTimeout,
                stage: .analyzing,
                message: "Range analysis deadline was reached",
                retryable: true
            )
        }
    }
}
