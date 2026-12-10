# Verification — CHG-2026-002

> Change: CHG-2026-002-macos-pure-swift-convergence@r1
> Environment: macOS 27.2.1 (arm64), Xcode 27.2, Swift 6.4.2

## Executed and Passed

1. **UI zero-diff audit (`apple/Apps/ArkTraceApp/`)**
   - Command: `git diff --stat -- apple/Apps/ArkTraceApp/`
   - Result: Passed. Only `NativeAppBootstrap.swift` (+17/-14) and pre-existing user-modified `Assets.xcassets/AppIcon.appiconset/icon_512x512@2x.png` changed; 0 lines changed across `ArkTraceApp.swift`, `Capture/`, `Help/`, `Inspector/`, `Settings/`, `Shared/`, `Sidebar/`, `Viewer/`, `Localizable.xcstrings`.
   - `sources/ArkTraceRendering/` diff: strictly `NativeTimelineSnapshot.swift` deleted and `#if ARKTRACE_NATIVE_RUNTIME` removed from `TimelineSnapshotLoader.swift` (0 changes to rendering, `TimelineColorPalette.swift`, geometry, `TraceShortcutCatalog`, accessibility, or localization).
   - `hack/api-baseline/Sources/ArkTraceAPIBaseline/APIBaseline.swift`: 0 lines changed.

2. **Residue and deleted-path audit**
   - Deleted paths verified absent: `rust/`, `docs/migration-runs/`, `api/bindings/`, `api/distribution/`, `api/ffi-v2.json`, `api/ffi-v2.sha256`, `third_party/trace-streamer/windows-x86_64/`, `third_party/trace-streamer/LICENSES-windows/`, `third_party/trace-streamer/windows-license-inventory.json`, `.github/workflows/windows-production-acceptance.yml`, `.github/workflows/fuzz-nightly.yml`.
   - Pruned `find` (excluding `.git`, `.claude`, `docs/archive`, `.build`): 0 matches for `*.rs`, `Cargo.toml`, `Cargo.lock`, `rust-toolchain.toml`, `*.ps1`.
   - `git grep` (excluding `docs/archive/**` and `openspec/changes/**`): 0 matches for forbidden symbols (`ARKTRACE_RUST_XCFRAMEWORK`, `ARKTRACE_NATIVE_RUNTIME`, `ArkTraceRustRuntime`, `CArkTrace`, `lane_rust_*`, `windows-production-acceptance`, `fuzz-nightly`, `run-cargo`, `cargo_cache`, `prepare_macos_native_app`, `arktrace-host-process`, `ffi-v2`, `ARKTRACE_RUST_PROCESS_FIXTURES`, `ARKTRACE_RUST_SDK_FIXTURES`, `nativeSDKBuildFingerprint`) and 0 broader `\b(rust|cargo|xcframework|windows)\b` hits.
   - `git diff --check`: passed (0 whitespace/conflict issues).

