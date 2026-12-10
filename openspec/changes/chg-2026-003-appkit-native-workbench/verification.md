# Verification

> Change: CHG-2026-003-appkit-native-workbench

| AC | Method | Evidence | Result |
| --- | --- | --- | --- |
| AC-APP-001-01 | `sh hack/run-swiftpm.sh test` + `sh hack/verify_app_document_types.sh` | Unit/contract tests (`AppDistributionTests`, `TraceDocumentControllerTests`) + built `ArkTrace.app` Info.plist verified `["htrace","ftrace","systrace","trace"]` | passed (automated) |
| AC-APP-002-01 | `sh hack/run-swiftpm.sh test` (`TraceDocumentControllerTests`) | 130/130 tests in `ArkTraceAppSupportTests` passed, including replacement cancellation and new `testRevealTimeRangeUpdatesViewportAndRequestsTimelineFocus` | passed (unit) |
| AC-APP-003-01 | `sh hack/run-swiftpm.sh test` (`ObservationBoundaryTests`, `TraceDocumentControllerTests`) + `sh hack/run-xcodebuild.sh` | Full SwiftPM suite (672 executed, 0 failures, 0 warnings) + `ArkTrace.app` Debug build succeeded with 0 Swift warnings | passed (unit/build) |
| AC-APP-003-02 | `sh hack/run-swiftpm.sh test` (`AppCommandTests`, `ShortcutCatalogTests`, `SidebarLabelTests`, `TimelineNavigationKeyTests`) + `python3 hack/test_native_focus_button.py` | All source/layout/AppKit responder regressions passed (29/29 native focus button cases, 126/126 rendering tests, 130/130 AppSupport tests) | passed (unit/source/simulated responder) |
| AC-APP-003-03 | `sh hack/run-swiftpm.sh test` + `sh hack/run-xcodebuild.sh` | `AppCommandTests` verifies native `NSScrollView` hosting and `NSPopover` anchor; `RangeAnalysisTableView` + `RangeInspectorView` compile cleanly in `ArkTrace.app` | passed (unit/build; interactive desktop GUI check pending) |
| API / Palette / CI / Offline Contracts | `sh hack/test_api_baseline.sh`, `python3 hack/verify_palette.py`, `sh hack/test_ci_plan.sh`, `hack/verify_licenses.sh`, `hack/verify_trace_streamer_lock.sh`, `python3 hack/verify_arkdeck_contract.py --check` | All offline verifiers and out-of-package `ArkTraceAPIBaseline` build passed | passed (offline contracts) |

Note: Unit tests, source contracts, simulated native responder regressions (`test_native_focus_button.py`), and unsigned `ArkTrace.app` compilation do not replace interactive desktop GUI / VoiceOver / live-device capture visual inspection or signed release notarization gates.
