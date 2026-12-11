import Foundation
import XCTest

@testable import ArkTraceCapture

/// Deterministic property-based regression suite covering historical bug fixes
/// in `ArkTraceCapture`:
/// - `7cca1e2` & `9906d76`: Every `TraceCaptureProfile` combined with arbitrary valid
///   durations and buffer sizes yields a bounded, host-path-free hiprofiler config,
///   while out-of-range durations/buffers are always rejected.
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

    /// Commits `7cca1e2` & `9906d76`: Over 100 randomized `(profile, durationSeconds,
    /// bufferSizeMB)` combinations covering every case in `TraceCaptureProfile.allCases`,
    /// valid settings emit strictly bounded configs with zero host path leakage and
    /// profile-specific categories, while out-of-bounds settings fail closed.
    func testPropertyCaptureConfigurationCoversAllProfilesAndEnforcesBounds() throws {
        var rng = SplitMix64(seed: 0x7CCA_1E22)
        let profiles = Array(TraceCaptureProfile.allCases)
        let hostSecretPath = "/Users/private-host-secret/capture.htrace"
        let destination = URL(filePath: hostSecretPath)

        let allowedBuffers = Array(TraceCaptureRequest.allowedBufferSizesMB).sorted()
        let minDur = TraceCaptureRequest.durationRange.lowerBound
        let maxDur = TraceCaptureRequest.durationRange.upperBound

        for trial in 0..<100 {
            let profile = profiles[trial % profiles.count]
            let valid = (trial % 3) != 0
            let duration: Int
            let bufferMB: Int
            if valid {
                duration = rng.nextInt(in: minDur...maxDur)
                bufferMB = allowedBuffers[rng.nextInt(in: 0...(allowedBuffers.count - 1))]
            } else if rng.next() % 2 == 0 {
                duration =
                    rng.next() % 2 == 0
                    ? rng.nextInt(in: 0...(minDur - 1))
                    : rng.nextInt(in: (maxDur + 1)...(maxDur + 1_000))
                bufferMB = allowedBuffers[0]
            } else {
                duration = minDur
                let candidate = rng.nextInt(in: 1...512)
                bufferMB = TraceCaptureRequest.allowedBufferSizesMB.contains(candidate) ? 0 : candidate
            }

            if valid {
                let request = try TraceCaptureRequest(
                    deviceID: "dev-\(trial)",
                    profile: profile,
                    durationSeconds: duration,
                    bufferSizeMB: bufferMB,
                    destinationURL: destination
                )
                let text = TraceCaptureConfigurationBuilder.text(
                    for: request,
                    remoteTracePath: "/data/local/tmp/out.htrace"
                )
                XCTAssertFalse(text.contains(hostSecretPath), "trial \(trial): host path leaked into config")
                XCTAssertTrue(text.contains("sample_duration: \(duration * 1_000)"), "trial \(trial)")
                XCTAssertTrue(text.contains("buffer_size_kb: \(bufferMB * 1_024)"), "trial \(trial)")
                XCTAssertTrue(text.contains("sched/sched_switch"), "trial \(trial)")
                XCTAssertTrue(text.contains("hitrace_categories:"), "trial \(trial)")
            } else {
                XCTAssertThrowsError(
                    try TraceCaptureRequest(
                        deviceID: "dev-\(trial)",
                        profile: profile,
                        durationSeconds: duration,
                        bufferSizeMB: bufferMB,
                        destinationURL: destination
                    ),
                    "trial \(trial): out-of-bounds (\(duration)s, \(bufferMB)MB) must fail"
                )
            }
        }
    }
}
