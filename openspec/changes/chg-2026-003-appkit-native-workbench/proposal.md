---
id: CHG-2026-003-appkit-native-workbench
revision: 1
status: proposed
class: desktop-ux
owner: fuhanfeng
platforms: [macos]
---

# CHG-2026-003 — AppKit + SwiftUI Native macOS Workbench Upgrade

## Why

`ArkTrace.app` previously used a pure SwiftUI shell (`NavigationSplitView`, `HSplitView`/`VSplitView`, `List(.sidebar)`, and a SwiftUI `ScrollView` wrapping `TimelineNSView`). That shell required layout compromises — notably a `10pt` `canvasGutter` to prevent translucent sidebar glass from blurring the left edge of the timeline, double-layer scroll synchronization around `TimelineNSView`, manually offset overlay panels for flag tag editing instead of native popovers, and stacked vertical `LabeledContent` lists for range analysis instead of sortable multi-column tables.

Adopting the same native AppKit + SwiftUI hybrid workbench pattern proved in sibling repository `ArkDeck` delivers Instruments / Xcode / Reveal desktop density, 1px edge-to-edge split geometry, native source-list and table performance, deterministic first-responder keyboard routing, and tighter visual polish — while keeping the shared engine, `ArkDeck` package-external public API, accessibility contracts (`AT-A11Y-*`, `AT-APP-003`, `AT-APP-009`, `AT-APP-010`, `AT-APP-011`), and color palette contrast contracts intact.

## What changes

- **In scope**:
  - Replace the pure SwiftUI root shell with a native AppKit `NSApplicationDelegate` + `MainWindowController` (`.fullSizeContentView` + `.unifiedCompact` `NSToolbar`, frame autosave, window-wide trace file drag & drop, and deterministic `NSMenu` responder actions including `⌘0` / `⌥⌘0` pane toggles and `⌘F` / `⇧⌘F` dual search).
  - Add an Instruments / Xcode Scheme-style `DocumentStatusCapsuleControl` in the toolbar showing current trace filename, total duration, loading stage progress, Cache Hit badge, and quick-switch menu.
  - Replace `NavigationSplitView` + `HSplitView`/`VSplitView` with nested `NSSplitViewController`s (`dividerStyle = .thin`, `NSVisualEffectView(.sidebar)` for the sidebar, opaque semantic background for the detail pane), removing the `10pt` `canvasGutter` compromise while preserving `TraceViewerLayoutPolicy` auto-collapse/restore and right/bottom Inspector docking.
  - Rebuild the sidebar with native `NSVisualEffectView(.sidebar)` + `NSOutlineView(.sourceList)` + compact process-filter `NSSearchField`, preserving non-truncating multi-line track/process titles, Recent missing-file dimming & context menu, keyboard-steppable Search Results, Pinned drag-and-drop reordering, Option-click group expansion, inline depth toggle, and pin buttons.
  - Host `TimelineNSView` directly inside a native AppKit `NSScrollView` stage (`TraceTimelineStageViewController`) with a native `NSPopover` flag tag editor, viewport focus border, loading stage, and bottom-leading error recovery overlay.
  - Upgrade the Inspector with an Xcode-style click/right-click-to-copy property grid, native `NSTableView` sortable/resizable multi-column range analysis tables with inline proportion bars and timeline reveal, and click-to-jump Annotations rows.
  - Refine auxiliary native windows (`Capture Trace`, `.preference` `Settings`, and keycap-styled `Keyboard Shortcuts`) and update `TraceShortcutCatalog`, `README.md`, `README.zh-CN.md`, `Localizable.xcstrings`, and source/unit contract tests.
  - Expose minimal additive public helpers (`TimelineNSView.accessibilityLabelText`, `TraceDocumentController.revealTimeRange(_:)`, `TraceShortcutCatalog.workbench`) with zero breaking changes to existing public APIs.
- **Out of scope**:
  - Changing parser, SQLite store, cache format, CLI contracts, `TimelineColorPalette.swift` colors, or downstream `ArkDeck` repository files.

## Scope

- Requirements: `REQ-APP-001`, `REQ-APP-002`, `REQ-APP-003`
- Acceptance: `AC-APP-001-01`, `AC-APP-002-01`, `AC-APP-003-01`, plus new `AC-APP-003-02` (edge-to-edge native splits & pane toggle shortcuts) and `AC-APP-003-03` (native popover flag editing & sortable range analysis tables)
- SPECIFICATION: `AT-APP-001`, `AT-APP-002`, `AT-APP-003`, `AT-APP-009`, `AT-APP-010`, `AT-APP-011`, `AT-APP-012`
- Contracts: `hack/api-baseline/`, `TimelineColorPalette.swift` (`hack/verify_palette.py`), `TraceShortcutCatalog` (`ShortcutCatalogTests`), `Localizable.xcstrings` (`LocalizationCatalogTests`)

## Safety, privacy, and compatibility

- **Failure modes**: Startup/shutdown barriers (`NativeAppBootstrap`), document replacement cancellation, missing recent files, and capture window dismiss protection remain fail-closed. Narrow-window auto-collapse never overwrites the user's persisted `inspectorVisible` preference.
- **Data and schema compatibility**: No changes to cache directory layout, SQLite schema, `view-state.json`, rollback backups, or `UserDefaults` preference keys (`inspectorDock`, `inspectorVisible`, recent bookmarks).
- **Platform impact**: Pure macOS 26+ Apple silicon (`Swift 6.4` / language mode 6, strict concurrency & strict memory safety). No breaking changes to any Swift package public API consumed by `ArkDeck`.
- **Rollback**: Revert this change set cleanly; persisted preferences and cached traces remain compatible.
