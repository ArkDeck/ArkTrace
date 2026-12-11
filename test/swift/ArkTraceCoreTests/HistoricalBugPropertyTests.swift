import Foundation
import XCTest

@testable import ArkTraceCore

/// Deterministic property-based regression suite covering historical bug fixes
/// in `ArkTraceCore`:
/// - `ef2dba2` / `1906ffd` / `3c94984`: `ArkTraceError.normalizedForPublicContract()`
///   idempotence, path redaction, and closed stage/code contracts.
/// - `3c94984`: 64-bit overflow-free `TraceEventIntersection` and `TraceTimeRange`
///   half-open + instant interval algebra.
/// - `1394675` / `7f0d635`: `TraceDataQualityScope.machineAllowed` and deterministic
///   quality issue semantics.
/// - `9638280`: `ArkTraceBoundedRegularFile` strict byte bounds and symlink refusal.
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

        mutating func nextInt64Boundary() -> Int64 {
            let specials: [Int64] = [
                .min, .min + 1, -1_000_000, -2, -1, 0, 1, 2, 1_000_000, .max - 1, .max,
            ]
            if next() % 3 == 0 {
                return specials[Int(next() % UInt64(specials.count))]
            }
            return Int64(bitPattern: next())
        }

        mutating func nextNonNegativeInt64Boundary() -> Int64 {
            let specials: [Int64] = [0, 1, 2, 10, 1_000, .max / 2, .max - 2, .max - 1, .max]
            if next() % 3 == 0 {
                return specials[Int(next() % UInt64(specials.count))]
            }
            return Int64(next() & UInt64(Int64.max))
        }
    }

    private func assertProperty<T>(
        _ name: String,
        seed: UInt64,
        trials: Int,
        generate: (inout SplitMix64) -> T,
        shrink: (T) -> [T] = { _ in [] },
        file: StaticString = #filePath,
        line: UInt = #line,
        predicate: (T) throws -> Bool
    ) rethrows {
        var rng = SplitMix64(seed: seed)
        for trial in 0..<trials {
            let sample = generate(&rng)
            if try !predicate(sample) {
                var minimal = sample
                var shrunkSteps = 0
                while shrunkSteps < 64 {
                    guard let smaller = try shrink(minimal).first(where: { try !predicate($0) }) else {
                        break
                    }
                    minimal = smaller
                    shrunkSteps += 1
                }
                XCTFail(
                    "Property '\(name)' failed on trial \(trial) (seed=\(seed), shrunk=\(shrunkSteps)): \(minimal)",
                    file: file,
                    line: line
                )
                return
            }
        }
    }

    /// Commits `ef2dba2`, `1906ffd`, `3c94984`: public error normalization is
    /// strictly idempotent, never leaks forbidden path keys or absolute host paths,
    /// and never collapses to an empty message.
    func testPropertyErrorNormalizationIsIdempotentAndPathSafe() {
        let allCodes = ArkTraceError.Code.allCases
        let allStages = ArkTraceError.Stage.allCases
        let forbiddenPaths = [
            "/Users/alice/secret.htrace",
            "/tmp/leak/db.sqlite",
            "/var/folders/private/trace",
        ]
        let safeValues = ["ok", "timeout", "123", "trace.htrace", ""]

        struct Sample {
            let code: ArkTraceError.Code
            let stage: ArkTraceError.Stage
            let message: String
            let retryable: Bool
            let details: [String: String]
        }

        assertProperty(
            "ArkTraceError.normalizedForPublicContract idempotence & path redaction",
            seed: 0xEF2D_BA20,
            trials: 300,
            generate: { rng in
                let code = allCodes[rng.nextInt(in: 0...(allCodes.count - 1))]
                let stage = allStages[rng.nextInt(in: 0...(allStages.count - 1))]
                let msg =
                    rng.next() % 2 == 0
                    ? "Failure at \(forbiddenPaths[rng.nextInt(in: 0...(forbiddenPaths.count - 1))])"
                    : safeValues[rng.nextInt(in: 0...(safeValues.count - 1))]
                let retryable = (rng.next() & 1) == 1
                var details: [String: String] = [:]
                let count = rng.nextInt(in: 0...4)
                let keys = ["reason", "path", "filePath", "sourcePath", "maximumBytes", "table"]
                for _ in 0..<count {
                    let k = keys[rng.nextInt(in: 0...(keys.count - 1))]
                    let v =
                        rng.next() % 2 == 0
                        ? forbiddenPaths[rng.nextInt(in: 0...(forbiddenPaths.count - 1))]
                        : safeValues[rng.nextInt(in: 0...(safeValues.count - 1))]
                    details[k] = v
                }
                return Sample(code: code, stage: stage, message: msg, retryable: retryable, details: details)
            }
        ) { (sample: Sample) in
            let raw = ArkTraceError(
                code: sample.code,
                stage: sample.stage,
                message: sample.message,
                retryable: sample.retryable,
                details: sample.details
            )
            let once = raw.normalizedForPublicContract()
            let twice = once.normalizedForPublicContract()
            guard once.publicContractViolation == nil else { return false }
            guard once.code == twice.code,
                once.stage == twice.stage,
                once.message == twice.message,
                once.retryable == twice.retryable,
                once.details == twice.details
            else { return false }
            // Invalid tuples must fail closed without echoing any original details.
            if let violation = raw.publicContractViolation {
                guard once.code == .internalError,
                    once.stage == .encoding,
                    once.details == ["reason": violation.rawValue]
                else { return false }
            }
            return true
        }
    }

    /// Commit `3c94984`: `TraceTimeRange.clippedOverlapNs` is symmetric, non-negative,
    /// overflow-free, and bounded by `min(a.durationNs, b.durationNs)`.
    func testPropertyTimeRangeOverlapAlgebraAndHalfOpenSemantics() throws {
        struct Sample {
            let aStart: Int64
            let aEnd: Int64
            let bStart: Int64
            let bEnd: Int64
        }

        try assertProperty(
            "TraceTimeRange overlap algebra & half-open semantics",
            seed: 0x71DE_0001,
            trials: 600,
            generate: { rng in
                let x1 = rng.nextNonNegativeInt64Boundary()
                let x2 = rng.nextNonNegativeInt64Boundary()
                let y1 = rng.nextNonNegativeInt64Boundary()
                let y2 = rng.nextNonNegativeInt64Boundary()
                return Sample(aStart: min(x1, x2), aEnd: max(x1, x2), bStart: min(y1, y2), bEnd: max(y1, y2))
            }
        ) { (s: Sample) in
            let a = try TraceTimeRange(startNs: s.aStart, endNs: s.aEnd)
            let b = try TraceTimeRange(startNs: s.bStart, endNs: s.bEnd)
            let ab = a.clippedOverlapNs(with: b)
            let ba = b.clippedOverlapNs(with: a)
            guard ab == ba, ab >= 0, ab <= min(a.durationNs, b.durationNs) else { return false }
            if a.isInstant || b.isInstant {
                guard ab == 0 else { return false }
            }
            if b.startNs < b.endNs {
                let expected =
                    a.isInstant
                    ? (b.startNs <= a.startNs && a.startNs < b.endNs)
                    : (a.startNs < b.endNs && a.endNs > b.startNs)
                guard a.intersects(query: b) == expected else { return false }
            }
            return true
        }
    }

    /// Commits `1394675` & `7f0d635`: physical counter table scopes (`measure.*` and
    /// `process_measure.*`) and viewer snapshot quality scopes stay in the closed
    /// `machineAllowed` set, while unknown scopes are excluded.
    func testPropertyDataQualityScopeWhitelistCoversCanonicalPhysicalTables() {
        let requiredScopes = [
            "measure.ts", "measure.filter_id", "measure.value", "measure.dur", "measure.optional",
            "process_measure.ts", "process_measure.filter_id", "process_measure.value",
            "process_measure.dur", "process_measure.optional",
            "timeline.cpu", "timeline.threadState", "timeline.frame",
            "timeline.namedSlice", "timeline.namedSlice.depth",
            "timeline.counter", "timeline.counter.duration",
            "timeline.density.occupancy", "timeline.density.dominantThread",
        ]
        for scope in requiredScopes {
            XCTAssertTrue(
                TraceDataQualityScope.machineAllowed.contains(scope),
                "Missing canonical scope \(scope)"
            )
        }
        assertProperty(
            "Random synthetic unknown scopes are not in machineAllowed",
            seed: 0x1394_6750,
            trials: 100,
            generate: { rng in "unknown_table_\(rng.next() % 10_000).col_\(rng.next() % 100)" }
        ) { scope in
            !TraceDataQualityScope.machineAllowed.contains(scope)
        }
    }

    /// Commit `9638280`: `ArkTraceBoundedRegularFile.read` enforces exact byte bounds
    /// across arbitrary file sizes and always refuses symlinks.
    func testPropertyBoundedRegularFileEnforcesExactByteBoundAndRefusesSymlinks() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-prop-bounded-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        struct Sample {
            let length: Int
            let limit: Int
        }

        try assertProperty(
            "ArkTraceBoundedRegularFile exact length vs limit boundary",
            seed: 0x9638_2800,
            trials: 40,
            generate: { rng in
                let limit = rng.nextInt(in: 1...2_048)
                let delta = rng.nextInt(in: -32...32)
                return Sample(length: max(0, limit + delta), limit: limit)
            }
        ) { (s: Sample) in
            let fileURL = root.appending(path: "f-\(s.length)-\(s.limit).bin")
            let linkURL = root.appending(path: "link-\(s.length)-\(s.limit).bin")
            let bytes = Data((0..<s.length).map { UInt8($0 & 0xFF) })
            try bytes.write(to: fileURL)
            try? FileManager.default.removeItem(at: linkURL)
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileURL)
            defer {
                try? FileManager.default.removeItem(at: fileURL)
                try? FileManager.default.removeItem(at: linkURL)
            }

            // Symlink must ALWAYS fail.
            do {
                _ = try ArkTraceBoundedRegularFile.read(at: linkURL, maximumByteCount: s.limit + s.length + 1)
                return false
            } catch {}

            // Regular file succeeds iff length <= limit.
            if s.length <= s.limit {
                let read = try ArkTraceBoundedRegularFile.read(at: fileURL, maximumByteCount: s.limit)
                return read == bytes
            } else {
                do {
                    _ = try ArkTraceBoundedRegularFile.read(at: fileURL, maximumByteCount: s.limit)
                    return false
                } catch {
                    return true
                }
            }
        }
    }
}
