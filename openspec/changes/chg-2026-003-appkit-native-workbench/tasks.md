# Tasks

> Change: CHG-2026-003-appkit-native-workbench

## TASK-001 OpenSpec, Shortcut Catalog, and Additive Engine Hooks

- Status: done
- Objective: Create the change package, add the `workbench` shortcut section to `TraceShortcutCatalog` (syncing `README.md` and `README.zh-CN.md`), and add non-breaking host helpers (`TimelineNSView.resignFirstResponder()` and `TraceDocumentController.revealTimeRange(_:)`).
- Allowed paths: `openspec/changes/chg-2026-003-appkit-native-workbench/`, `sources/ArkTraceAppSupport/`, `sources/ArkTraceRendering/TimelineNSView.swift`, `README.md`, `README.zh-CN.md`
- Depends on: none
- Verification: `sh hack/run-swiftpm.sh test --filter ShortcutCatalogTests` and `sh hack/test_api_baseline.sh`
- Stop when: OpenSpec files exist, shortcut tables match both READMEs, and API baseline compiles cleanly.

## TASK-002 Native AppKit Main Window, Unified Compact Toolbar, Status Capsule, and Nested Splits

- Status: done
- Objective: Implement `MainActorObservation`, `WorkbenchChrome`, `ArkTraceApp` (`NSApplicationDelegate`), `MainWindowController`, `DocumentStatusCapsuleControl`, `MainSplitViewController`, `TraceDetailSplitViewController`, and auxiliary native window controllers.
- Allowed paths: `apple/Apps/ArkTraceApp/`, `apple/ArkTrace.xcodeproj/project.pbxproj`
- Depends on: TASK-001
- Verification: `sh hack/run-xcodebuild.sh`
- Stop when: Main window launches with `.fullSizeContentView` + `.unifiedCompact` toolbar, status capsule, dual search routing, edge-to-edge 1px splits, and auto-collapse/restore layout policy.

## TASK-003 Native NSOutlineView Sidebar and Native NSScrollView Timeline Stage + NSPopover Flag Editor

- Status: done
- Objective: Replace SwiftUI sidebar list with `NSVisualEffectView(.sidebar)` + `NSOutlineView(.sourceList)` (wrapping non-truncating cells, Recent context menu, Search keyboard stepping, Pinned drag reorder, Option-click expansion, depth/pin controls) and replace SwiftUI timeline scroll wrapper with native `NSScrollView` hosting `TimelineNSView` + native `NSPopover` `FlagTagEditor`.
- Allowed paths: `apple/Apps/ArkTraceApp/`, `apple/ArkTrace.xcodeproj/project.pbxproj`
- Depends on: TASK-002
- Verification: `sh hack/run-xcodebuild.sh`
- Stop when: Sidebar and Timeline stage compile cleanly under strict concurrency + strict memory safety with isolated per-domain observations.

## TASK-004 Instruments-Grade Inspector, Auxiliary Window Polish, and Bilingual Localization

- Status: done
- Objective: Upgrade Inspector with click-to-copy property grid, native `NSTableView` range analysis tables with inline progress bars and column sorting, click-to-jump annotations, refined Capture/Settings/Shortcuts windows, and complete `Localizable.xcstrings` coverage.
- Allowed paths: `apple/Apps/ArkTraceApp/`, `apple/ArkTrace.xcodeproj/project.pbxproj`
- Depends on: TASK-003
- Verification: `sh hack/run-xcodebuild.sh`, `sh hack/run-swiftpm.sh test --filter LocalizationCatalogTests`
- Stop when: All views and localizations build cleanly with zero warnings.

## TASK-005 Upgrade Contract Tests and Run All Verification Gates

- Status: done
- Objective: Adapt `ObservationBoundaryTests`, `AppCommandTests`, `SidebarLabelTests`, and `ShortcutCatalogTests` to enforce every invariant against the new AppKit + SwiftUI hybrid architecture, add unit tests for new additive controller/view helpers, and run full SwiftPM, API baseline, palette, CI planner, native focus button, and Xcode app build gates.
- Allowed paths: `test/swift/ArkTraceAppSupportTests/`, `test/swift/ArkTraceRenderingTests/`, `openspec/changes/chg-2026-003-appkit-native-workbench/verification.md`
- Depends on: TASK-004
- Verification: Full gate suite in proposal and DoD.
- Stop when: Every automated build, test, and contract verification passes with zero warnings.
