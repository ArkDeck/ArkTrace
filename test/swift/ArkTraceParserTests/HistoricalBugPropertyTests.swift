import ArkTraceCore
import XCTest

@testable import ArkTraceParser

/// Deterministic property-based regression suite covering historical bug fixes
/// in `ArkTraceParser`:
/// - `7cca1e2`: `TraceStreamerProgressScanner` arbitrary chunk framing invariance
///   and exact `residualLimit` (4096-byte) tail drop boundary.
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
                var steps = 0
                while steps < 32 {
                    guard let smaller = try shrink(minimal).first(where: { try !predicate($0) }) else { break }
                    minimal = smaller
                    steps += 1
                }
                XCTFail(
                    "Property '\(name)' failed on trial \(trial) (seed=\(seed)): \(minimal)", file: file, line: line)
                return
            }
        }
    }

    /// Commit `7cca1e2`: Any stream of valid `LoadingFile` records interleaved with
    /// non-record noise produces the exact same final reported byte offset regardless
    /// of how pipe reads split the bytes across chunks.
    func testPropertyProgressScannerIsInvariantToArbitraryChunkSplits() {
        struct Sample {
            let payload: String
            let splitPoints: [Int]
            let expectedLastBytes: Int64
        }

        assertProperty(
            "TraceStreamerProgressScanner chunk-split invariance",
            seed: 0x7CCA_1E20,
            trials: 150,
            generate: { rng in
                let recordCount = rng.nextInt(in: 1...8)
                var text = ""
                var lastBytes: Int64 = 0
                for _ in 0..<recordCount {
                    if rng.next() % 2 == 0 {
                        text += "NoiseLine:\t\(rng.next() % 1000)\r"
                    }
                    let whole = rng.nextInt(in: 0...4_096)
                    let hundredths = rng.nextInt(in: 0...99)
                    let decimal = String(format: "%d.%02d", whole, hundredths)
                    text += "\rLoadingFile:\t\(decimal) MB\r"
                    lastBytes = Int64(whole) * 1_000_000 + Int64(hundredths) * 10_000
                }
                let length = text.utf8.count
                let cuts = rng.nextInt(in: 1...min(24, max(1, length)))
                var points: [Int] = []
                for _ in 0..<cuts {
                    points.append(rng.nextInt(in: 0...length))
                }
                points.sort()
                return Sample(payload: text, splitPoints: points, expectedLastBytes: lastBytes)
            }
        ) { sample in
            let bytes = Array(sample.payload.utf8)
            var single = TraceStreamerProgressScanner()
            let singleResult = single.consume(sample.payload)

            var chunked = TraceStreamerProgressScanner()
            var lastChunked: Int64?
            var cursor = 0
            for cut in sample.splitPoints where cut > cursor {
                let chunk = String(decoding: bytes[cursor..<cut], as: UTF8.self)
                if let value = chunked.consume(chunk) { lastChunked = value }
                cursor = cut
            }
            if cursor < bytes.count {
                let tail = String(decoding: bytes[cursor..<bytes.count], as: UTF8.self)
                if let value = chunked.consume(tail) { lastChunked = value }
            }
            return singleResult == sample.expectedLastBytes && lastChunked == sample.expectedLastBytes
        }
    }

    /// Commit `7cca1e2`: An unterminated split record whose held tail fits in
    /// `residualLimit` (4096 bytes) always completes on the next chunk, while any
    /// tail exceeding `residualLimit` is dropped without wedging subsequent records.
    func testPropertyProgressScannerEnforcesExactResidualLimitBoundary() {
        struct Sample {
            let wholeMB: Int
            let overflowBytes: Int  // -16...16 relative to residualLimit
        }

        assertProperty(
            "TraceStreamerProgressScanner exact residualLimit boundary",
            seed: 0x7CCA_1E21,
            trials: 100,
            generate: { rng in
                Sample(
                    wholeMB: rng.nextInt(in: 1...500),
                    overflowBytes: rng.nextInt(in: -16...16)
                )
            }
        ) { s in
            let head = "LoadingFile:\t\(s.wholeMB).25"
            let targetTailLen = TraceStreamerProgressScanner.residualLimit + s.overflowBytes
            let padding = max(0, targetTailLen - head.utf8.count)
            let chunk1 = String(repeating: "x", count: padding) + head
            var scanner = TraceStreamerProgressScanner()
            guard scanner.consume(chunk1) == nil else { return false }
            let completed = scanner.consume(" MB\r")
            let expected = Int64(s.wholeMB) * 1_000_000 + 250_000
            if chunk1.utf8.count <= TraceStreamerProgressScanner.residualLimit {
                guard completed == expected else { return false }
            } else {
                guard completed == nil else { return false }
            }
            // Scanner must remain healthy for subsequent complete records.
            return scanner.consume("\rLoadingFile:\t1.00 MB\r") == 1_000_000
        }
    }
}
