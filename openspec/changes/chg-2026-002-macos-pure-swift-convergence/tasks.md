# Tasks — CHG-2026-002

## TASK-MPS-001 — Converge OpenSpec and design specifications

- Status: done
- Objective: create `CHG-2026-002-macos-pure-swift-convergence`, mark Rust/XCFramework portions of `CHG-2026-001-native-product-consumer` as superseded while retaining pure Swift product configuration, and update `openspec/project.md`, `openspec/specs/product-boundaries/spec.md`, `openspec/changes/README.md`, `docs/design/SPECIFICATION.md`, `docs/design/DESIGN.md`, and `docs/design/TRACE_STREAMER.md` to declare pure macOS 26+ Apple silicon + pure Swift delivery.

## TASK-MPS-002 — Remove Rust hooks in App bootstrap, AppSupport, Rendering, and SwiftPM

- Status: done
- Objective: switch `apple/Apps/ArkTraceApp/NativeAppBootstrap.swift` to pure Swift `TraceProductConfiguration` + `TraceDocumentController` with zero diff in all other App UI files; implement pure Swift `view-state.json` local rollback backup in `TraceProductConfiguration.arkTrace(bundleURL:)`, `TraceViewStateStore`, and `TraceViewStateAccess`; remove `CArkTrace`, `ArkTraceRustRuntime`, `NativeTimelineSnapshot`, `#if ARKTRACE_NATIVE_RUNTIME` branches, Rust-only Swift tests, and `hack/api-baseline` Rust dependencies while keeping `APIBaseline.swift` intact; add `test/swift/ArkTraceAppSupportTests/TraceViewStateBackupTests.swift`.

## TASK-MPS-003 — Converge Xcode App packaging and macOS distribution scripts

- Status: done
- Objective: remove `prepare_macos_native_app.py`, `arktrace-host-process`, `ArkTraceRuntime/manifest.json`, and `ARKTRACE_RUST_XCFRAMEWORK` / `ARKTRACE_CARGO_CACHE_ROOT` wiring from `apple/ArkTrace.xcodeproj/project.pbxproj`, `hack/run-xcodebuild.sh`, `hack/run-swiftpm.sh`, and Phase 3 macOS distribution/verification scripts so the App bundles only verified `trace_streamer`, `TraceStreamer/manifest.json`, and license files.

## TASK-MPS-004 — Remove rust/, Windows artifacts, FFI contracts, CI lanes, and docs

- Status: done
- Objective: physically delete `rust/`, Windows TraceStreamer/license artifacts, `docs/migration-runs/`, `hack/swift-sdk-*`, `api/ffi-v2.*`, `api/bindings/`, `api/distribution/`, and Rust/FFI/Windows scripts and workflows; migrate pure-Swift rendering golden fixtures into `test/fixtures/rendering/`; update `hack/verify_arkdeck_contract.py`, `hack/verify_migration_contracts.py`, `hack/verify_licenses.sh`, `hack/verify_phase5_cli_distribution.py`, `sources/ArkTraceCLI/CLILicenseResources.swift`, `THIRD_PARTY_NOTICES.md`, `hack/ci_plan.sh`, `hack/test_ci_plan.sh`, `.github/workflows/ci.yml`, `justfile`, `AGENTS.md`, `CONTRIBUTING.md`, `README*.md`, `docs/guides/*`, `.gitignore`, and `.gitattributes`.

## TASK-MPS-005 — Full pure-Swift verification and residue audit

- Status: done
- Objective: verify 0-line UI diff, zero Rust/Windows/FFI residue outside `docs/archive/` and `openspec/changes/`, warning-free `hack/run-swiftpm.sh build` and `hack/run-swiftpm.sh test`, `hack/test_api_baseline.sh`, `hack/verify_arkdeck_contract.py --check`, `hack/test_ci_plan.sh`, offline `lane_contracts` checks, standalone `NativeAppBootstrap.swift` typecheck, and `hack/run-xcodebuild.sh` preflight behavior, and record results in `verification.md`.
