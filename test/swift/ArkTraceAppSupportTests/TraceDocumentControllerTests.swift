import ArkTraceAnalysis
import ArkTraceCore
import ArkTraceRendering
import ArkTraceRuntime
import Foundation
import XCTest

@testable import ArkTraceAppSupport

@MainActor
final class TraceDocumentControllerTests: XCTestCase {
    private actor Repository: TraceRepositoryProtocol {
        let identity: String
        let durationNs: Int64
        let capabilities: TraceCapabilities
        let sliceRows: [TraceSlice]
        let threadRows: [TraceThread]
        let cpuRows: [CpuSlice]
        let counterRows: [CounterSeries]
        let argumentRows: [Int64: [TraceEventArgument]]
        let argumentDelay: Duration
        let rangeFailureStartNs: Int64?
        let rangeFailureBarrier: FirstOpenBarrier?
        private var returnedRangeFailures = 0
        private var sliceArgumentDeadlines: [ContinuousClock.Instant] = []
        private var argumentDeadlines: [ContinuousClock.Instant] = []
        private var returnedArgumentPages = 0
        private var densityQueryCount = 0

        init(
            identity: String,
            durationNs: Int64 = 1_000,
            capabilities: TraceCapabilities = TraceCapabilities(
                cpuScheduling: false, threadStates: false, namedSlices: false,
                cpuCounters: false, processCounters: false
            ),
            slices: [TraceSlice] = [],
            threads: [TraceThread] = [],
            cpuSlices: [CpuSlice] = [],
            counters: [CounterSeries] = [],
            arguments: [Int64: [TraceEventArgument]] = [:],
            argumentDelay: Duration = .zero,
            rangeFailureStartNs: Int64? = nil,
            rangeFailureBarrier: FirstOpenBarrier? = nil
        ) {
            self.identity = identity
            self.durationNs = durationNs
            self.capabilities = capabilities
            sliceRows = slices
            threadRows = threads
            cpuRows = cpuSlices
            counterRows = counters
            argumentRows = arguments
            self.argumentDelay = argumentDelay
            self.rangeFailureStartNs = rangeFailureStartNs
            self.rangeFailureBarrier = rangeFailureBarrier
        }

        func metadata() async throws -> TraceMetadata {
            TraceMetadata(
                traceSHA256: String(repeating: identity, count: 64),
                sourceByteCount: 1,
                durationNs: durationNs,
                sourceFormat: "htrace",
                parser: TraceParserIdentity(
                    name: "parser", reportedVersion: "1",
                    binarySHA256: String(repeating: "b", count: 64),
                    upstreamRepository: "https://example.invalid/repo",
                    upstreamRevision: String(repeating: "c", count: 40),
                    architecture: "arm64", adapterVersion: "1",
                    buildRecipeVersion: "1"
                ),
                schemaFingerprint: String(repeating: "d", count: 64),
                capabilities: capabilities,
                dataQuality: TraceDataQuality()
            )
        }

        func processes(_ query: ProcessQuery) async throws -> BoundedPage<TraceProcess> {
            BoundedPage(items: [], truncated: false)
        }

        func threads(_ query: ThreadQuery) async throws -> BoundedPage<TraceThread> {
            BoundedPage(
                items: Array(threadRows.prefix(query.limit)),
                truncated: threadRows.count > query.limit
            )
        }

        func cpuCatalog(_ query: TraceCPUCatalogQuery) async throws -> TraceCPUCatalog {
            guard capabilities.cpuScheduling else { return .unavailable }
            let cpus = Array(Set(cpuRows.map(\.cpu))).sorted()
            return TraceCPUCatalog(
                cpus: TraceEventPage(
                    items: cpus.prefix(query.limit).map { TraceCPUIdentity(cpu: $0) },
                    truncated: cpus.count > query.limit),
                activity: TraceEventPage(
                    items: cpuRows.prefix(query.activityLimit).map { TraceCPUActivity(processKey: $0.processKey) },
                    truncated: cpuRows.count > query.activityLimit)
            )
        }

        func cpuSlices(_ query: CpuSliceQuery) async throws -> TraceEventPage<CpuSlice> {
            TraceEventPage(
                items: Array(cpuRows.prefix(query.limit)),
                truncated: cpuRows.count > query.limit
            )
        }

        func counters(_ query: CounterQuery) async throws -> TraceEventPage<CounterSeries> {
            guard !counterRows.isEmpty else { return .unavailable }
            return TraceEventPage(
                items: Array(counterRows.prefix(query.limit)),
                truncated: false
            )
        }

        func summaryFacts(_ query: TraceSummaryQuery) async throws -> TraceSummaryFacts {
            throw CancellationError()
        }

        func slices(_ query: TraceSliceQuery) async throws -> TraceEventPage<TraceSlice> {
            if query.minimumDurationNs == 0, query.range.startNs == rangeFailureStartNs {
                // A native callback can finish after task cancellation. Keep
                // this failure alive to test the controller's publication guard.
                if let rangeFailureBarrier { await rangeFailureBarrier.wait() }
                returnedRangeFailures += 1
                throw ArkTraceError(
                    code: .queryLimitExceeded, stage: .querying,
                    message: "Range query exceeded its work budget", retryable: true
                )
            }
            if query.includesArgumentSet { sliceArgumentDeadlines.append(query.deadline) }
            let matches = sliceRows.filter { slice in
                let nameMatches: Bool
                switch query.name {
                case .contains(let text): nameMatches = slice.name.contains(text)
                case .prefix(let text): nameMatches = slice.name.hasPrefix(text)
                case .exact(let text): nameMatches = slice.name == text
                case nil: nameMatches = true
                }
                return nameMatches
                    && (query.eventKey == nil || query.eventKey == slice.key)
                    && (query.threadKey == nil || query.threadKey == slice.threadKey)
            }
            return TraceEventPage(
                items: Array(matches.prefix(query.limit)),
                truncated: matches.count > query.limit
            )
        }

        func density(_ query: TraceDensityQuery) async throws -> TraceDensityResult {
            densityQueryCount += 1
            return TraceDensityResult(
                buckets: [
                    TraceDensityBucket(
                        range: query.range,
                        eventCount: Int64(sliceRows.count),
                        occupiedNs: nil,
                        utilization: nil,
                        dominant: nil
                    )
                ]
            )
        }

        func observedDensityQueryCount() -> Int { densityQueryCount }

        func arguments(_ query: TraceArgumentQuery) async throws -> TraceEventPage<TraceEventArgument> {
            argumentDeadlines.append(query.deadline)
            if argumentDelay > .zero { try await Task.sleep(for: argumentDelay) }
            let rows = argumentRows[query.argSetID] ?? []
            returnedArgumentPages += 1
            return TraceEventPage(
                items: Array(rows.prefix(query.limit)),
                truncated: rows.count > query.limit
            )
        }

        func argumentLookupDeadlines() -> ([ContinuousClock.Instant], [ContinuousClock.Instant]) {
            (sliceArgumentDeadlines, argumentDeadlines)
        }

        func argumentPagesReturned() -> Int { returnedArgumentPages }
        func rangeFailuresReturned() -> Int { returnedRangeFailures }
    }

    private actor CloseRecorder {
        private var names: [String] = []
        func append(_ name: String) { names.append(name) }
        func values() -> [String] { names }
    }

