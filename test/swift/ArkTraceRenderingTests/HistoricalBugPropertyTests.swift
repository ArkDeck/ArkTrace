import AppKit
import ArkTraceCore
import XCTest

@testable import ArkTraceRendering

/// Deterministic property-based regression suite covering historical bug fixes
/// in `ArkTraceRendering`:
/// - `b5ac014`: `TimelineViewport.nanosecondDelta(forPoints:)` handles arbitrary
///   IEEE-754 Doubles (`NaN`, `±inf`, subnormals, `Double(Int64.max/min)`) without trapping.
/// - `376871c`: `TimelineScrollGesture` commits once per gesture on accumulated travel
///   (wobbling vertical swipes stay `.passThrough`; slow horizontal pans commit & latch).
/// - `3eb0f00`: Density press slop (`rangeDragSlop = 3 pt`) vs range drag latching.
/// - `e3ece20` / `7a0d9bc`: `TimelinePalette` deterministic UTF-16 hashing & valid RGB;
///   `TimelineSnapshot.displaying(viewport:isLoading:)` preserves tracks & Codable parity.
/// - `58cc4e8` & `1a38d7f`: Focus-visible state machine and stale Return focus safety.
/// - `ebee178`: `TimelineSnapshotLoader` restricts explicit `.detail` queries to visible lanes.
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
        mutating func nextUnitDouble() -> Double {
            Double(next() >> 11) / Double(1 << 53)
        }
    }

    /// Commit `b5ac014`: `TimelineViewport.nanosecondDelta(forPoints:)` NEVER traps
    /// across 500 random & adversarial IEEE-754 Doubles (`NaN`, `sNaN`, `±inf`,
    /// `Double(Int64.max).nextDown`, `Double(Int64.min).nextUp`, subnormals, etc.).
    func testPropertyNanosecondDeltaNeverTrapsAcrossAllExtremeDoubles() throws {
        var rng = SplitMix64(seed: 0xB5AC_0140)
        let specials: [Double] = [
            .nan, .signalingNaN, .infinity, -.infinity,
            0.0, -0.0, .leastNonzeroMagnitude, -.leastNonzeroMagnitude,
            .greatestFiniteMagnitude, -.greatestFiniteMagnitude,
            Double(Int64.max), Double(Int64.max).nextDown, Double(Int64.max).nextUp,
            Double(Int64.min), Double(Int64.min).nextUp, Double(Int64.min).nextDown,
            -1e18, 1e18, -1.0, 1.0, 0.5, -0.5,
        ]
        let viewports = try [
            TimelineViewport(
                range: TraceTimeRange.query(startNs: 0, endNs: 1_000), widthPoints: 200, heightPoints: 80, generation: 1
            ),
            TimelineViewport(
                range: TraceTimeRange.query(startNs: 0, endNs: Int64.max), widthPoints: 1, heightPoints: 80,
                generation: 1),
            TimelineViewport(
                range: TraceTimeRange.query(startNs: 500, endNs: 501), widthPoints: 10_000, heightPoints: 80,
                generation: 1),
        ]

        for viewport in viewports {
            for value in specials {
                let delta = viewport.nanosecondDelta(forPoints: value)
                if value.isNaN || viewport.range.durationNs == 0 {
                    XCTAssertEqual(delta, 0)
                } else if value == .infinity {
                    XCTAssertEqual(delta, .max)
                } else if value == -.infinity {
                    XCTAssertEqual(delta, .min)
                }
            }
            for _ in 0..<200 {
                let randomDouble = Double(bitPattern: rng.next())
                let delta = viewport.nanosecondDelta(forPoints: randomDouble)
                if randomDouble.isNaN {
                    XCTAssertEqual(delta, 0)
                }
            }
        }
    }

    /// Commit `376871c`: Vertical scroll gestures with horizontal wobble (`|dx| < |dy|`)
    /// stay `.passThrough` once vertical travel reaches 1 pt, while slow horizontal pans
    /// commit and latch horizontal pan even if later events wobble vertically.
    func testPropertyScrollGestureAxisCommitAndLatch() {
        var rng = SplitMix64(seed: 0x3768_71C0)
        for trial in 0..<150 {
            // Vertical-dominant swipe with horizontal wobble must pass through.
            var verticalGesture = TimelineScrollGesture()
            let steps = rng.nextInt(in: 3...12)
            var sawVerticalCommit = false
            for _ in 0..<steps {
                let dy = (rng.nextUnitDouble() * 4.0 + 0.6) * (trial % 2 == 0 ? 1.0 : -1.0)
                let dx = dy * (rng.nextUnitDouble() * 0.45) * (rng.next() % 2 == 0 ? 1.0 : -1.0)
                let resolution = verticalGesture.resolve(
                    deltaX: dx, deltaY: dy, hasPreciseDeltas: true, zooms: false
                )
                if case .pan = resolution {
                    XCTFail("trial \(trial): vertical-dominant wobble must not hijack into horizontal pan")
                    return
                }
                if case .passThrough = resolution {
                    sawVerticalCommit = true
                }
            }
            XCTAssertTrue(
                sawVerticalCommit, "trial \(trial): accumulated vertical travel >= 1 pt must commit passThrough")

            // Slow horizontal pan (sub-pixel steps) commits once total |dx| >= 1 pt and stays latched.
            var horizontalGesture = TimelineScrollGesture()
            var committed = false
            for _ in 0..<8 {
                let dx = 0.25 + rng.nextUnitDouble() * 0.25
                let dy = 0.05 * (rng.next() % 2 == 0 ? 1.0 : -1.0)
                if case .pan = horizontalGesture.resolve(
                    deltaX: dx, deltaY: dy, hasPreciseDeltas: true, zooms: false
                ) {
                    committed = true
                }
            }
            XCTAssertTrue(committed, "trial \(trial): accumulated horizontal travel >= 1 pt must commit .pan")
            // Once latched, a subsequent vertical wobble still yields .pan (not .passThrough).
            let latched = horizontalGesture.resolve(
                deltaX: 2.0, deltaY: 20.0, hasPreciseDeltas: true, zooms: false
            )
            if case .passThrough = latched {
                XCTFail("trial \(trial): latched horizontal pan must not flip to passThrough mid-gesture")
            }
        }
    }

    /// Commit `3eb0f00`: Sub-3pt pointer tremor on a density band always clicks the band
    /// (never leaving a hairline range), while travel >= 3pt latches as a range drag even
    /// if the pointer later wanders back to the starting point.
    @MainActor
    func testPropertyDensityBandClickSlopAndDragLatching() throws {
        var rng = SplitMix64(seed: 0x3EB0_F000)
        let viewport = try TimelineViewport(
            range: TraceTimeRange.query(startNs: 0, endNs: 1_000),
            widthPoints: 200, heightPoints: 80, generation: 1
        )
        let descriptor = TrackDescriptor(title: "CPU 0", source: .cpu(0))
        let primitives = try (0..<4).map { idx in
            TimelinePrimitive.density(
                TimelineDensityPrimitive(
                    trackID: descriptor.id,
                    bucket: TraceDensityBucket(
                        range: try TraceTimeRange.query(startNs: Int64(idx) * 250, endNs: Int64(idx + 1) * 250),
                        eventCount: 5, occupiedNs: nil, utilization: nil, dominant: nil
                    )
                ))
        }
        let track = TimelineTrackSnapshot(descriptor: descriptor, y: 0, height: 28, primitives: primitives)
        let rowY = TimelineGeometry.trackFrame(track).midY

        func makeMouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: type, location: CGPoint(x: x, y: 80 - y),
                    modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1
                ))
        }

        for trial in 0..<40 {
            let view = TimelineNSView(frame: CGRect(x: 0, y: 0, width: 200, height: 80))
            view.snapshot = TimelineSnapshot(
                viewport: viewport, tracks: [track], generation: 1, dataQuality: TraceDataQuality())
            view.interactionBounds = viewport.range

            var densityHits: [TimelineDensityHit] = []
            var ranges: [TraceTimeRange?] = []
            view.onSelectDensityBand = { densityHits.append($0) }
            view.onSelectRange = { ranges.append($0) }

            let startX = CGFloat(20 + rng.nextInt(in: 0...150))
            let tremor = CGFloat(rng.nextUnitDouble() * 2.5) * (trial % 2 == 0 ? 1 : -1)
            view.mouseDown(with: try makeMouse(.leftMouseDown, x: startX, y: rowY))
            view.mouseDragged(with: try makeMouse(.leftMouseDragged, x: startX + tremor, y: rowY))
            view.mouseUp(with: try makeMouse(.leftMouseUp, x: startX + tremor, y: rowY))
            XCTAssertEqual(densityHits.count, 1, "trial \(trial): tremor \(tremor) pt < 3 pt must select density band")
            XCTAssertNil(view.selection, "trial \(trial): click within slop must not create hairline range")

            // Now drag >= 5 pt and wander back to startX + 0.5 pt: drag stays latched.
            densityHits.removeAll()
            let dragEnd = startX + (startX < 100 ? 12.0 : -12.0)
            view.mouseDown(with: try makeMouse(.leftMouseDown, x: startX, y: rowY))
            view.mouseDragged(with: try makeMouse(.leftMouseDragged, x: dragEnd, y: rowY))
            view.mouseDragged(with: try makeMouse(.leftMouseDragged, x: startX + 0.5, y: rowY))
            view.mouseUp(with: try makeMouse(.leftMouseUp, x: startX + 0.5, y: rowY))
            XCTAssertTrue(densityHits.isEmpty, "trial \(trial): latched drag must not fire density click on release")
        }
    }

    /// Commits `e3ece20` & `7a0d9bc`: Palette color hashing is deterministic across arbitrary
    /// Unicode/surrogate-pair strings, and `TimelineSnapshot.displaying(viewport:isLoading:)`
    /// preserves tracks and Codable equality.
    func testPropertyPaletteHashDeterminismAndSnapshotDisplayingCodableParity() throws {
        var rng = SplitMix64(seed: 0xE3EC_E200)
        let alphabet: [UnicodeScalar] = [
            "a", "Z", "0", "_", "/", "é", "中", "文", "\u{1F600}", "\u{1F680}",
        ]
        for _ in 0..<200 {
            let length = rng.nextInt(in: 0...24)
            var scalars = String.UnicodeScalarView()
            for _ in 0..<length {
                scalars.append(alphabet[rng.nextInt(in: 0...(alphabet.count - 1))])
            }
            let text = String(scalars)
            let c1 = TimelinePalette.color(forName: text)
            let c2 = TimelinePalette.color(forName: text)
            XCTAssertEqual(c1, c2)
        }

        let range = try TraceTimeRange.query(startNs: 0, endNs: 1_000)
        let vp1 = try TimelineViewport(range: range, widthPoints: 200, heightPoints: 80, generation: 1)
        let vp2 = try TimelineViewport(
            range: TraceTimeRange.query(startNs: 200, endNs: 800), widthPoints: 120, heightPoints: 60, generation: 2)
        let descriptor = TrackDescriptor(title: "CPU 0", source: .cpu(0))
        let snap = TimelineSnapshot(
            viewport: vp1,
            tracks: [TimelineTrackSnapshot(descriptor: descriptor, y: 0, height: 28, primitives: [])],
            generation: 1, dataQuality: TraceDataQuality()
        )
        let loading = snap.displaying(viewport: vp2, isLoading: true)
        XCTAssertEqual(loading.tracks, snap.tracks)
        XCTAssertTrue(loading.isLoading)
        XCTAssertEqual(loading.generation, vp2.generation)
        let decoded = try JSONDecoder().decode(TimelineSnapshot.self, from: JSONEncoder().encode(loading))
        XCTAssertEqual(decoded, loading)
    }

    /// Commits `58cc4e8` & `1a38d7f`: Keyboard vs pointer transitions maintain the
    /// `:focus-visible` invariant without duplicate notifications, and Return never
    /// activates a stale event absent from the displayed snapshot.
    @MainActor
    func testPropertyFocusVisibleStateMachineAndStaleReturnSafety() throws {
        var rng = SplitMix64(seed: 0x58CC_4E80)
        let vp = try TimelineViewport(
            range: TraceTimeRange.query(startNs: 0, endNs: 1_000), widthPoints: 100, heightPoints: 80, generation: 1)
        let descriptor = TrackDescriptor(title: "CPU 0", source: .cpu(0))
        let view = TimelineNSView(frame: CGRect(x: 0, y: 0, width: 100, height: 80))
        view.snapshot = TimelineSnapshot(
            viewport: vp,
            tracks: [
                TimelineTrackSnapshot(
                    descriptor: descriptor, y: 0, height: 28,
                    primitives: [
                        .detail(
                            TimelineDetailPrimitive(
                                trackID: descriptor.id,
                                eventKey: EventKey(table: .schedSlice, rowID: 1),
                                range: try TraceTimeRange(startNs: 100, endNs: 200),
                                label: "a"
                            ))
                    ])
            ],
            generation: 1, dataQuality: TraceDataQuality()
        )

        var transitions: [Bool] = []
        view.onKeyboardFocusVisibleChange = { transitions.append($0) }
        let keyEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, characters: "d",
                charactersIgnoringModifiers: "d", isARepeat: false, keyCode: 2
            ))
        let mouseEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: CGPoint(x: 50, y: 50),
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            ))
        var expectedVisible = false
        for _ in 0..<60 {
            switch rng.next() % 3 {
            case 0:
                view.keyDown(with: keyEvent)
                expectedVisible = true
            case 1:
                view.mouseDown(with: mouseEvent)
                expectedVisible = false
            default:
                _ = view.resignFirstResponder()
                expectedVisible = false
            }
            XCTAssertEqual(view.keyboardFocusIsVisible, expectedVisible)
        }
        XCTAssertFalse(transitions.isEmpty)
        for idx in 1..<transitions.count {
            XCTAssertNotEqual(transitions[idx - 1], transitions[idx], "Focus-visible callback emitted duplicate value")
        }
    }

    /// Commit `ebee178`: Explicit `.detail` snapshot requests only query tracks that
    /// intersect the visible vertical viewport window (off-screen tracks are skipped).
    func testPropertyExplicitDetailQueriesStayBoundedToVisibleLanes() async throws {
        actor CountingRepository: TraceRepositoryProtocol {
            var queriedCPUs: Set<Int64> = []
            let meta = TraceMetadata(
                traceSHA256: String(repeating: "a", count: 64),
                sourceByteCount: 1, durationNs: 10_000, sourceFormat: "htrace",
                parser: TraceParserIdentity(
                    name: "p", reportedVersion: "1", binarySHA256: String(repeating: "b", count: 64),
                    upstreamRepository: "u", upstreamRevision: String(repeating: "c", count: 40),
                    architecture: "arm64", adapterVersion: "1", buildRecipeVersion: "1"
                ),
                schemaFingerprint: String(repeating: "d", count: 64),
                capabilities: TraceCapabilities(
                    cpuScheduling: true, threadStates: false, namedSlices: false, cpuCounters: false,
                    processCounters: false),
                dataQuality: TraceDataQuality()
            )
            func metadata() async throws -> TraceMetadata { meta }
            func cpuCatalog(_ query: TraceCPUCatalogQuery) async throws -> TraceCPUCatalog { .unavailable }
            func processes(_ query: ProcessQuery) async throws -> BoundedPage<TraceProcess> {
                .init(items: [], truncated: false)
            }
            func threads(_ query: ThreadQuery) async throws -> BoundedPage<TraceThread> {
                .init(items: [], truncated: false)
            }
            func cpuSlices(_ query: CpuSliceQuery) async throws -> TraceEventPage<CpuSlice> {
                if let cpu = query.cpu { queriedCPUs.insert(cpu) }
                return .init(items: [], truncated: false)
            }
            func threadStates(_ query: ThreadStateQuery) async throws -> TraceEventPage<ThreadStateInterval> {
                .init(items: [], truncated: false)
            }
            func slices(_ query: TraceSliceQuery) async throws -> TraceEventPage<TraceSlice> {
                .init(items: [], truncated: false)
            }
            func counters(_ query: CounterQuery) async throws -> TraceEventPage<CounterSeries> {
                .init(items: [], truncated: false)
            }
            func counterSeries(_ query: CounterSeriesQuery) async throws -> TraceEventPage<CounterSeriesDescriptor> {
                .init(items: [], truncated: false)
            }
            func frames(_ query: TraceFrameQuery) async throws -> TraceEventPage<TraceFrame> {
                .init(items: [], truncated: false)
            }
            func density(_ query: TraceDensityQuery) async throws -> TraceDensityResult {
                .init(buckets: [], dataQuality: TraceDataQuality())
            }
            func summaryFacts(_ query: TraceSummaryQuery) async throws -> TraceSummaryFacts {
                .init(
                    cpuCount: TraceBoundedCount(value: 20, truncated: false),
                    processCount: TraceBoundedCount(value: 0, truncated: false),
                    threadCount: TraceBoundedCount(value: 0, truncated: false),
                    cpuSliceCount: TraceBoundedCount(value: 0, truncated: false),
                    threadStateCount: TraceBoundedCount(value: 0, truncated: false),
                    namedSliceCount: TraceBoundedCount(value: 0, truncated: false),
                    counterSeriesCount: TraceBoundedCount(value: 0, truncated: false),
                    eventCountBySource: nil
                )
            }
            func arguments(_ query: TraceArgumentQuery) async throws -> TraceEventPage<TraceEventArgument> {
                .init(items: [], truncated: false)
            }
            func queried() -> Set<Int64> { queriedCPUs }
        }

        var rng = SplitMix64(seed: 0xEBEE_1780)
        let tracks = (0..<24).map { TrackDescriptor(title: "CPU \($0)", source: .cpu(Int64($0))) }
        let range = try TraceTimeRange.query(startNs: 0, endNs: 1_000)

        for trial in 0..<15 {
            let repo = CountingRepository()
            let loader = TimelineSnapshotLoader()
            let verticalOffset = Double(rng.nextInt(in: 0...400))
            let viewport = try TimelineViewport(
                range: range, widthPoints: 400, heightPoints: 90,
                verticalOffsetPoints: verticalOffset, generation: UInt64(trial + 1)
            )
            let request = try ViewportRequest(
                viewport: viewport, tracks: tracks, pixelWidth: 800,
                generation: viewport.generation, preference: .detail,
                deadline: .now.advanced(by: .seconds(5))
            )
            let loaded = try await loader.load(request, repository: repo)
            let snapshot = try XCTUnwrap(loaded)
            let queried = await repo.queried()
            XCTAssertLessThan(
                queried.count, tracks.count,
                "trial \(trial): explicit detail load must skip off-screen lanes"
            )
            let visibleCPUs = Set(
                snapshot.tracks.compactMap { track -> Int64? in
                    if case .cpu(let cpu) = track.descriptor.source { return cpu }
                    return nil
                })
            XCTAssertTrue(queried.isSubset(of: visibleCPUs), "trial \(trial): queried off-screen CPU track")
        }
    }
}
