---
id: CHG-2026-002-macos-pure-swift-convergence
revision: 1
status: proposed
class: platform
owner: fuhanfeng
platforms: [macos]
---

# CHG-2026-002 — Converge ArkTrace to pure macOS and pure Swift architecture

## Why

Maintaining parallel Rust, C-ABI/XCFramework, and Windows x64 CLI layers alongside the native Swift 6.4 / macOS 26+ Apple silicon implementation duplicates parser orchestration, SQLite storage, viewport snapshot packing, and CI maintenance without adding macOS product capability. Aligning with ArkDeck `CHG-2026-089-macos-pure-swift-convergence`, ArkTrace converges exclusively on a pure macOS (macOS 26+ / Apple silicon) and pure Swift (Swift 6.4 / language mode 6) architecture.

## What changes

- **In scope**:
  - Remove the in-tree `rust/` workspace (including `crates/`, `fuzz/`, `Cargo.*`, `rust-toolchain.toml`), C-ABI/XCFramework bridge (`CArkTrace`, `ArkTraceRustRuntime`, `api/ffi-v2.*`, `api/bindings/`), and Windows x64 CLI port artifacts (`third_party/trace-streamer/windows*`, `LICENSES-windows/`, `windows-license-inventory.json`, `api/distribution/`, Windows CI workflow and scripts).
  - Switch `apple/Apps/ArkTraceApp/NativeAppBootstrap.swift` back to pure Swift `TraceProductConfiguration` + `TraceDocumentController` + pinned `TraceBundledParserResolver` while preserving the existing `NativeAppBootstrap` / `ArkTraceApplicationDelegate` / `NativeAppStartupView` interface so all UI views remain untouched (0-line UI diff).
  - Implement pure Swift local `view-state.json` rollback backups in `TraceProductConfiguration.arkTrace(bundleURL:)`, `TraceViewStateStore`, and `TraceViewStateAccess` so toolbar `TraceViewStateBackupButton` and `TraceViewStateBackupPresentation` continue working identically without Rust.
  - Converge `Package.swift`, `apple/ArkTrace.xcodeproj/project.pbxproj`, `hack/run-swiftpm.sh`, `hack/run-xcodebuild.sh`, Phase 3 macOS App packaging scripts, `hack/verify_arkdeck_contract.py`, `hack/ci_plan.sh`, `.github/workflows/ci.yml`, `justfile`, and repository documentation to pure macOS + pure Swift.
  - Supersede the Rust Native Runtime, XCFramework SDK staging, and `arktrace-host-process` packaging portions of `CHG-2026-001-native-product-consumer` while retaining its generic pure Swift `TraceProductConfiguration` and `TraceBundledParserExecutionPolicy` capabilities.
- **Out of scope**:
  - Modifying `apple/Apps/ArkTraceApp/` UI views, assets, or localization outside `NativeAppBootstrap.swift`.
  - Changing `sources/ArkTraceRendering/` rendering, color palette (`TimelineColorPalette.swift`), geometry, shortcuts (`TraceShortcutCatalog`), accessibility, or localization behavior.
  - Changing `api/arkdeck-contract.json` version values (`parser_adapter_version`, `schema_adapter_version`, `index_schema_version`), `api/index-definitions.json`, `api/ready-metadata.json`, or Machine JSON 1.0 schemas.
  - Modifying downstream ArkDeck repository files.
- **Observable behavior before and after**:
  - macOS App UI, shortcuts, timeline rendering, inspector, capture, and manual view-state backup UX remain unchanged.
  - All pure Swift package products (`ArkTraceCore`, `ArkTraceParser`, `ArkTraceStore`, `ArkTraceRuntime`, `ArkTraceAnalysis`, `ArkTraceRendering`, `ArkTraceAppSupport`, `ArkTraceCapture`, `ArkTraceCLI`, `arktrace`) and package-external Swift APIs (`hack/api-baseline`) remain intact with `.strictMemorySafety()`.
  - Declared delivery narrows to macOS 26+ Apple silicon native App and CLI only; Rust/FFI/Windows build targets and CI lanes are removed.

## Scope

- Requirements: `REQ-SYS-002`
- Acceptance: `AC-SYS-002-01` (preserved), `AC-SYS-002-02` / `AC-SYS-002-03` (Rust runtime & XCFramework portions superseded; pure Swift fixed product configuration preserved)
- SPECIFICATION: `AT-SYS-002`, `AT-SYS-006`, §2.1
- Contracts: `api/arkdeck-contract.json`, `api/index-definitions.json`, `api/ready-metadata.json`, `api/quality-scopes.json`, `api/quality-vectors.json`, `api/time-range-vectors.json`, `api/cache-lease-vectors.json`, `api/machine-fixtures-index.json` (retained; `api/ffi-v2.*`, `api/bindings/`, `api/distribution/` removed)
- Core baseline bump: not used in this repository

## Safety, privacy, and compatibility

- **Failure modes**: Missing or mismatched bundled `trace_streamer` / `manifest.json`, invalid private product storage roots, or unreadable view-state sidecars continue to fail closed with typed `ArkTraceError` / `TraceAppErrorPresentation` values without PATH fallback or data loss.
- **Data and schema compatibility**: Content-addressed cache layout, Ready metadata v1, schema adapter v2, index schema v4, `view-state.json` v1, and rollback backup bundle layout (`rollback/<backupIdentifier>/{view-state.json,receipt.json}`) remain unchanged.
- **Platform impact**: Pure macOS 26+ Apple silicon (`Swift 6.4` / language mode 6, CI pinned `Xcode 27.0`). Core, Runtime, CLI, and ArkDeck analyzer remain host-only (no `ArkTraceCapture` linkage); raw trace immutability, trace-relative `Int64` half-open intervals, `ipid`/`itid` identity, and off-`MainActor` IO/hashing/parsing/SQLite boundaries are unchanged.
- **Rollback**: Revert the convergence commits before release; no user data format migration is introduced.