    func testRangeFailureEndsProgressAndClearsOnNewSelectionOrClose() async throws {
        let suite = "ArkTraceRangeFailureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = Repository(identity: "a", rangeFailureStartNs: 100)
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(repository: repository, cacheHit: false, cacheMetadata: nil, close: {})
            })
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-range-failure-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }
        let failed = try TraceTimeRange.query(startNs: 100, endNs: 150)
        controller.selectRange(failed)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while controller.rangeAnalysisError == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertNil(controller.rangeAnalysis)
        let failure = try XCTUnwrap(controller.rangeAnalysisError)
        XCTAssertTrue(failure.diagnostic.contains("QUERY_LIMIT_EXCEEDED"))
        XCTAssertEqual(controller.errorPresentation, failure)
        XCTAssertEqual(controller.selectedRange, failed)

        controller.selectRange(try TraceTimeRange.query(startNs: 200, endNs: 250))
        XCTAssertNil(controller.rangeAnalysisError)
        XCTAssertNil(controller.errorPresentation)
        let retryDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while controller.rangeAnalysis == nil, ContinuousClock.now < retryDeadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertNotNil(controller.rangeAnalysis)
        XCTAssertNil(controller.rangeAnalysisError)
        controller.selectRange(nil)
        XCTAssertNil(controller.rangeAnalysis)
        XCTAssertNil(controller.rangeAnalysisError)
        await controller.close()
        XCTAssertNil(controller.rangeAnalysisError)
    }

    func testCancelledRangeFailureCannotReplaceNewAnalysisOrErrorState() async throws {
        let suite = "ArkTraceStaleRangeFailureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let barrier = FirstOpenBarrier()
        let repository = Repository(
            identity: "a", rangeFailureStartNs: 100, rangeFailureBarrier: barrier
        )
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(repository: repository, cacheHit: false, cacheMetadata: nil, close: {})
            })
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-range-stale-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }
        controller.selectRange(try TraceTimeRange.query(startNs: 100, endNs: 150))
        await barrier.waitUntilReached()
        let oldOperationsFinished = controller.ownedOperationsCompletionForTesting()
        let replacement = try TraceTimeRange.query(startNs: 200, endNs: 250)
        controller.selectRange(replacement)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while controller.rangeAnalysis == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(controller.rangeAnalysis?.range, replacement)
        let currentGeneration = controller.annotationSessionID
        await barrier.release()
        await oldOperationsFinished()
        let returnedFailures = await repository.rangeFailuresReturned()
        XCTAssertEqual(returnedFailures, 1)
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(controller.annotationSessionID, currentGeneration)
        XCTAssertEqual(controller.selectedRange, replacement)
        XCTAssertEqual(controller.rangeAnalysis?.range, replacement)
        XCTAssertNil(controller.rangeAnalysisError)
        XCTAssertNil(controller.errorPresentation)
        await controller.close()
    }

    private actor FirstOpenBarrier {
        private var continuation: CheckedContinuation<Void, Never>?
        private var reached = false

        func wait() async {
            reached = true
            await withCheckedContinuation { continuation = $0 }
        }

        func waitUntilReached() async {
            while !reached { await Task.yield() }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    private actor FailOnceCloser {
        private var attempts = 0
        func close() throws {
            attempts += 1
            if attempts == 1 {
                throw ArkTraceError(
                    code: .traceParseFailed,
                    stage: .openingDatabase,
                    message: "Session cleanup failed",
                    retryable: true,
                    details: ["reason": "sessionCleanupFailed"]
                )
            }
        }
        func count() -> Int { attempts }
    }

    private actor FirstCloseBarrier {
        private var continuation: CheckedContinuation<Void, Never>?
        private var attempts = 0
        func close() async {
            attempts += 1
            guard attempts == 1 else { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func waitUntilReached() async {
            while continuation == nil { await Task.yield() }
        }
        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    func testLateCloseDoesNotClearAReplacementDocument() async throws {
        let suite = "ArkTraceCloseGenerationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let barrier = FirstCloseBarrier()
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { source, _ in
                let first = source.lastPathComponent == "first.htrace"
                return TraceOpenedDocument(
                    repository: Repository(identity: first ? "a" : "e"),
                    cacheHit: false, cacheMetadata: nil, close: { if first { await barrier.close() } })
            })
        let root = FileManager.default.temporaryDirectory.appending(
            path: "arktrace-close-generation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "first.htrace"), second = root.appending(path: "second.htrace")
        try Data().write(to: first)
        try Data().write(to: second)
        controller.open(first)
        while controller.phase != .ready { await Task.yield() }
        let closing = Task { await controller.close() }
        await barrier.waitUntilReached()
        controller.open(second)
        while controller.phase != .ready { await Task.yield() }
        await barrier.release()
        await closing.value
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(controller.sourceURL, second)
        XCTAssertEqual(controller.metadata?.traceSHA256, String(repeating: "e", count: 64))
        await controller.close()
    }

    private actor MaintenanceGate {
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            guard !released else { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    func testProductShutdownJoinsReplacedOpensAndRefusesNewAdmission() async throws {
        let first = FirstOpenBarrier(), second = FirstOpenBarrier(), recorder = CloseRecorder()
        let firstStarted = expectation(description: "first open blocked")
        let secondStarted = expectation(description: "replacement open blocked")
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { source, _ in
                let name = source.lastPathComponent
                if name == "first.htrace" {
                    firstStarted.fulfill()
                    await first.wait()
                }
                if name == "second.htrace" {
                    secondStarted.fulfill()
                    await second.wait()
                }
                return TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false,
                    cacheMetadata: nil, close: { await recorder.append(name) })
            })
        let root = FileManager.default.temporaryDirectory.appending(path: "arktrace-product-join-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["first.htrace", "second.htrace", "current.htrace", "denied.htrace"].map { root.appending(path: $0) }
        for url in urls { try Data().write(to: url) }
        controller.open(urls[0])
        await fulfillment(of: [firstStarted], timeout: 5)
        controller.open(urls[1])
        await fulfillment(of: [secondStarted], timeout: 5)
        controller.open(urls[2])
        try await waitForViewStateDocument(controller)
        var finished = false
        let stopping = Task {
            try await controller.closeForProductShutdown()
            finished = true
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(finished, "retired opens still own work despite cancellation")
        controller.open(urls[3])
        await first.release()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(finished, "every retired open must join")
        await second.release()
        try await stopping.value
        let closed = await recorder.values()
        XCTAssertEqual(closed.sorted(), ["current.htrace", "first.htrace", "second.htrace"])
        XCTAssertEqual(controller.phase, .idle)
        controller.open(urls[3])
        try await controller.closeForProductShutdown()
        XCTAssertEqual(controller.phase, .idle)
        let after = await recorder.values()
        XCTAssertEqual(after, closed, "completed shutdown must not close a session twice")
    }

    func testProductShutdownJoinsBackupBeforeClosingAndIgnoresCallerCancellation() async throws {
        let gate = FirstCloseBarrier(), sink = ViewStateSink(), backup = BackupSink()
        let access = TraceViewStateAccess(
            load: { TraceViewStateStore.Restored() }, save: { await sink.save($0) },
            backup: {
                await gate.close()
                return await backup.backup()
            })
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false,
                    cacheMetadata: nil, viewStateAccess: access, close: { await sink.close() })
            })
        let source = try viewStateSource()
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        try await waitForViewStateDocument(controller)
        controller.backupViewState(sessionID: controller.annotationSessionID)
        await gate.waitUntilReached()
        var firstFinished = false, secondFinished = false
        let first = Task {
            try await controller.closeForProductShutdown()
            firstFinished = true
        }
        let second = Task {
            try await controller.closeForProductShutdown()
            secondFinished = true
        }
        first.cancel()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(firstFinished)
        XCTAssertFalse(secondFinished)
        let (_, before) = await sink.snapshot()
        XCTAssertEqual(before, 0)
        await gate.release()
        try await first.value
        try await second.value
        let (_, after) = await sink.snapshot()
        XCTAssertEqual(after, 1)
        XCTAssertNil(controller.viewStateBackup, "cancelled backup must not publish after shutdown")
    }

    func testProductShutdownReportsSaveFailureAfterSessionClose() async throws {
        let gate = FirstCloseBarrier(), sink = ViewStateSink()
        let expectedError = ArkTraceError(code: .queryFailed, stage: .querying, message: "final save refused")
        let access = TraceViewStateAccess(
            load: { TraceViewStateStore.Restored() },
            save: { _ in
                await gate.close()
                throw expectedError
            })
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false,
                    cacheMetadata: nil, viewStateAccess: access, close: { await sink.close() })
            })
        let source = try viewStateSource()
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        try await waitForViewStateDocument(controller)
        controller.addFlag(atNs: 10, label: "pending")
        await gate.waitUntilReached()
        let stopping = Task { try await controller.closeForProductShutdown() }
        for _ in 0..<20 { await Task.yield() }
        let (_, before) = await sink.snapshot()
        XCTAssertEqual(before, 0)
        XCTAssertNil(controller.addFlag(atNs: 20), "new edits must not race final flush")
        await gate.release()
        do {
            try await stopping.value
            XCTFail("save failure was hidden")
        } catch {
            let actual = try XCTUnwrap(error as? ArkTraceError)
            XCTAssertEqual(actual.code, expectedError.code)
            XCTAssertEqual(actual.message, expectedError.message)
        }
        let (_, after) = await sink.snapshot()
        XCTAssertEqual(after, 1)
        XCTAssertEqual(controller.phase, .failed)
        XCTAssertEqual(controller.errorPresentation?.reason, "final save refused")
        do {
            try await controller.closeForProductShutdown()
            XCTFail("unsaved state was discarded")
        } catch {}
        let (_, retried) = await sink.snapshot()
        XCTAssertEqual(retried, 1)
    }

    func testProductShutdownCleanupFailureRemainsRetryable() async throws {
        let closer = FailOnceCloser()
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false,
                    cacheMetadata: nil, close: { try await closer.close() })
            })
        let source = try viewStateSource()
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        try await waitForViewStateDocument(controller)
        do {
            try await controller.closeForProductShutdown()
            XCTFail("cleanup failure was hidden")
        } catch { XCTAssertTrue((error as? ArkTraceError)?.isOwnershipCleanupFailure == true) }
        XCTAssertEqual(controller.phase, .failed)
        controller.open(source)
        try await controller.closeForProductShutdown()
        let count = await closer.count()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(controller.phase, .idle)
    }

    func testProductShutdownJoinsAnOrdinaryCloseWithoutClosingItTwice() async throws {
        let gate = FirstCloseBarrier(), recorder = CloseRecorder()
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false,
                    cacheMetadata: nil,
                    close: {
                        await gate.close()
                        await recorder.append("closed")
                    })
            })
        let source = try viewStateSource()
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        try await waitForViewStateDocument(controller)
        let closing = Task { await controller.close() }
        await gate.waitUntilReached()
        var finished = false
        let stopping = Task {
            try await controller.closeForProductShutdown()
            finished = true
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(finished)
        await gate.release()
        await closing.value
        try await stopping.value
        let closed = await recorder.values()
        XCTAssertEqual(closed, ["closed"])
    }

    func testProductShutdownJoinsExplicitCachePurge() async throws {
        let gate = FirstCloseBarrier()
        let empty = TraceCacheInventory(entryCount: 0, totalByteCount: 0, activeEntryCount: 0)
        let report = TraceCacheMaintenanceReport(
            before: empty, after: empty, recoveredPrivateDirectoryCount: 0,
            removedOrphanOwnerMarkerCount: 0, removedEntryCount: 0, skippedActiveEntryCount: 0)
        let operations = TraceCacheMaintenanceOperations(
            inventory: { empty }, maintain: { report },
            purgeUnused: {
                await gate.close()
                return report
            })
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenanceOperations: operations,
            signposts: TraceAppSignposts(subsystem: "ArkTraceProductShutdownTests"),
            opener: { _, _ in throw CancellationError() })
        let purging = Task { await controller.purgeUnusedCache() }
        await gate.waitUntilReached()
        var finished = false
        let stopping = Task {
            try await controller.closeForProductShutdown()
            finished = true
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(finished)
        await gate.release()
        await purging.value
        try await stopping.value
        XCTAssertEqual(controller.cacheMaintenanceReport, report)
    }

    func testProductShutdownSurfacesAndRetriesRetiredOpenCleanupFailure() async throws {
        let gate = FirstOpenBarrier(), closer = FailOnceCloser(), recorder = CloseRecorder()
        let started = expectation(description: "retired opener started")
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { source, _ in
                let retired = source.lastPathComponent == "retired.htrace"
                if retired {
                    started.fulfill()
                    await gate.wait()
                }
                return TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false, cacheMetadata: nil,
                    close: { if retired { try await closer.close() } else { await recorder.append("current") } })
            })
        let current = try viewStateSource(),
            retired = current.deletingLastPathComponent().appending(path: "retired.htrace")
        try Data().write(to: retired)
        defer {
            try? FileManager.default.removeItem(at: current)
            try? FileManager.default.removeItem(at: retired)
        }
        controller.open(retired)
        await fulfillment(of: [started], timeout: 5)
        controller.open(current)
        try await waitForViewStateDocument(controller)
        let stopping = Task { try await controller.closeForProductShutdown() }
        for _ in 0..<20 { await Task.yield() }
        await gate.release()
        do {
            try await stopping.value
            XCTFail("retired cleanup failure was hidden")
        } catch { XCTAssertTrue((error as? ArkTraceError)?.isOwnershipCleanupFailure == true) }
        let attempts = await closer.count()
        XCTAssertEqual(attempts, 2)
        try await controller.closeForProductShutdown()
        let closed = await recorder.values()
        XCTAssertEqual(closed, ["current"])
    }

    func testNewOpenGenerationPreventsOldResultFromReplacingDocument() async throws {
        let suite = "ArkTraceControllerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recent = TraceRecentDocumentStore(defaults: defaults)
        let barrier = FirstOpenBarrier()
        let closes = CloseRecorder()
        let controller = TraceDocumentController(
            recentStore: recent,
            maintenance: nil,
            opener: { source, progress in
                progress(.preparing)
                let name = source.lastPathComponent
                if name == "first.htrace" { await barrier.wait() }
                return TraceOpenedDocument(
                    repository: Repository(identity: name == "first.htrace" ? "a" : "e"),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: { await closes.append(name) }
                )
            }
        )
        let root = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-controller-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "first.htrace")
        let second = root.appending(path: "second.htrace")
        FileManager.default.createFile(atPath: first.path, contents: Data())
        FileManager.default.createFile(atPath: second.path, contents: Data())

        controller.open(first)
        await barrier.waitUntilReached()
        controller.open(second)
        while controller.phase != .ready { await Task.yield() }
        XCTAssertEqual(controller.sourceURL, second)
        XCTAssertEqual(controller.metadata?.traceSHA256, String(repeating: "e", count: 64))

        await barrier.release()
        var attempts = 0
        while !(await closes.values()).contains("first.htrace"), attempts < 1_000 {
            attempts += 1
            await Task.yield()
        }
        XCTAssertEqual(controller.sourceURL, second)
        let closedAfterReplace = await closes.values()
        XCTAssertTrue(closedAfterReplace.contains("first.htrace"))
        await controller.close()
        let closedAfterClose = await closes.values()
        XCTAssertTrue(closedAfterClose.contains("second.htrace"))
    }

    func testRapidViewportBurstCoalescesIntoOneDensityReload() async throws {
        let suite = "ArkTraceViewportCoalescingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let threadKey = ThreadKey(itid: 1)
        let slice = TraceSlice(
            key: EventKey(table: .callstack, rowID: 1),
            range: try TraceTimeRange(startNs: 100, endNs: 200),
            threadKey: threadKey,
            processKey: ProcessKey(ipid: 1),
            name: "work",
            category: nil,
            depth: 0,
            parentEventKey: nil,
            isAsync: false,
            isOpenEnded: false
        )
        let repository = Repository(
            identity: "v",
            durationNs: 10_000,
            capabilities: TraceCapabilities(
                cpuScheduling: false,
                threadStates: false,
                namedSlices: true,
                cpuCounters: false,
                processCounters: false
            ),
            slices: [slice],
            threads: [Self.makeThread(itid: 1, ipid: 1, name: "worker")]
        )
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: repository,
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-viewport-coalescing-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }
        let initialQueries = await repository.observedDensityQueryCount()

        for _ in 0..<12 {
            let viewport = try XCTUnwrap(controller.snapshot?.viewport)
            controller.handleViewportIntent(
                .zoom(
                    anchorNs: viewport.range.startNs + viewport.range.durationNs / 2,
                    scale: 0.98,
                    sourceViewport: viewport
                )
            )
        }

        try await Task.sleep(
            for: TraceDocumentController.viewportQueryCoalescingDelay
                + .milliseconds(50)
        )
        var attempts = 0
        while controller.snapshot?.isLoading == true, attempts < 10_000 {
            attempts += 1
            await Task.yield()
        }
        let finalQueries = await repository.observedDensityQueryCount()
        XCTAssertEqual(
            finalQueries,
            initialQueries + 1,
            "only the final viewport in the gesture burst should reach SQLite"
        )
        await controller.close()
    }

    func testRecentBookmarksAreBoundedDeduplicatedAndResolvable() throws {
        let suite = "ArkTraceRecentTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TraceRecentDocumentStore(
            defaults: defaults,
            maximumCount: 2
        )
        let root = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-recent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = (0..<3).map { root.appending(path: "\($0).htrace") }
        for url in urls { FileManager.default.createFile(atPath: url.path, contents: Data()) }

        try store.record(urls[0])
        try store.record(urls[1])
        try store.record(urls[0])
        XCTAssertEqual(store.documents().map(\.url.lastPathComponent), ["0.htrace", "1.htrace"])
        try store.record(urls[2])
        XCTAssertEqual(store.documents().map(\.url.lastPathComponent), ["2.htrace", "0.htrace"])
        store.removeAll()
        XCTAssertTrue(store.documents().isEmpty)
    }

    func testDeletedRecentStaysListedAsMissingUntilTheUserRemovesIt() throws {
        let suite = "ArkTraceRecentMissingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TraceRecentDocumentStore(defaults: defaults)
        let root = FileManager.default.temporaryDirectory
            .appending(
                path: "arktrace-recent-missing-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let kept = root.appending(path: "kept.htrace")
        let deleted = root.appending(path: "deleted.htrace")
        for url in [kept, deleted] {
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }

        try store.record(deleted)
        try store.record(kept)
        try FileManager.default.removeItem(at: deleted)

        // The bookmark no longer resolves, but the entry still names the trace
        // it was made from, and says that the trace is gone.
        let listed = store.documents()
        XCTAssertEqual(listed.map(\.url.lastPathComponent), ["kept.htrace", "deleted.htrace"])
        XCTAssertEqual(listed.map(\.isMissing), [false, true])

        // Recording another trace must not quietly evict the missing entry.
        try store.record(kept)
        XCTAssertEqual(
            store.documents().map(\.url.lastPathComponent), ["kept.htrace", "deleted.htrace"]
        )

        store.remove(deleted)
        XCTAssertEqual(store.documents().map(\.url.lastPathComponent), ["kept.htrace"])
        XCTAssertEqual(store.documents().map(\.isMissing), [false])
    }

    func testControllerRemovesAndRefreshesRecentDocuments() async throws {
        let suite = "ArkTraceRecentControllerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { source, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: source.lastPathComponent),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let root = FileManager.default.temporaryDirectory
            .appending(
                path: "arktrace-recent-controller-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let trace = root.appending(path: "opened.htrace")
        FileManager.default.createFile(atPath: trace.path, contents: Data())

        controller.open(trace)
        while controller.phase != .ready { await Task.yield() }
        XCTAssertEqual(controller.recentDocuments.map(\.url.lastPathComponent), ["opened.htrace"])
        XCTAssertEqual(controller.recentDocuments.map(\.isMissing), [false])

        // Deleting behind the app's back only shows up on the next refresh,
        // which is what returning to the front triggers.
        try FileManager.default.removeItem(at: trace)
        controller.refreshRecentDocuments()
        XCTAssertEqual(controller.recentDocuments.map(\.isMissing), [true])

        let document = try XCTUnwrap(controller.recentDocuments.first)
        controller.removeRecentDocument(document)
        XCTAssertTrue(controller.recentDocuments.isEmpty)
    }

    func testCacheMaintenanceRunsAfterOpenRatherThanGatingIt() async throws {
        let suite = "ArkTraceMaintenanceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-maint-\(UUID().uuidString)", directoryHint: .isDirectory)
        let cache = root.appending(path: "traces", directoryHint: .isDirectory)
        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        for directory in [cache, staging] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let maintenance = try TraceCacheMaintenance(
            cacheDirectory: cache.resolvingSymlinksInPath().standardizedFileURL,
            stagingDirectory: staging.resolvingSymlinksInPath().standardizedFileURL
        )
        let gate = MaintenanceGate()
        let maintenanceStarted = expectation(description: "maintenance reached its gate")
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: maintenance,
            beforeCacheMaintenance: {
                maintenanceStarted.fulfill()
                await gate.wait()
            },
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "m"),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory.appending(
            path: "arktrace-maint-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }

        controller.open(source)
        await fulfillment(of: [maintenanceStarted], timeout: 5)
        // Reaching Ready must not depend on housekeeping having finished; it
        // used to run two full inventories and an owner scan before the
        // parser was even started (AT-PERF-002).
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertNil(controller.cacheInventory)
        XCTAssertNil(controller.cacheMaintenanceReport)

        await gate.release()
        await controller.awaitCacheMaintenanceForTesting()
        XCTAssertNotNil(
            controller.cacheInventory,
            "maintenance must still run, just not in front of the open"
        )
        XCTAssertNotNil(controller.cacheMaintenanceReport)
        XCTAssertNil(controller.errorPresentation)
        await controller.close()
    }

    /// The stages that can measure themselves say so, and the app is what
    /// shows it. The fraction also has to be cleared when a new open starts: a
    /// bar left at the previous document's 90% would be a lie told by leftover
    /// state.
    @MainActor
    func testTheLoadingFractionIsPublishedAndResetPerDocument() async throws {
        let suite = "ArkTraceFractionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, progress in
                progress(TraceLoadingProgress(stage: .hashing, completed: 1, total: 4))
                progress(TraceLoadingProgress(stage: .hashing, completed: 3, total: 4))
                return TraceOpenedDocument(
                    repository: Repository(identity: "p"),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let root = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-fraction-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "trace.htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())

        controller.open(source)
        while controller.phase != .ready { await Task.yield() }
        // The reports hop to the main actor behind the open, so the last one
        // can still be in flight when Ready lands.
        var attempts = 0
        while controller.loadingFraction != 0.75, attempts < 1_000 {
            attempts += 1
            await Task.yield()
        }
        XCTAssertEqual(controller.loadingFraction, 0.75)

        controller.open(source)
        XCTAssertNil(
            controller.loadingFraction,
            "a new open starts with no measurement of its own yet"
        )
        while controller.phase != .ready { await Task.yield() }
        await controller.close()
    }

    /// `W`/`A`/`S`/`D`, the arrows and the range keys are all first-responder
    /// keys on the timeline canvas, so a trace that opens without handing the
    /// canvas the keyboard answers none of them until it has been clicked --
    /// which reads as the shortcuts being broken. The canvas reports its first
    /// appearance per document, and that is the moment to hand it over.
    @MainActor
    func testOpeningATraceHandsTheKeyboardToTheTimeline() async throws {
        let suite = "ArkTraceFocusTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "f"),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let root = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-focus-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "first.htrace")
        let second = root.appending(path: "second.htrace")
        for source in [first, second] {
            FileManager.default.createFile(atPath: source.path, contents: Data())
        }

        controller.open(first)
        while controller.phase != .ready { await Task.yield() }
        let beforeDisplay = controller.timelineFocusRequestID
        controller.markTimelineDisplayed()
        XCTAssertGreaterThan(
            controller.timelineFocusRequestID, beforeDisplay,
            "a trace that is on screen must be the one the keyboard is on"
        )

        // Once per document: the canvas can be laid out again for any number of
        // reasons, and none of them is a reason to take focus back from
        // wherever the user has since put it.
        let afterDisplay = controller.timelineFocusRequestID
        controller.markTimelineDisplayed()
        XCTAssertEqual(controller.timelineFocusRequestID, afterDisplay)

        // A different document is a different answer.
        controller.open(second)
        while controller.phase != .ready { await Task.yield() }
        controller.markTimelineDisplayed()
        XCTAssertGreaterThan(controller.timelineFocusRequestID, afterDisplay)
        await controller.close()
    }

    func testCloseCleanupFailureRemainsVisibleAndRetryable() async throws {
        let suite = "ArkTraceCloseTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let closer = FailOnceCloser()
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "f"),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: { try await closer.close() }
                )
            }
        )
        let source = FileManager.default.temporaryDirectory.appending(
            path: "arktrace-close-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }

        await controller.close()
        XCTAssertEqual(controller.phase, .failed)
        XCTAssertEqual(controller.errorPresentation?.recoveryAction, .retry)
        let snapshot = controller.snapshot
        controller.dismissError()
        XCTAssertNil(controller.errorPresentation)
        XCTAssertEqual(controller.phase, .failed)
        XCTAssertEqual(controller.sourceURL, source.standardizedFileURL)
        XCTAssertEqual(controller.snapshot, snapshot)
        let firstCount = await closer.count()
        XCTAssertEqual(firstCount, 1)
        await controller.close()
        XCTAssertEqual(controller.phase, .idle)
        let secondCount = await closer.count()
        XCTAssertEqual(secondCount, 2)
    }

    func testTypedErrorPresentationDoesNotExposeUnboundedDetails() {
        // Producers own path safety (AT-ERR-002). This presentation boundary
        // promises a detail-count and Character limit, not path redaction or
        // a total UTF-8 byte limit for arbitrary keys/messages.
        let value = String(repeating: "值", count: 10_000)
        let error = ArkTraceError(
            code: .traceCacheCorrupt,
            stage: .cacheLookup,
            message: "Cache maintenance could not complete safely",
            retryable: true,
            details: Dictionary(
                uniqueKeysWithValues: (0..<20).map {
                    (String(format: "detail%02d", $0), value)
                })
        )
        let presentation = TraceAppErrorPresentation(error: error)
        XCTAssertEqual(presentation.recoveryAction, .openCacheSettings)
        let prefix = "TRACE_CACHE_CORRUPT · cacheLookup · "
        XCTAssertTrue(presentation.diagnostic.hasPrefix(prefix))
        let pairs = presentation.diagnostic.dropFirst(prefix.count).components(separatedBy: ", ")
        XCTAssertEqual(pairs.count, 16)
        for (index, pair) in pairs.enumerated() {
            XCTAssertEqual(pair, String(format: "detail%02d=", index) + String(repeating: "值", count: 128))
        }
    }

    func testAccessibilityAnnouncementsAreCoalescedAtMeaningfulBoundaries() async throws {
        let suite = "ArkTraceA11yTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "a"),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory.appending(path: "arktrace-a11y-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }

        controller.open(source)
        XCTAssertEqual(controller.accessibilityAnnouncement?.message, "Opening trace")
        while controller.phase != .ready { await Task.yield() }
        let ready = try XCTUnwrap(controller.accessibilityAnnouncement)
        XCTAssertTrue(ready.message.hasPrefix("Trace loaded"))
        XCTAssertEqual(ready.priority, .polite)

        controller.hoverEvent(nil)
        controller.handleViewportIntent(
            .panPoints(1, sourceViewport: try XCTUnwrap(controller.snapshot?.viewport))
        )
        XCTAssertEqual(controller.accessibilityAnnouncement?.revision, ready.revision)

        controller.search("no match")
        while controller.isSearching { await Task.yield() }
        let searched = try XCTUnwrap(controller.accessibilityAnnouncement)
        XCTAssertEqual(searched.message, "Search found 0 results")
        XCTAssertGreaterThan(searched.revision, ready.revision)
        await controller.close()
    }

    func testInspectorLayoutAndCollapseFocusPolicy() {
        func action(
            width: Double,
            height: Double = 900,
            dock: TraceInspectorDock = .trailing,
            visible: Bool,
            autoCollapsed: Bool = false
        ) -> TraceViewerInspectorLayoutAction {
            TraceViewerLayoutPolicy.inspectorAction(
                detailWidth: width,
                detailHeight: height,
                dock: dock,
                inspectorVisible: visible,
                inspectorWasAutoCollapsed: autoCollapsed
            )
        }
        // A transient or degenerate geometry moves nothing, on either axis.
        XCTAssertEqual(action(width: 0, visible: true), .none)
        XCTAssertEqual(action(width: 1_200, height: 0, visible: true), .none)
        XCTAssertEqual(action(width: .nan, visible: true), .none)
        XCTAssertEqual(action(width: 759.999, visible: true), .collapseAutomatically)
        XCTAssertEqual(
            action(width: 760, visible: false, autoCollapsed: true), .expandAutomatically
        )
        XCTAssertEqual(action(width: 1_200, visible: false), .none)

        // Docked at the bottom the pane spends height, not width, so the same
        // window that could not hold it beside the canvas can hold it under
        // one -- which is the point of the arrangement.
        XCTAssertEqual(
            TraceViewerLayoutPolicy.minimumDetailExtent(for: .trailing), 760
        )
        XCTAssertEqual(TraceViewerLayoutPolicy.minimumDetailExtent(for: .bottom), 400)
        XCTAssertEqual(action(width: 500, dock: .bottom, visible: true), .none)
        XCTAssertEqual(
            action(width: 500, height: 399.999, dock: .bottom, visible: true),
            .collapseAutomatically
        )
        XCTAssertEqual(
            action(
                width: 500, height: 400, dock: .bottom, visible: false, autoCollapsed: true
            ),
            .expandAutomatically
        )
        // A pane the user hid by hand stays hidden, however much room appears.
        XCTAssertEqual(
            action(width: 2_000, height: 1_400, dock: .bottom, visible: false), .none
        )

        // Hiding the pane the keyboard was in hands it to the timeline: the
        // control that brings the pane back is a toolbar item now, which is
        // not a region this policy can name.
        XCTAssertEqual(
            TraceViewerFocusPolicy.afterInspectorVisibilityChange(
                current: .inspector, inspectorVisible: false
            ),
            .timeline
        )
        XCTAssertEqual(
            TraceViewerFocusPolicy.afterInspectorVisibilityChange(
                current: .timeline, inspectorVisible: false
            ),
            .timeline
        )
        XCTAssertEqual(
            TraceViewerFocusPolicy.afterInspectorVisibilityChange(
                current: .inspector, inspectorVisible: true
            ),
            .inspector
        )
    }

    func testReplacementImmediatelyHidesOldGenerationWhileNewOpenWaits() async throws {
        let suite = "ArkTraceReplacementTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let barrier = FirstOpenBarrier()
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { source, _ in
                if source.lastPathComponent == "second.htrace" { await barrier.wait() }
                let identity = source.lastPathComponent == "first.htrace" ? "a" : "b"
                return TraceOpenedDocument(
                    repository: Repository(identity: identity),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let root = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-replacement-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "first.htrace")
        let second = root.appending(path: "second.htrace")
        FileManager.default.createFile(atPath: first.path, contents: Data())
        FileManager.default.createFile(atPath: second.path, contents: Data())

        controller.open(first)
        while controller.phase != .ready { await Task.yield() }
        XCTAssertNotNil(controller.metadata)
        XCTAssertNotNil(controller.snapshot)

        controller.open(second)
        await barrier.waitUntilReached()
        XCTAssertNil(controller.metadata)
        XCTAssertNil(controller.snapshot)
        XCTAssertTrue(controller.trackGroups.isEmpty)
        XCTAssertNil(controller.selectedEvent)
        XCTAssertTrue(controller.searchResults.items.isEmpty)

        await barrier.release()
        while controller.phase != .ready { await Task.yield() }
        XCTAssertEqual(controller.metadata?.traceSHA256, String(repeating: "b", count: 64))
        await controller.close()
    }

    func testZeroDurationTraceBecomesReadyEmptyState() async throws {
        let suite = "ArkTraceZeroTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "z", durationNs: 0),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory.appending(path: "arktrace-zero-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }
        XCTAssertEqual(controller.metadata?.durationNs, 0)
        XCTAssertNil(controller.snapshot)
        XCTAssertNil(controller.errorPresentation)
        await controller.close()
    }

    func testUnattributedSearchRevealAdmitsTrackAndSelectsExactEvent() async throws {
        let suite = "ArkTraceRevealTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = EventKey(table: .callstack, rowID: 99)
        let slice = TraceSlice(
            key: key,
            range: try TraceTimeRange(startNs: 200, endNs: 260),
            threadKey: nil,
            processKey: ProcessKey(ipid: 7),
            pid: 70,
            tid: nil,
            processName: "app",
            threadName: nil,
            name: "needle slice",
            category: "work",
            depth: 0,
            parentEventKey: nil,
            isAsync: false,
            isOpenEnded: false
        )
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: "r",
                        capabilities: TraceCapabilities(
                            cpuScheduling: false,
                            threadStates: false,
                            namedSlices: true,
                            cpuCounters: false,
                            processCounters: false
                        ),
                        slices: [slice]
                    ),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory.appending(
            path: "arktrace-reveal-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }
        controller.search("needle")
        while controller.isSearching { await Task.yield() }
        let result = try XCTUnwrap(controller.searchResults.items.first)
        controller.reveal(result)
        var attempts = 0
        while controller.selectedEvent?.key != key, attempts < 10_000 {
            attempts += 1
            await Task.yield()
        }
        XCTAssertEqual(controller.selectedEvent?.key, key)
        XCTAssertEqual(controller.selectedEvent?.processName, "app")
        XCTAssertTrue(
            controller.trackGroups.flatMap(\.tracks).contains {
                $0.source == .namedSlice(nil) && !$0.isCollapsed
            }
        )
        await controller.close()
    }

    /// Keyboard stepping through search results. The contract that makes it
    /// usable is the focus one (AT-APP-009): stepping reveals but must not
    /// move keyboard focus to the timeline, or the second press would land
    /// somewhere else. Committing is the separate action that does move it.
    func testSearchResultSteppingRevealsWithoutStealingKeyboardFocus() async throws {
        let suite = "ArkTraceSearchSteppingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let slices = try (1...3).map { index in
            TraceSlice(
                key: EventKey(table: .callstack, rowID: Int64(index)),
                range: try TraceTimeRange(
                    startNs: Int64(index) * 1_000, endNs: Int64(index) * 1_000 + 200
                ),
                threadKey: nil, processKey: ProcessKey(ipid: 7), pid: 70, tid: nil,
                processName: "app", threadName: nil,
                name: "needle \(index)", category: "work", depth: 0,
                parentEventKey: nil, isAsync: false, isOpenEnded: false
            )
        }
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: "r",
                        durationNs: 10_000,
                        capabilities: TraceCapabilities(
                            cpuScheduling: false, threadStates: false,
                            namedSlices: true, cpuCounters: false,
                            processCounters: false
                        ),
                        slices: slices
                    ),
                    cacheHit: false, cacheMetadata: nil, close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-stepping-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }
        controller.search("needle")
        while controller.isSearching { await Task.yield() }
        XCTAssertEqual(controller.searchResults.items.count, 3)
        XCTAssertNil(controller.searchSelectionIndex, "untouched until stepped")

        let focusBefore = controller.timelineFocusRequestID
        XCTAssertTrue(controller.stepSearchResult(by: 1))
        XCTAssertEqual(controller.searchSelectionIndex, 0, "the first step lands on the top")
        XCTAssertTrue(controller.stepSearchResult(by: 1))
        XCTAssertEqual(controller.searchSelectionIndex, 1)
        XCTAssertEqual(
            controller.timelineFocusRequestID, focusBefore,
            "stepping must leave keyboard focus in the results list"
        )

        // The ends stop rather than wrap: wrapping a truncated result list
        // would read as "there is more" when there is not.
        XCTAssertTrue(controller.stepSearchResult(by: 1))
        XCTAssertEqual(controller.searchSelectionIndex, 2)
        XCTAssertFalse(controller.stepSearchResult(by: 1))
        XCTAssertEqual(controller.searchSelectionIndex, 2)
        XCTAssertTrue(controller.stepSearchResult(by: -1))
        XCTAssertEqual(controller.searchSelectionIndex, 1)

        // Committing is the step that hands focus to the timeline.
        XCTAssertTrue(controller.activateSearchResult())
        XCTAssertGreaterThan(controller.timelineFocusRequestID, focusBefore)

        // A new result set drops the cursor: the index would otherwise point
        // at a row from the previous query.
        controller.search("needle 2")
        while controller.isSearching { await Task.yield() }
        XCTAssertNil(controller.searchSelectionIndex)
        XCTAssertFalse(
            controller.activateSearchResult(), "nothing is selected to commit"
        )
        await controller.close()
    }

    func testSearchSelectionRefreshesInspectorArgumentsAndReplacementClearsThem() async throws {
        let suite = "ArkTraceSearchArgumentTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let threadKey = ThreadKey(itid: 1)
        let slices = try (1...2).map { index in
            TraceSlice(
                key: EventKey(table: .callstack, rowID: Int64(index)),
                range: try TraceTimeRange(
                    startNs: Int64(index) * 200, endNs: Int64(index) * 200 + 60
                ),
                threadKey: threadKey, processKey: ProcessKey(ipid: 1),
                name: "needle \(index)", category: "work", depth: 0,
                parentEventKey: nil, isAsync: false, isOpenEnded: false,
                argSetID: Int64(index)
            )
        }
        let firstArguments = (0...TraceArgumentQuery.maximumLimit).map {
            TraceEventArgument(key: "old \($0)", value: "first", typeName: "string")
        }
        let secondArguments = [
            TraceEventArgument(key: "selected", value: "second", typeName: "string")
        ]
        let repository = Repository(
            identity: "a",
            capabilities: TraceCapabilities(
                cpuScheduling: false, threadStates: false, namedSlices: true,
                cpuCounters: false, processCounters: false
            ),
            slices: slices,
            threads: [Self.makeThread(itid: 1, ipid: 1, name: "worker")],
            arguments: [1: firstArguments, 2: secondArguments]
        )
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: repository, cacheHit: false, cacheMetadata: nil, close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-search-arguments-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }

        let track = try XCTUnwrap(
            controller.trackGroups.flatMap(\.tracks).first {
                $0.source == .namedSlice(threadKey)
            })
        controller.selectDensityBand(
            TimelineDensityHit(
                trackID: track.id,
                bucket: try TraceTimeRange.query(startNs: 0, endNs: 1_000),
                timeNs: 220
            )
        )
        for _ in 0..<10_000 where !controller.selectedEventArgumentsTruncated {
            await Task.yield()
        }
        XCTAssertEqual(controller.selectedEvent?.key, slices[0].key)
        XCTAssertEqual(
            controller.selectedEventArguments,
            Array(firstArguments.prefix(TraceArgumentQuery.maximumLimit))
        )
        XCTAssertTrue(controller.selectedEventArgumentsTruncated)
        XCTAssertNotNil(controller.selectedEventLocation)
        controller.selectRange(try TraceTimeRange.query(startNs: 100, endNs: 300))

        controller.search("needle 2")
        while controller.isSearching { await Task.yield() }
        let focusBefore = controller.timelineFocusRequestID
        let targetIndex = try XCTUnwrap(
            controller.searchResults.items.firstIndex {
                $0.eventKey == slices[1].key
            })
        for _ in 0...targetIndex {
            XCTAssertTrue(controller.stepSearchResult(by: 1))
        }
        for _ in 0..<10_000 where controller.selectedEventArguments != secondArguments {
            await Task.yield()
        }
        XCTAssertEqual(controller.selectedEvent?.key, slices[1].key)
        XCTAssertEqual(controller.selectedEventArguments, secondArguments)
        XCTAssertFalse(controller.selectedEventArgumentsTruncated)
        XCTAssertNil(controller.selectedEventLocation)
        XCTAssertNil(controller.selectedRange)
        XCTAssertEqual(controller.timelineFocusRequestID, focusBefore)

        let (sliceDeadlines, argumentDeadlines) = await repository.argumentLookupDeadlines()
        XCTAssertEqual(sliceDeadlines.count, 2)
        XCTAssertEqual(
            sliceDeadlines, argumentDeadlines,
            "Selected event identity and arguments must share one absolute deadline")

        controller.open(source)
        XCTAssertTrue(controller.selectedEventArguments.isEmpty)
        XCTAssertFalse(controller.selectedEventArgumentsTruncated)
        while controller.phase != .ready { await Task.yield() }
        await controller.close()
    }

    func testExpiredArgumentPageCannotPublishIntoInspector() async throws {
        let suite = "ArkTraceLateArgumentTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = EventKey(table: .callstack, rowID: 1)
        let slice = TraceSlice(
            key: key,
            range: try TraceTimeRange(startNs: 200, endNs: 260),
            threadKey: ThreadKey(itid: 1), processKey: ProcessKey(ipid: 1),
            name: "late", category: nil, depth: 0, parentEventKey: nil,
            isAsync: false, isOpenEnded: false, argSetID: 1)
        let repository = Repository(
            identity: "a",
            capabilities: TraceCapabilities(
                cpuScheduling: false, threadStates: false,
                namedSlices: true, cpuCounters: false, processCounters: false),
            slices: [slice], threads: [Self.makeThread(itid: 1, ipid: 1, name: "worker")],
            arguments: [1: [TraceEventArgument(key: "late", value: "stale", typeName: nil)]],
            argumentDelay: .milliseconds(5_100))
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: repository,
                    cacheHit: false, cacheMetadata: nil, close: {})
            })
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-late-arguments-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        let readyBound = ContinuousClock.now.advanced(by: .seconds(10))
        while controller.phase != .ready, controller.phase != .failed,
            ContinuousClock.now < readyBound
        { await Task.yield() }
        XCTAssertEqual(controller.phase, .ready)
        guard controller.phase == .ready else {
            try await controller.closeForProductShutdown()
            return
        }
        controller.selectEvent(key)
        XCTAssertEqual(controller.selectedEvent?.key, key)
        let bound = ContinuousClock.now.advanced(by: .seconds(10))
        while await repository.argumentPagesReturned() == 0, ContinuousClock.now < bound {
            try await Task.sleep(for: .milliseconds(10))
        }
        let returned = await repository.argumentPagesReturned()
        XCTAssertEqual(returned, 1, "The adversarial repository must actually return the expired page")
        for _ in 0..<100 { await Task.yield() }
        XCTAssertTrue(controller.selectedEventArguments.isEmpty)
        XCTAssertFalse(controller.selectedEventArgumentsTruncated)
        try await controller.closeForProductShutdown()
    }

    func testSearchRevealSpanningMaximumDurationDoesNotOverflow() async throws {
        let suite = "ArkTraceMaximumRevealTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let range = try TraceTimeRange.query(startNs: 0, endNs: .max)
        let slice = TraceSlice(
            key: EventKey(table: .callstack, rowID: 1), range: range,
            threadKey: ThreadKey(itid: 1), processKey: ProcessKey(ipid: 1),
            name: "huge", category: nil, depth: 0, parentEventKey: nil,
            isAsync: false, isOpenEnded: false, argSetID: nil)
        let repository = Repository(
            identity: "a", durationNs: .max,
            capabilities: TraceCapabilities(
                cpuScheduling: false, threadStates: false,
                namedSlices: true, cpuCounters: false, processCounters: false),
            slices: [slice], threads: [Self.makeThread(itid: 1, ipid: 1, name: "worker")])
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: repository,
                    cacheHit: false, cacheMetadata: nil, close: {})
            })
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-maximum-reveal-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        let bound = ContinuousClock.now.advanced(by: .seconds(10))
        while controller.phase != .ready, controller.phase != .failed,
            ContinuousClock.now < bound
        { await Task.yield() }
        XCTAssertEqual(controller.phase, .ready)
        guard controller.phase == .ready else {
            try await controller.closeForProductShutdown()
            return
        }
        controller.search("huge")
        while controller.isSearching, ContinuousClock.now < bound { await Task.yield() }
        let targetIndex = try XCTUnwrap(
            controller.searchResults.items.firstIndex {
                $0.eventKey == slice.key && $0.range == range
            })
        for _ in 0...targetIndex { XCTAssertTrue(controller.stepSearchResult(by: 1)) }
        XCTAssertTrue(controller.activateSearchResult())
        XCTAssertEqual(controller.snapshot?.viewport.range, range)
        try await controller.closeForProductShutdown()
    }

    /// Annotations are session state. Upstream's `m` keeps only the newest
    /// transient mark while `Shift+m` accumulates, and AT-APP-002 requires a
    /// replacement document to start clean.
    func testAnnotationLifecycleAndSessionReplacement() async throws {
        let suite = "ArkTraceAnnotationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { source, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: source.lastPathComponent == "a.htrace" ? "a" : "b",
                        durationNs: 10_000
                    ),
                    cacheHit: false, cacheMetadata: nil, close: {}
                )
            }
        )
        let root = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-annotations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "a.htrace")
        let second = root.appending(path: "b.htrace")
        FileManager.default.createFile(atPath: first.path, contents: Data())
        FileManager.default.createFile(atPath: second.path, contents: Data())

        controller.open(first)
        while controller.phase != .ready { await Task.yield() }
        let firstAnnotationSessionID = controller.annotationSessionID

        // Flags: created in any order, always read back in time order.
        controller.addFlag(atNs: 800)
        controller.addFlag(atNs: 200)
        XCTAssertEqual(controller.annotations.orderedFlags.map(\.timestampNs), [200, 800])
        let firstFlag = try XCTUnwrap(controller.annotations.orderedFlags.first)
        controller.updateFlag(id: firstFlag.id, label: "hotspot")
        XCTAssertEqual(controller.annotations.orderedFlags.first?.label, "hotspot")
        // Consecutive flags take different colours so they stay distinguishable.
        XCTAssertEqual(
            Set(controller.annotations.flags.map(\.colorIndex)).count,
            controller.annotations.flags.count
        )

        // A flag out of bounds is clamped, not rejected silently at a bad time.
        controller.addFlag(atNs: 99_999)
        XCTAssertEqual(controller.annotations.orderedFlags.last?.timestampNs, 10_000)

        // Marks need a selection; without one nothing is created.
        XCTAssertNil(controller.addMark(isPersistent: true))
        controller.selectRange(try TraceTimeRange.query(startNs: 100, endNs: 400))
        XCTAssertNotNil(controller.addMark(isPersistent: false))
        controller.selectRange(try TraceTimeRange.query(startNs: 500, endNs: 900))
        XCTAssertNotNil(controller.addMark(isPersistent: false))
        XCTAssertEqual(
            controller.annotations.marks.count, 1,
            "a transient mark replaces the previous transient mark"
        )
        controller.addMark(isPersistent: true)
        controller.selectRange(try TraceTimeRange.query(startNs: 1_000, endNs: 1_400))
        controller.addMark(isPersistent: true)
        XCTAssertEqual(
            controller.annotations.marks.filter(\.isPersistent).count, 2,
            "kept marks accumulate"
        )

        let removable = try XCTUnwrap(controller.annotations.marks.first)
        controller.removeMark(id: removable.id)
        XCTAssertFalse(controller.annotations.marks.contains { $0.id == removable.id })
        controller.removeFlag(id: firstFlag.id)
        XCTAssertFalse(controller.annotations.flags.contains { $0.id == firstFlag.id })
        XCTAssertFalse(controller.annotations.isEmpty)

        // AT-APP-002: the next document starts with none of them.
        controller.open(second)
        XCTAssertNotEqual(
            controller.annotationSessionID, firstAnnotationSessionID,
            "deferred annotation edits must expire as soon as document replacement starts"
        )
        while controller.phase != .ready { await Task.yield() }
        XCTAssertTrue(
            controller.annotations.isEmpty,
            "a replacement session must not inherit the previous trace's annotations"
        )
        controller.addFlag(atNs: 200)
        controller.selectRange(try TraceTimeRange.query(startNs: 100, endNs: 400))
        XCTAssertNotNil(controller.addMark(isPersistent: true))
        let closingSessionID = controller.annotationSessionID
        await controller.close()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.sourceURL)
        XCTAssertNil(controller.snapshot)
        XCTAssertNil(controller.loadingFraction)
        XCTAssertNil(controller.selectedRange)
        XCTAssertTrue(controller.annotations.isEmpty)
        XCTAssertFalse(controller.isSearching)
        XCTAssertNotEqual(controller.annotationSessionID, closingSessionID)

        controller.open(first)
        while controller.phase != .ready { await Task.yield() }
        controller.addFlag(atNs: 100)
        XCTAssertEqual(controller.annotations.flags.map(\.id), [1])
        await controller.close()
    }

    /// Pinning gathers lanes from different processes into one place — the
    /// thing process grouping alone cannot do, since those lanes live in
    /// different collapsible nodes.
    func testPinningGathersLanesFromDifferentProcessesAndKeepsOrder() async throws {
        let suite = "ArkTracePinTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var threads: [TraceThread] = []
        for index in 1...4 {
            threads.append(
                Self.makeThread(itid: Int64(index), ipid: Int64(index), name: "t\(index)")
            )
        }
        let frozenThreads = threads
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: "r",
                        capabilities: TraceCapabilities(
                            cpuScheduling: false, threadStates: true,
                            namedSlices: false, cpuCounters: false,
                            processCounters: false
                        ),
                        threads: frozenThreads
                    ),
                    cacheHit: false, cacheMetadata: nil, close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-pin-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }

        // Four lanes, one from each process.
        let ids = (1...4).map { TimelineTrackID(rawValue: "thread-state:\($0)") }
        for id in ids { controller.toggleFavorite(id) }
        XCTAssertEqual(controller.favoriteTracks().map(\.id), ids)
        XCTAssertTrue(ids.allSatisfy(controller.isFavorite))
        // Pinning a hidden lane also reveals it -- pinning something and then
        // not seeing it would be a trap.
        XCTAssertTrue(controller.favoriteTracks().allSatisfy { !$0.isCollapsed })

        // Reorder: move the last to the front.
        controller.moveFavorite(from: 3, to: 0)
        XCTAssertEqual(
            controller.favoriteTracks().map(\.id),
            [ids[3], ids[0], ids[1], ids[2]]
        )

        controller.toggleFavorite(ids[0])
        XCTAssertFalse(controller.isFavorite(ids[0]))
        XCTAssertEqual(controller.favoriteTracks().count, 3)

        // The pinned area is bounded; past the cap it stops being scannable.
        for index in 5...(TraceDocumentController.maximumFavoriteTracks + 6) {
            controller.toggleFavorite(TimelineTrackID(rawValue: "thread-state:\(index)"))
        }
        XCTAssertLessThanOrEqual(
            controller.favoriteTracks().count,
            TraceDocumentController.maximumFavoriteTracks
        )
        await controller.close()
        XCTAssertTrue(controller.favoriteTrackIDs.isEmpty)
        XCTAssertTrue(controller.favoriteTracks().isEmpty)
    }

    private static func makeThread(
        itid: Int64, ipid: Int64, name: String
    ) -> TraceThread {
        TraceThread(
            key: ThreadKey(itid: itid), processKey: ProcessKey(ipid: ipid),
            tid: itid * 10, pid: ipid * 100, name: name,
            processName: "proc\(ipid)",
            startNs: nil, endNs: nil, isMainThread: nil
        )
    }

    private static func makeCPUSlice(rowID: Int64, ipid: Int64) throws -> CpuSlice {
        CpuSlice(
            key: EventKey(table: .schedSlice, rowID: rowID),
            range: try TraceTimeRange(startNs: rowID, endNs: rowID + 1),
            cpu: 0,
            threadKey: nil,
            processKey: ProcessKey(ipid: ipid),
            tid: nil, pid: nil, threadName: nil, processName: nil,
            endState: nil, priority: nil, isOpenEnded: false
        )
    }

    /// Lanes owned by a thread or a process are grouped by process; CPU lanes
    /// are not, because a CPU belongs to no process. Processes are ordered by
    /// scheduled work and only the busiest few start expanded — a real trace
    /// has 785 processes behind its first 1,000 threads, so expanding all of
    /// them would bury the ones that matter (AT-APP-003).
    func testTracksGroupByProcessWithCPULanesLeftCrossProcess() async throws {
        let suite = "ArkTraceGroupingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let threads: [TraceThread] = [
            Self.makeThread(itid: 1, ipid: 1, name: "alpha"),
            Self.makeThread(itid: 2, ipid: 2, name: "beta"),
            Self.makeThread(itid: 3, ipid: 2, name: "gamma"),
        ]
        // proc2 did three times the scheduled work of proc1, so it sorts first
        // even though its ipid is higher.
        var cpuSlices: [CpuSlice] = []
        for rowID in Int64(1)...Int64(3) {
            cpuSlices.append(try Self.makeCPUSlice(rowID: rowID, ipid: 2))
        }
        cpuSlices.append(try Self.makeCPUSlice(rowID: 4, ipid: 1))
        let frozenCPUSlices = cpuSlices
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: "r",
                        capabilities: TraceCapabilities(
                            cpuScheduling: true,
                            threadStates: true,
                            namedSlices: true,
                            cpuCounters: false,
                            processCounters: false
                        ),
                        threads: threads,
                        cpuSlices: frozenCPUSlices
                    ),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-grouping-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }

        XCTAssertEqual(
            controller.trackGroups.map(\.id),
            ["cpu", "cpu-counter", "process:2", "process:1", "unattributed"],
            "busier process first; CPU groups stay cross-process and come first"
        )
        // CPU lanes are not filed under any process.
        let cpuGroup = try XCTUnwrap(controller.trackGroups.first { $0.id == "cpu" })
        XCTAssertEqual(cpuGroup.tracks.map(\.source), [.cpu(0)])
        XCTAssertNil(cpuGroup.processKey)

        // Each thread contributes state then slices, adjacent, and threads of
        // one process are contiguous.
        let busiest = try XCTUnwrap(
            controller.trackGroups.first { $0.id == "process:2" }
        )
        XCTAssertEqual(busiest.title, "proc2 [200]")
        XCTAssertEqual(
            busiest.tracks.map(\.source),
            [
                .threadState(ThreadKey(itid: 2)), .namedSlice(ThreadKey(itid: 2)),
                .threadState(ThreadKey(itid: 3)), .namedSlice(ThreadKey(itid: 3)),
            ]
        )
        await controller.close()
    }

    /// Only the busiest processes start expanded; the rest stay collapsed but
    /// present, so the sidebar is navigable at 785 processes.
    /// Pressing a process in the sidebar takes you to its lanes.
    ///
    /// Two halves, and the second is why this is not just a scroll call in the
    /// view: a collapsed group draws nothing, so its lanes have no y until they
    /// have been laid out. The scroll target therefore waits for the snapshot
    /// that contains them rather than guessing an offset.
    /// Both Find items ask through the controller, and each ask is a new
    /// number: pressing ⌘F twice must focus twice, so the request cannot be a
    /// flag that the view has to remember to put back down.
    func testFocusRequestsAreDistinctAndRepeatable() async throws {
        let suite = "ArkTraceFocusRequestTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in throw ArkTraceError(code: .cancelled, stage: .request, message: "unused") }
        )

        let filterStart = controller.processFilterFocusRequestID
        let searchStart = controller.searchFocusRequestID
        controller.focusProcessFilter()
        controller.focusProcessFilter()
        XCTAssertEqual(controller.processFilterFocusRequestID, filterStart &+ 2)
        XCTAssertEqual(
            controller.searchFocusRequestID, searchStart,
            "the two fields must not answer each other's shortcut"
        )
        controller.focusTraceSearch()
        XCTAssertEqual(controller.searchFocusRequestID, searchStart &+ 1)
    }

    /// The sidebar's filter, which is a different question from the toolbar
    /// search: it narrows the lane tree to processes and answers from the two
    /// things a process row shows -- its name and its PID.
    func testProcessFilterMatchesNameAndPIDAndNothingElse() async throws {
        let suite = "ArkTraceProcessFilterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var threads: [TraceThread] = []
        var cpuSlices: [CpuSlice] = []
        for index in 1...3 {
            let ipid = Int64(index)
            threads.append(Self.makeThread(itid: ipid, ipid: ipid, name: "t\(index)"))
            cpuSlices.append(try Self.makeCPUSlice(rowID: ipid, ipid: ipid))
        }
        let frozenThreads = threads
        let frozenSlices = cpuSlices
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: "r",
                        capabilities: TraceCapabilities(
                            cpuScheduling: true, threadStates: true,
                            namedSlices: true, cpuCounters: false,
                            processCounters: false
                        ),
                        threads: frozenThreads,
                        cpuSlices: frozenSlices
                    ),
                    cacheHit: false, cacheMetadata: nil, close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-process-filter-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }

        // Threads are named proc1 [100], proc2 [200], proc3 [300].
        XCTAssertEqual(
            controller.filteredTrackGroups().map(\.id),
            controller.trackGroups.map(\.id),
            "an empty filter is not a filter"
        )

        controller.processFilterText = "proc2"
        XCTAssertEqual(controller.filteredTrackGroups().map(\.id), ["process:2"])

        controller.processFilterText = "PROC2"
        XCTAssertEqual(
            controller.filteredTrackGroups().map(\.id), ["process:2"],
            "typing a process name is not a spelling test"
        )

        controller.processFilterText = "  200  "
        XCTAssertEqual(
            controller.filteredTrackGroups().map(\.id), ["process:2"],
            "the PID is half of what a process row shows"
        )

        controller.processFilterText = "proc"
        XCTAssertEqual(
            controller.filteredTrackGroups().map(\.id),
            ["process:1", "process:2", "process:3"],
            "cross-process groups are not processes and must drop out"
        )

        controller.processFilterText = "t2"
        XCTAssertTrue(
            controller.filteredTrackGroups().isEmpty,
            "thread names belong to the toolbar search, not this filter"
        )

        controller.processFilterText = "proc2"
        await controller.close()
        XCTAssertEqual(
            controller.processFilterText, "",
            "a filter must not outlive the trace it was filtering"
        )
    }

    func testRevealingATrackGroupShowsItsLanesAndScrollsToThem() async throws {
        let suite = "ArkTraceRevealGroupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let processCount = TraceDocumentController.defaultExpandedProcessCount + 2
        var threads: [TraceThread] = []
        var cpuSlices: [CpuSlice] = []
        for index in 1...processCount {
            let ipid = Int64(index)
            threads.append(Self.makeThread(itid: ipid, ipid: ipid, name: "t\(index)"))
            for offset in 0..<(processCount - index + 1) {
                cpuSlices.append(
                    try Self.makeCPUSlice(rowID: Int64(index * 1_000 + offset), ipid: ipid)
                )
            }
        }
        let frozenThreads = threads
        let frozenSlices = cpuSlices
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: "r",
                        capabilities: TraceCapabilities(
                            cpuScheduling: true, threadStates: true,
                            namedSlices: true, cpuCounters: false,
                            processCounters: false
                        ),
                        threads: frozenThreads,
                        cpuSlices: frozenSlices
                    ),
                    cacheHit: false, cacheMetadata: nil, close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-reveal-group-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }

        // The quietest process starts collapsed, which is the case worth
        // testing: nothing of it is on the canvas to scroll to yet.
        let hidden = try XCTUnwrap(
            controller.trackGroups.last { group in
                group.kind == .process && group.tracks.allSatisfy(\.isCollapsed)
            }
        )
        XCTAssertNil(controller.timelineScrollRequest)

        controller.revealTrackGroup(hidden.id)
        var attempts = 0
        while controller.timelineScrollRequest == nil, attempts < 10_000 {
            attempts += 1
            await Task.yield()
        }
        let request = try XCTUnwrap(controller.timelineScrollRequest)

        let revealed = try XCTUnwrap(
            controller.trackGroups.first { $0.id == hidden.id }
        )
        XCTAssertTrue(
            revealed.tracks.allSatisfy { !$0.isCollapsed },
            "jumping to lanes that are not drawn is not a jump"
        )
        let ids = Set(revealed.tracks.map(\.id))
        let lane = try XCTUnwrap(
            controller.snapshot?.tracks.first { ids.contains($0.descriptor.id) }
        )
        XCTAssertEqual(request.y, Double(TimelineGeometry.rulerHeight) + lane.y)
        XCTAssertGreaterThan(request.y, 0, "the group sits below the tracks above it")

        // Asking again from a group that is already showing scrolls again --
        // the id moves even though the offset may not.
        controller.revealTrackGroup(hidden.id)
        let second = try XCTUnwrap(controller.timelineScrollRequest)
        XCTAssertEqual(second.y, request.y)
        XCTAssertGreaterThan(second.id, request.id)
        await controller.close()
    }

    func testOnlyTheBusiestProcessesStartExpanded() async throws {
        let suite = "ArkTraceExpansionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let processCount = TraceDocumentController.defaultExpandedProcessCount + 4
        var threads: [TraceThread] = []
        var cpuSlices: [CpuSlice] = []
        // Earlier processes get more scheduled slices, so ipid order matches
        // activity order and expansion is easy to assert.
        for index in 1...processCount {
            let ipid = Int64(index)
            threads.append(
                Self.makeThread(itid: ipid, ipid: ipid, name: "t\(index)")
            )
            for offset in 0..<(processCount - index + 1) {
                let rowID = Int64(index * 1_000 + offset)
                cpuSlices.append(try Self.makeCPUSlice(rowID: rowID, ipid: ipid))
            }
        }
        let frozenThreads = threads
        let frozenExpansionSlices = cpuSlices
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: "r",
                        capabilities: TraceCapabilities(
                            cpuScheduling: true, threadStates: true,
                            namedSlices: true, cpuCounters: false,
                            processCounters: false
                        ),
                        threads: frozenThreads,
                        cpuSlices: frozenExpansionSlices
                    ),
                    cacheHit: false, cacheMetadata: nil, close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-expansion-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }

        let processGroups = controller.trackGroups.filter { $0.kind == .process }
        XCTAssertEqual(processGroups.count, processCount)
        let expanded = processGroups.filter { group in
            group.tracks.contains { !$0.isCollapsed }
        }
        XCTAssertEqual(
            expanded.count, TraceDocumentController.defaultExpandedProcessCount
        )
        // The expanded ones are the busiest ones, not an arbitrary prefix.
        XCTAssertEqual(
            expanded.map(\.id),
            (1...TraceDocumentController.defaultExpandedProcessCount)
                .map { "process:\($0)" }
        )
        // Collapsed processes are still listed and still carry their lanes.
        let collapsed = try XCTUnwrap(processGroups.last)
        XCTAssertFalse(collapsed.tracks.isEmpty)
        XCTAssertTrue(collapsed.tracks.allSatisfy(\.isCollapsed))
        await controller.close()
    }

    /// A row in the slice-name table jumps to that name's first occurrence.
    /// It goes through the same `reveal(_:)` the search list uses, so track
    /// admission, expansion and selection behave identically.
    func testSliceAggregateRowRevealsItsFirstOccurrence() async throws {
        let suite = "ArkTraceAggregateRevealTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = EventKey(table: .callstack, rowID: 41)
        let threadKey = ThreadKey(itid: 3)
        let slice = TraceSlice(
            key: key,
            range: try TraceTimeRange(startNs: 200, endNs: 260),
            threadKey: threadKey,
            processKey: ProcessKey(ipid: 7),
            pid: 70,
            tid: 71,
            processName: "app",
            threadName: "worker",
            name: "hot slice",
            category: "work",
            depth: 0,
            parentEventKey: nil,
            isAsync: false,
            isOpenEnded: false
        )
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: "r",
                        capabilities: TraceCapabilities(
                            cpuScheduling: false,
                            threadStates: false,
                            namedSlices: true,
                            cpuCounters: false,
                            processCounters: false
                        ),
                        slices: [slice]
                    ),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-aggregate-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }

        controller.revealSliceAggregate(
            TraceSliceNameAggregate(
                name: "hot slice",
                totalDurationNs: 60,
                averageDurationNs: 60,
                occurrences: 1,
                firstEventKey: key,
                firstRange: slice.range,
                firstThreadKey: threadKey
            )
        )
        var attempts = 0
        while controller.selectedEvent?.key != key, attempts < 10_000 {
            attempts += 1
            await Task.yield()
        }
        XCTAssertEqual(controller.selectedEvent?.key, key)
        XCTAssertEqual(controller.selectedEvent?.name, "hot slice")
        XCTAssertTrue(
            controller.trackGroups.flatMap(\.tracks).contains {
                $0.source == .namedSlice(threadKey) && !$0.isCollapsed
            }
        )
        await controller.close()
    }

    /// A press on a density band, all the way through: the band names no
    /// event, so the Inspector stays empty until the press is resolved against
    /// the store. This is what makes the busy part of a capture inspectable --
    /// where every track is over the detail budget and drawn as bands, a press
    /// used to select nothing at all.
    func testADensityBandPressSelectsTheRealEventUnderIt() async throws {
        let suite = "ArkTraceDensityPressTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let threadKey = ThreadKey(itid: 1)
        let key = EventKey(table: .callstack, rowID: 42)
        let slice = TraceSlice(
            key: key,
            range: try TraceTimeRange(startNs: 200, endNs: 260),
            threadKey: threadKey,
            processKey: ProcessKey(ipid: 1),
            pid: 100,
            tid: 10,
            processName: "proc1",
            threadName: "alpha",
            name: "buried slice",
            category: "work",
            depth: 0,
            parentEventKey: nil,
            isAsync: false,
            isOpenEnded: false
        )
        let threads = [Self.makeThread(itid: 1, ipid: 1, name: "alpha")]
        let controller = TraceDocumentController(
            recentStore: TraceRecentDocumentStore(defaults: defaults),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: "r",
                        capabilities: TraceCapabilities(
                            cpuScheduling: false, threadStates: false,
                            namedSlices: true, cpuCounters: false,
                            processCounters: false
                        ),
                        slices: [slice],
                        threads: threads
                    ),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        let source = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-density-press-\(UUID().uuidString).htrace")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        while controller.phase != .ready { await Task.yield() }

        let track = try XCTUnwrap(
            controller.trackGroups.flatMap(\.tracks).first {
                $0.source == .namedSlice(threadKey)
            }
        )
        controller.selectDensityBand(
            TimelineDensityHit(
                trackID: track.id,
                bucket: try TraceTimeRange.query(startNs: 0, endNs: 1_000),
                timeNs: 220
            )
        )
        var attempts = 0
        while controller.selectedEvent?.key != key, attempts < 10_000 {
            attempts += 1
            await Task.yield()
        }
        XCTAssertEqual(controller.selectedEvent?.key, key)
        XCTAssertEqual(controller.selectedEvent?.name, "buried slice")
        // The canvas draws no primitive for this event, so it is told where the
        // event is; without that the press would leave no mark on the timeline.
        XCTAssertEqual(controller.selectedEventLocation?.trackID, track.id)
        XCTAssertEqual(controller.selectedEventLocation?.range, slice.range)

        // A selection the canvas made itself needs no location, and leaving the
        // old one behind would mark an event that is no longer selected.
        controller.selectEvent(nil)
        XCTAssertNil(controller.selectedEventLocation)
        XCTAssertNil(controller.selectedEvent)

        // A press on a track that is not in this document resolves nothing.
        controller.selectDensityBand(
            TimelineDensityHit(
                trackID: TimelineTrackID(rawValue: "named-slice:999"),
                bucket: try TraceTimeRange.query(startNs: 0, endNs: 1_000),
                timeNs: 220
            )
        )
        await Task.yield()
        XCTAssertNil(controller.selectedEvent)
        await controller.close()
    }

    private actor ViewStateSink {
        private var values: [TraceViewStateStore.Restored] = []
        private var closeCount = 0
        func save(_ state: TraceViewStateStore.Restored) { values.append(state) }
        func close() { closeCount += 1 }
        func snapshot() -> ([TraceViewStateStore.Restored], Int) { (values, closeCount) }
    }
    private func viewStateRecentStore() throws -> TraceRecentDocumentStore {
        let suite = "ArkTraceViewStateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return TraceRecentDocumentStore(defaults: defaults)
    }
    private func viewStateSource() throws -> URL {
        let source = FileManager.default.temporaryDirectory.appending(
            path: "arktrace-view-state-\(UUID().uuidString).htrace")
        try Data().write(to: source)
        return source
    }
    private func waitForViewStateDocument(_ controller: TraceDocumentController) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while controller.phase != .ready {
            guard controller.phase != .failed, ContinuousClock.now < deadline else {
                throw ArkTraceError(
                    code: .internalError, stage: .openingDatabase, message: "controller did not become ready")
            }
            await Task.yield()
        }
    }
    func testViewStateReadFailureKeepsTraceOpenAndLatestSaveFailureStillClosesSession() async throws {
        let sink = ViewStateSink()
        let readError = ArkTraceError(code: .queryFailed, stage: .querying, message: "restore refused")
        let saveError = ArkTraceError(code: .queryFailed, stage: .querying, message: "save refused")
        let access = TraceViewStateAccess(load: { throw readError }, save: { _ in throw saveError })
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false, cacheMetadata: nil,
                    viewStateAccess: access, close: { await sink.close() })
            })
        let source = try viewStateSource()
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        try await waitForViewStateDocument(controller)
        XCTAssertEqual(controller.errorPresentation?.reason, "restore refused")
        XCTAssertTrue(controller.annotations.isEmpty)
        XCTAssertNotNil(controller.addFlag(atNs: 10, label: "unsaved"))
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while controller.errorPresentation?.reason != "save refused" {
            guard ContinuousClock.now < deadline else { return XCTFail("save failure was hidden") }
            await Task.yield()
        }
        XCTAssertEqual(controller.phase, .ready)
        await controller.close()
        XCTAssertEqual(controller.phase, .failed)
        XCTAssertEqual(controller.errorPresentation?.reason, "save refused")
        let (_, count) = await sink.snapshot()
        XCTAssertEqual(count, 1, "persistence error must not prevent lease cleanup")
        XCTAssertEqual(controller.annotations.flags.first?.label, "unsaved")
    }
    func testViewStateRestoreKeepsExtremaAndUnmatchedDuplicatesAcrossAnnotationEdits() async throws {
        let sink = ViewStateSink()
        let unknown = TimelineTrackID(rawValue: "missing"), first = TimelineTrackID(rawValue: "thread-state:1"),
            second = TimelineTrackID(rawValue: "thread-state:2")
        let original = TraceViewStateStore.Restored(
            annotations: TimelineAnnotations(
                flags: [
                    TimelineFlag(id: .max, timestampNs: .max, label: "end", colorIndex: .min),
                    TimelineFlag(id: 1, timestampNs: .min, label: "start", colorIndex: .max),
                ]),
            favoriteTrackIDs: [unknown, first, unknown, second, first])
        let access = TraceViewStateAccess(load: { original }, save: { await sink.save($0) })
        let threads = [Self.makeThread(itid: 1, ipid: 1, name: "one"), Self.makeThread(itid: 2, ipid: 2, name: "two")]
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: "a",
                        capabilities: TraceCapabilities(
                            cpuScheduling: false, threadStates: true, namedSlices: false, cpuCounters: false,
                            processCounters: false),
                        threads: threads), cacheHit: false, cacheMetadata: nil,
                    viewStateAccess: access, close: { await sink.close() })
            })
        let source = try viewStateSource()
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        try await waitForViewStateDocument(controller)
        XCTAssertEqual(controller.annotations, original.annotations)
        XCTAssertEqual(controller.favoriteTrackIDs, original.favoriteTrackIDs)
        XCTAssertEqual(controller.favoriteTracks().map(\.id), [first, second])
        let added = try XCTUnwrap(controller.addFlag(atNs: 10, label: "new"))
        XCTAssertEqual(added.id, 2)
        await controller.close()
        let (saved, _) = await sink.snapshot()
        XCTAssertEqual(saved.last?.favoriteTrackIDs, original.favoriteTrackIDs)
        XCTAssertEqual(Array(saved.last!.annotations.flags.prefix(2)), original.annotations.flags)
    }
    func testFavoriteReorderingUsesVisibleIndicesAndPreservesUnknownRecordOrder() async throws {
        let unknown = TimelineTrackID(rawValue: "missing"), a = TimelineTrackID(rawValue: "thread-state:1"),
            b = TimelineTrackID(rawValue: "thread-state:2")
        let original = TraceViewStateStore.Restored(favoriteTrackIDs: [unknown, a, unknown, b, a])
        let threads = [Self.makeThread(itid: 1, ipid: 1, name: "one"), Self.makeThread(itid: 2, ipid: 2, name: "two")]
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(
                        identity: "a",
                        capabilities: TraceCapabilities(
                            cpuScheduling: false, threadStates: true, namedSlices: false, cpuCounters: false,
                            processCounters: false),
                        threads: threads), cacheHit: false, cacheMetadata: nil,
                    viewStateAccess: TraceViewStateAccess(load: { original }, save: { _ in }), close: {})
            })
        let source = try viewStateSource()
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        try await waitForViewStateDocument(controller)
        controller.moveFavorite(from: 1, to: 0)
        XCTAssertEqual(controller.favoriteTracks().map(\.id), [b, a])
        XCTAssertEqual(controller.favoriteTrackIDs, [unknown, b, a, unknown, a])
        controller.toggleFavorite(a)
        XCTAssertFalse(controller.isFavorite(a))
        XCTAssertEqual(controller.favoriteTrackIDs.filter { $0 == unknown }, [unknown, unknown])
        await controller.close()
    }
    func testOldGenerationSaveFailureDoesNotOverwriteReplacementBanner() async throws {
        let gate = FirstCloseBarrier()
        let access = TraceViewStateAccess(
            load: { TraceViewStateStore.Restored() },
            save: { _ in
                await gate.close()
                throw ArkTraceError(code: .queryFailed, stage: .querying, message: "old save refused")
            })
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { source, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false, cacheMetadata: nil,
                    viewStateAccess: source.lastPathComponent.contains("first") ? access : nil, close: {})
            })
        let folder = FileManager.default.temporaryDirectory.appending(path: "arktrace-generation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appending(path: "first.htrace"), second = folder.appending(path: "second.htrace")
        try Data().write(to: first)
        try Data().write(to: second)
        controller.open(first)
        try await waitForViewStateDocument(controller)
        controller.addFlag(atNs: 10)
        await gate.waitUntilReached()
        let priorGeneration = controller.annotationSessionID
        let closing = Task { await controller.close() }
        while controller.annotationSessionID == priorGeneration { await Task.yield() }
        controller.open(second)
        controller.cancel()
        await gate.release()
        await closing.value
        await Task.yield()
        XCTAssertNil(controller.errorPresentation)
        XCTAssertEqual(controller.phase, .loading(.cancelled))
        await controller.close()
    }
    private actor BackupSink {
        var state = TraceViewStateStore.Restored()
        var snapshots: [TraceViewStateStore.Restored] = []
        func save(_ value: TraceViewStateStore.Restored) { state = value }
        func backup() -> TraceViewStateBackupPresentation {
            snapshots.append(state)
            return TraceViewStateBackupPresentation(
                status: .backedUp,
                receipt: .init(
                    backupIdentifier: String(repeating: "a", count: 64),
                    documentSHA256: String(repeating: "b", count: 64),
                    documentByteCount: 100, flagCount: state.annotations.flags.count, persistentMarkCount: 0,
                    favoriteTrackCount: nil))
        }
        func captured() -> [TraceViewStateStore.Restored] { snapshots }
    }
    func testBackupFlushesLatestOwnedEditAndBlocksMutationUntilSnapshotCompletes() async throws {
        let sink = BackupSink(), gate = FirstCloseBarrier()
        let access = TraceViewStateAccess(
            load: { TraceViewStateStore.Restored() },
            save: { value in
                await gate.close()
                await sink.save(value)
            }, backup: { await sink.backup() })
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false, cacheMetadata: nil,
                    viewStateAccess: access, close: {})
            })
        let source = try viewStateSource()
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        try await waitForViewStateDocument(controller)
        let session = controller.annotationSessionID
        XCTAssertTrue(controller.canBackupViewState)
        controller.addFlag(atNs: 10, label: "latest owned edit")
        await gate.waitUntilReached()
        controller.backupViewState(sessionID: session &- 1)
        XCTAssertFalse(controller.isBackingUpViewState)
        controller.backupViewState(sessionID: session)
        XCTAssertTrue(controller.isBackingUpViewState)
        XCTAssertNil(controller.addFlag(atNs: 20))
        controller.toggleFavorite(TimelineTrackID(rawValue: "cpu:1"))
        XCTAssertTrue(controller.favoriteTrackIDs.isEmpty)
        controller.backupViewState(sessionID: session)
        let before = await sink.captured()
        XCTAssertTrue(before.isEmpty)
        await gate.release()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while controller.isBackingUpViewState {
            guard ContinuousClock.now < deadline else { return XCTFail("backup did not finish") }
            await Task.yield()
        }
        let captured = await sink.captured()
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured.first?.annotations.flags.first?.label, "latest owned edit")
        XCTAssertEqual(controller.viewStateBackup?.status, .backedUp)
        XCTAssertNil(controller.viewStateBackup?.receipt?.favoriteTrackCount)
        await controller.close()
        XCTAssertFalse(controller.canBackupViewState)
        XCTAssertNil(controller.viewStateBackup)
    }
    func testFailedSaveCannotProduceBackupOrFalseSuccess() async throws {
        let sink = BackupSink()
        let access = TraceViewStateAccess(
            load: { TraceViewStateStore.Restored() },
            save: { _ in
                throw ArkTraceError(code: .queryFailed, stage: .querying, message: "save refused")
            }, backup: { await sink.backup() })
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false, cacheMetadata: nil,
                    viewStateAccess: access, close: {})
            })
        let source = try viewStateSource()
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        try await waitForViewStateDocument(controller)
        controller.addFlag(atNs: 10)
        controller.backupViewState(sessionID: controller.annotationSessionID)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while controller.isBackingUpViewState {
            guard ContinuousClock.now < deadline else { return XCTFail("backup did not finish") }
            await Task.yield()
        }
        let captured = await sink.captured()
        XCTAssertTrue(captured.isEmpty)
        XCTAssertNil(controller.viewStateBackup)
        XCTAssertEqual(controller.viewStateBackupError?.reason, "save refused")
        XCTAssertEqual(controller.phase, .ready)
        await controller.close()
    }
    func testReplacementDiscardsLateBackupEvenWhenProviderIgnoresCancellation() async throws {
        let sink = BackupSink(), gate = FirstCloseBarrier()
        let access = TraceViewStateAccess(
            load: { TraceViewStateStore.Restored() }, save: { _ in },
            backup: {
                await gate.close()
                return await sink.backup()
            })
        let first = try viewStateSource(), second = try viewStateSource()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { source, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false, cacheMetadata: nil,
                    viewStateAccess: source == first ? access : nil, close: {})
            })
        controller.open(first)
        try await waitForViewStateDocument(controller)
        controller.backupViewState(sessionID: controller.annotationSessionID)
        await gate.waitUntilReached()
        controller.open(second)
        try await waitForViewStateDocument(controller)
        await gate.release()
        for _ in 0..<100 { await Task.yield() }
        XCTAssertFalse(controller.canBackupViewState)
        XCTAssertFalse(controller.isBackingUpViewState)
        XCTAssertNil(controller.viewStateBackup)
        XCTAssertNil(controller.viewStateBackupError)
        XCTAssertNil(controller.errorPresentation)
        XCTAssertEqual(controller.sourceURL, second)
        await controller.close()
    }
    func testCancellingBackupDuringFlushKeepsSaveAndDoesNotSubmitExport() async throws {
        let sink = BackupSink(), gate = FirstCloseBarrier()
        let access = TraceViewStateAccess(
            load: { TraceViewStateStore.Restored() },
            save: { value in
                await gate.close()
                await sink.save(value)
            }, backup: { await sink.backup() })
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(), maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "a"), cacheHit: false, cacheMetadata: nil,
                    viewStateAccess: access, close: {})
            })
        let source = try viewStateSource()
        defer { try? FileManager.default.removeItem(at: source) }
        controller.open(source)
        try await waitForViewStateDocument(controller)
        controller.addFlag(atNs: 10)
        await gate.waitUntilReached()
        let session = controller.annotationSessionID
        controller.backupViewState(sessionID: session)
        controller.cancelViewStateBackup(sessionID: session)
        await gate.release()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while controller.isBackingUpViewState {
            guard ContinuousClock.now < deadline else { return XCTFail("backup did not cancel") }
            await Task.yield()
        }
        let captured = await sink.captured()
        XCTAssertTrue(captured.isEmpty)
        XCTAssertNil(controller.viewStateBackup)
        XCTAssertNil(controller.viewStateBackupError)
        XCTAssertEqual(controller.annotations.flags.count, 1)
        await controller.close()
    }

    func testRevealTimeRangeUpdatesViewportAndRequestsTimelineFocus() async throws {
        let source = try viewStateSource()
        defer { try? FileManager.default.removeItem(at: source) }
        let controller = TraceDocumentController(
            recentStore: try viewStateRecentStore(),
            maintenance: nil,
            opener: { _, _ in
                TraceOpenedDocument(
                    repository: Repository(identity: "reveal-range"),
                    cacheHit: false,
                    cacheMetadata: nil,
                    close: {}
                )
            }
        )
        controller.open(source)
        try await waitForViewStateDocument(controller)

        let initialFocusID = controller.timelineFocusRequestID
        let initialRange = try XCTUnwrap(controller.snapshot?.viewport.range)
        let targetRange = try TraceTimeRange.query(startNs: 20, endNs: 30)

        controller.revealTimeRange(targetRange)

        XCTAssertGreaterThan(controller.timelineFocusRequestID, initialFocusID)
        let updatedRange = try XCTUnwrap(controller.snapshot?.viewport.range)
        XCTAssertLessThanOrEqual(updatedRange.startNs, targetRange.startNs)
        XCTAssertGreaterThanOrEqual(updatedRange.endNs, targetRange.endNs)
        XCTAssertLessThan(updatedRange.durationNs, initialRange.durationNs)
        await controller.close()
    }

}