3. **Full macOS App build & bundle verification (with pinned `trace_streamer`)**
   - Restored gitignored `third_party/trace-streamer/macx/trace_streamer` verified byte-identical to `third_party/trace-streamer/macx/manifest.json` (`binarySHA256 = 0665e04e4abf2c2b60e173f6c666cb91844557c85d45386a03962e56804fa55a`, matching GitHub prerelease `trace-streamer-4.3.7-0665e04e4abf` and ArkDeck's LFS-tracked copy).
   - `sh hack/run-xcodebuild.sh`: `** BUILD SUCCEEDED **`, 0 Swift/Clang compiler warnings.
   - `sh hack/verify_app_document_types.sh "$HOME/Library/Caches/com.arkdeck.ArkTrace/Xcode/Shared/Products/Debug/ArkTrace.app"`: passed (`["htrace","ftrace","systrace","trace"]`).
   - Built `ArkTrace.app` bundle checks: `Contents/Helpers/trace_streamer` (`0755`, SHA-256 verified), `Contents/Resources/TraceStreamer/manifest.json` (`0644`), `LICENSE` (`0644`), `THIRD_PARTY_NOTICES.md` (`0644`, 2645 bytes), `license-inventory.json` (`0644`); confirmed absence of `arktrace-host-process` and `ArkTraceRuntime/`.

4. **SwiftPM build and full unfiltered test suite (with pinned `trace_streamer`)**
   - `sh hack/run-swiftpm.sh build`: passed, 0 compiler warnings.
   - `sh hack/run-swiftpm.sh test` (no `--skip` flags): passed across all 9 test targets (`664` executed, `658` passed, `6` opt-in env-gated helper/benchmark hooks skipped, `0` parser-missing skips, `0` failures, `0` compiler warnings):
     - `ArkTraceCoreTests`: 36/36 passed
     - `ArkTraceParserTests`: 48/48 passed (0 skipped; all real-parser tests ran)
     - `ArkTraceStoreTests`: 120/120 passed
     - `ArkTraceAnalysisTests`: 39/39 passed
     - `ArkTraceRenderingTests`: 125/125 passed (including `HotSnapshotHitCanonicalTests` and `HotWireRenderFactsCanonicalTests` against `test/fixtures/rendering/`)
     - `ArkTraceAppSupportTests`: 123/123 passed (0 skipped; including all 5 `AppDistributionTests/testBundled*`, `ShortcutCatalogTests`, and 6 new `TraceViewStateBackupTests`)
     - `ArkTraceCaptureTests`: 22/22 passed
     - `ArkTraceCLITests`: 71/71 passed (0 skipped; including `CLITests` license pin checks and both real-fixture end-to-end CLI tests)
     - `ArkTraceIntegrationTests`: 80 executed, 74 passed, 6 opt-in env-gated hooks skipped (`testCacheCrossProcessWorker` + 5 `*WhenRequested` Phase 1–3 evidence gates), 0 failures

5. **Package-external public API baseline**
   - `sh hack/test_api_baseline.sh`: passed (`API baseline: promised public surface compiles from outside the package`).

6. **Offline `lane_contracts`, `lane_app`, and Phase 5 CLI distribution contracts**
   - Normalized copied static resource permissions (`chmod 644` files / `chmod 755` `LICENSES` directories) after `ditto --noqtn` in `hack/build_phase5_cli_distribution_candidate.sh`, `hack/package_phase5_cli_distribution.sh`, and `hack/test_phase5_cli_distribution_contract.sh` so restrictive-umask / Dropbox `0600` checkouts produce the reviewed `0644` layout without relaxing `hack/verify_phase5_cli_distribution.py`.
   - `sh hack/verify_licenses.sh`: passed (`product=MIT components=14 buildTools=2 policy=conservative-source-closure`).
   - `sh hack/test_license_verifier.sh`: passed.
   - `sh hack/verify_trace_streamer_lock.sh`: passed (`recipe=c53ec8a657f05b92a019536ab162a8ebb7d4317162f20abcfb6c688b2f31bb00`).
   - `python3 hack/verify_arkdeck_contract.py --check`: passed (`parser 1, schema 2, index 4`).
   - `python3 hack/verify_palette.py --report` and `python3 hack/test_palette_verifier.py` (21/21): passed.
   - `sh hack/test_phase6.sh`: passed.
   - `sh hack/test_phase3_distribution_contract.sh`: passed.
   - `sh hack/test_phase5_cli_distribution_contract.sh`: passed (on Dropbox-backed working tree).
   - `sh hack/test_ci_plan.sh` (30/30 cases): passed.
   - `python3 hack/test_run_swiftpm.py` (6/6): passed.
   - `python3 hack/test_run_xcodebuild.py` (6/6): passed.
   - `python3 hack/verify_migration_contracts.py` and `python3 hack/test_migration_contracts.py` (2/2): passed.
   - `sh hack/test_scheduled_ci_alert.sh`: passed.
   - `python3 hack/test_native_focus_button.py` (29/29 cases): passed.

## Not Executed (Out of Scope for Local Unsigned Convergence)

- Developer ID code signing, notarization, and Gatekeeper stapling of release archives (`hack/build_phase3_distribution_candidate.sh` / `hack/package_phase3.sh` / `hack/build_phase5_cli_distribution_candidate.sh` / `hack/package_phase5_cli_distribution.sh`), which require Apple Developer ID credentials.
- Opt-in large-fixture performance benchmarks (`benchmark-slow` / `*WhenRequested` evidence gates) and physical OpenHarmony device capture verification.
