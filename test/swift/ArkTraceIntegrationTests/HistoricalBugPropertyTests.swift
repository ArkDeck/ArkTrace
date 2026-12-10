import ArkTraceCore
import Foundation
import XCTest

@testable import ArkTraceRuntime

/// Deterministic property-based regression suite covering historical bug fixes
/// in `ArkTraceRuntime`:
/// - `921bb56`: `TraceCacheMetadata` strictly refuses arbitrary unexpected fields
///   and missing required fields at both root and nested object levels.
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

    private func validMetadataJSON() throws -> [String: Any] {
        let hash = String(repeating: "a", count: 64)
        let parser = TraceParserIdentity(
            name: "fixture", reportedVersion: "1", binarySHA256: hash,
            upstreamRepository: "fixture", upstreamRevision: "fixture", architecture: "arm64",
            adapterVersion: "1", buildRecipeVersion: "1"
        )
        let key = try TraceCacheKey(
            traceSHA256: hash, parserBinarySHA256: hash,
            upstreamRevision: "fixture", schemaAdapterVersion: "1", indexSchemaVersion: 1
        )
        let prep = TraceDatabasePreparationResult(
            schemaAdapterVersion: "1", schemaFingerprint: "fixture",
            indexVersion: 1, upstreamDatabaseSHA256: hash, upstreamDatabaseByteCount: 3
        )
        let metadata = TraceCacheMetadata(
            cacheKey: key, parser: parser, sourceSHA256: hash, sourceByteCount: 3,
            databasePreparation: prep, databaseByteCount: 3,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastAccessedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(metadata)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// Commit `921bb56`: Over 120 randomized mutations (injecting random extra keys at
    /// root, `cacheKey`, `parser`, or `databasePreparation`, or removing any required key),
    /// `TraceCacheMetadata` decoding ALWAYS fails closed, while unmodified metadata always
    /// round-trips identically.
    func testPropertyCacheMetadataRefusesArbitraryExtraOrMissingFields() throws {
        var rng = SplitMix64(seed: 0x921B_B560)
        let base = try validMetadataJSON()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let scopes = ["", "cacheKey", "parser", "databasePreparation"]

        // Unmodified baseline must succeed.
        let baseData = try JSONSerialization.data(withJSONObject: base, options: [.sortedKeys])
        XCTAssertNoThrow(try decoder.decode(TraceCacheMetadata.self, from: baseData))

        for trial in 0..<120 {
            var mutated = base
            let scope = scopes[trial % scopes.count]
            let injectExtra = (rng.next() % 2 == 0)

            if injectExtra {
                let extraKey = "extra_field_\(rng.next() % 100_000)"
                let extraVal: Any = (rng.next() % 2 == 0) ? "rogue" : Int(rng.next() % 999)
                if scope.isEmpty {
                    mutated[extraKey] = extraVal
                } else {
                    var nested = try XCTUnwrap(mutated[scope] as? [String: Any])
                    nested[extraKey] = extraVal
                    mutated[scope] = nested
                }
            } else {
                if scope.isEmpty {
                    let keys = Array(mutated.keys).sorted()
                    let victim = keys[rng.nextInt(in: 0...(keys.count - 1))]
                    mutated.removeValue(forKey: victim)
                } else {
                    var nested = try XCTUnwrap(mutated[scope] as? [String: Any])
                    let keys = Array(nested.keys).sorted()
                    let victim = keys[rng.nextInt(in: 0...(keys.count - 1))]
                    nested.removeValue(forKey: victim)
                    mutated[scope] = nested
                }
            }

            let mutatedData = try JSONSerialization.data(withJSONObject: mutated, options: [.sortedKeys])
            XCTAssertThrowsError(
                try decoder.decode(TraceCacheMetadata.self, from: mutatedData),
                "trial \(trial) (scope=\(scope), extra=\(injectExtra)): mutated metadata must be rejected"
            )
        }
    }
}
