# Machine Contracts & Shared Vectors

`arkdeck-contract.json` is the machine-readable export of
`parser_adapter_version`, `schema_adapter_version`, and `index_schema_version`.
`hack/verify_arkdeck_contract.py` checks it against the Swift source constants
and `api/index-definitions.json`. See
[ArkDeck integration](../docs/guides/ARKDECK_INTEGRATION.md).

Machine JSON 1.0 fixtures remain authoritative in
`test/swift/ArkTraceCLITests/Fixtures/MachineJSON`; `machine-fixtures-index.json`
records their exact SHA-256 digests and is verified by
`hack/verify_migration_contracts.py`.

`time-range-vectors.json` and `quality-vectors.json` cover `Int64` bounds,
half-open intervals, instant events, invalid inputs, and the diagnostic-message
privacy boundary. `quality-scopes.json` freezes the closed machine data-quality
scope vocabulary checked against `sources/ArkTraceCore/Model/TraceModels.swift`.

`cache-lease-vectors.json` freezes the length-prefixed parser key, entry
identifier, `.locks`/`.leases` layout, and `flock` lock order (`keyLock` →
`exclusiveEntryLease` → `ownerLock`) exercised by
`MigrationCacheContractTests`.

`index-definitions.json` freezes all 28 index definitions for index schema
version 4 in creation order, with columns and bootstrap/required flags checked
against `sources/ArkTraceStore/TraceDatabaseStagingPreparer.swift` and
`hack/benchmark_phase3.sh`.

`ready-metadata.json` is the format-1 Ready metadata codec fixture whose 13
root, 8 parser, 6 key, and 5 preparation fields are checked against
`sources/ArkTraceRuntime/TraceCache.swift` and `MigrationCacheMetadataTests`.
