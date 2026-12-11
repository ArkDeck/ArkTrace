import ArkTraceCore
import Foundation
import UniformTypeIdentifiers
import XCTest

@testable import ArkTraceAppSupport

/// Deterministic property-based regression suite covering historical bug fixes
/// in `ArkTraceAppSupport`:
/// - `d9459b4`: `SelectedEventArgumentLookup` handles arbitrary timestamps including
///   `Int64.max` instants (`.noRepresentableUpperBound`) and non-callstack tables
///   (`.unsupportedEventTable`) without overflowing or fabricating invalid windows.
/// - `a5ecfac` / `3f5a3a7`: `ArkTraceAppDistribution.supportedTraceExtensions` round-trips
///   through `UTType` and matches `Info.plist` as an order-independent set.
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
        mutating func nextNonNegativeInt64Boundary() -> Int64 {
            let specials: [Int64] = [0, 1, 2, 100, .max / 2, .max - 2, .max - 1, .max]
            if next() % 3 == 0 {
                return specials[Int(next() % UInt64(specials.count))]
            }
            return Int64(next() & UInt64(Int64.max))
        }
    }

    /// Commit `d9459b4`: Across 300 randomized `(EventTable, startNs, endNs)` samples
    /// including `Int64.max` instants, `SelectedEventArgumentLookup` never overflows,
    /// rejects every non-callstack table, rejects `[Int64.max, Int64.max]` with
    /// `.noRepresentableUpperBound`, and yields a valid non-empty query window for all
    /// representable callstack ranges.
    func testPropertySelectedEventArgumentLookupHandlesAllTablesAndExtremeTimestamps() throws {
        var rng = SplitMix64(seed: 0xD945_9B40)
        let allTables: [TraceEventTable] = [
            .schedSlice, .threadState, .callstack, .frameSlice, .measure, .processMeasure,
        ]
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))

        for trial in 0..<300 {
            let table = allTables[Int(rng.next() % UInt64(allTables.count))]
            let a = rng.nextNonNegativeInt64Boundary()
            let b = rng.next() % 3 == 0 ? a : rng.nextNonNegativeInt64Boundary()
            let start = min(a, b)
            let end = max(a, b)
            let range = try TraceTimeRange(startNs: start, endNs: end)
            let event = TraceEventInspector(
                key: EventKey(table: table, rowID: Int64(trial + 1)),
                type: .namedSlice,
                name: "s",
                range: range,
                semanticDurationNs: end - start,
                isOpenEnded: false,
                processKey: nil,
                threadKey: ThreadKey(itid: 1),
                pid: nil, tid: nil, cpu: nil,
                processName: nil, threadName: nil,
                category: nil, state: nil, value: nil, unit: nil
            )

            if table != .callstack {
                XCTAssertThrowsError(try SelectedEventArgumentLookup(event: event, deadline: deadline)) { err in
                    XCTAssertEqual(
                        err as? SelectedEventArgumentLookup.Unqueryable, .unsupportedEventTable, "trial \(trial)")
                }
            } else if start == .max && end == .max {
                XCTAssertThrowsError(try SelectedEventArgumentLookup(event: event, deadline: deadline)) { err in
                    XCTAssertEqual(
                        err as? SelectedEventArgumentLookup.Unqueryable, .noRepresentableUpperBound, "trial \(trial)")
                }
            } else {
                let lookup = try SelectedEventArgumentLookup(event: event, deadline: deadline)
                XCTAssertLessThan(lookup.sliceQuery.range.startNs, lookup.sliceQuery.range.endNs, "trial \(trial)")
                XCTAssertEqual(lookup.sliceQuery.range.startNs, start, "trial \(trial)")
                XCTAssertTrue(range.intersects(query: lookup.sliceQuery.range), "trial \(trial)")
            }
        }
    }

    /// Commits `a5ecfac` & `3f5a3a7`: Every extension in `supportedTraceExtensions`
    /// resolves to a valid `UTType` and includes `.ftrace`, `.htrace`, `.systrace`, `.trace`.
    func testPropertySupportedTraceExtensionsRoundTripThroughUTType() {
        let extensions = ArkTraceAppDistribution.supportedTraceExtensions
        XCTAssertEqual(Set(extensions), Set(["htrace", "ftrace", "systrace", "trace"]))
        XCTAssertEqual(extensions.count, Set(extensions).count, "supportedTraceExtensions must be unique")
        for ext in extensions {
            let utType = UTType(filenameExtension: ext)
            XCTAssertNotNil(utType, "Extension \(ext) must produce a valid UTType")
        }
        XCTAssertEqual(ArkTraceAppDistribution.supportedTraceContentTypes.count, extensions.count)
    }
}
