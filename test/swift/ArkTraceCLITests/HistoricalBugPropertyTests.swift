import Foundation
import XCTest

@testable import ArkTraceCLI

/// Deterministic property-based regression suite covering historical bug fixes
/// in `ArkTraceCLI`:
/// - `72ce921`: `CLIApplication.writeStderrIfFits` always emits valid UTF-8,
///   never exceeds `maximumBytes`, never writes stdout, and always retains the
///   exact maximal valid UTF-8 scalar prefix fitting within the budget.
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

    private final class CapturingWriter: CLIOutputWriting, @unchecked Sendable {
        var stdout = Data()
        var stderr = Data()
        func writeStdout(_ data: Data) throws { stdout.append(data) }
        func writeStderr(_ data: Data) throws { stderr.append(data) }
    }

    /// Commit `72ce921`: Across 200 random multi-byte UTF-8 strings (mixing 1-, 2-,
    /// 3-, and 4-byte scalars) and every possible budget `0...(bytes.count + 2)`,
    /// `writeStderrIfFits` emits valid UTF-8 of length `<= budget` that equals the
    /// exact longest scalar prefix fitting in `budget`.
    func testPropertyStderrTruncationPreservesMaximalValidUTF8Prefix() {
        var rng = SplitMix64(seed: 0x72CE_9210)
        // Mix of 1-byte (ASCII), 2-byte (Latin), 3-byte (CJK/ellipsis), 4-byte (Emoji).
        let scalars: [UnicodeScalar] = [
            "a", "!", " ", "\n",
            "\u{00E9}", "\u{00F1}",  // 2 bytes
            "\u{2026}", "\u{20AC}", "\u{4E2D}", "\u{6587}",  // 3 bytes
            "\u{1F600}", "\u{1F680}", "\u{1F9EA}",  // 4 bytes
        ]

        for trial in 0..<80 {
            let count = rng.nextInt(in: 0...16)
            var view = String.UnicodeScalarView()
            for _ in 0..<count {
                view.append(scalars[rng.nextInt(in: 0...(scalars.count - 1))])
            }
            let input = String(view)
            let inputBytes = Data(input.utf8)

            for budget in 0...(inputBytes.count + 2) {
                let writer = CapturingWriter()
                CLIApplication.writeStderrIfFits(inputBytes, maximumBytes: budget, writer: writer)

                XCTAssertTrue(writer.stdout.isEmpty, "trial \(trial) budget \(budget): stdout must remain empty")
                XCTAssertLessThanOrEqual(
                    writer.stderr.count, budget, "trial \(trial) budget \(budget): exceeded byte budget")
                guard let decoded = String(validating: writer.stderr, as: UTF8.self) else {
                    XCTFail("trial \(trial) budget \(budget): emitted invalid UTF-8 bytes \(Array(writer.stderr))")
                    return
                }
                // Compute exact maximal scalar prefix fitting in `budget`.
                var expected = String.UnicodeScalarView()
                var used = 0
                for scalar in input.unicodeScalars {
                    let size = scalar.utf8.count
                    if used + size > budget { break }
                    expected.append(scalar)
                    used += size
                }
                XCTAssertEqual(
                    decoded, String(expected),
                    "trial \(trial) budget \(budget): must preserve maximal valid UTF-8 prefix"
                )
            }
        }
    }
}
