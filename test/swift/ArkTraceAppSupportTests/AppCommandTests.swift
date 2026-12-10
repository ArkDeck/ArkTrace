import Foundation
import XCTest

/// Source-level contract guard for ArkTrace's native AppKit menu commands,
/// deterministic dual-search AppKit first responder routing, edge-to-edge split
/// architecture, native popover flag editor, and Capture workflow entry points.
final class AppCommandTests: XCTestCase {
    private func source() throws -> String {
        try AppSource.read().text
    }

    private func block(_ name: String) throws -> String {
        try AppSource.read().declaration(named: name)
    }

    func testFindCommandsAreBoundAndReachTheController() throws {
        let menuBuilder = try block("ArkTraceMainMenuBuilder")
        let delegate = try block("ArkTraceApplicationDelegate")

        XCTAssertTrue(
            menuBuilder.contains(#"String(localized: "Filter Processes")"#)
                && menuBuilder.contains(#"keyEquivalent: "f""#)
                && menuBuilder.contains("filterProcessesItem.keyEquivalentModifierMask = [.command]"),
            "⌘F, unmodified, must invoke Filter Processes"
        )
        XCTAssertTrue(
            delegate.contains("bootstrap.controller?.focusProcessFilter()"),
            "Filter Processes must reach controller.focusProcessFilter()"
        )
        XCTAssertTrue(
            menuBuilder.contains(#"String(localized: "Search Trace")"#)
                && menuBuilder.contains(#"keyEquivalent: "F""#)
                && menuBuilder.contains("searchTraceItem.keyEquivalentModifierMask = [.command, .shift]"),
            "⇧⌘F must invoke Search Trace"
        )
        XCTAssertTrue(
            delegate.contains("bootstrap.controller?.focusTraceSearch()"),
            "Search Trace must reach controller.focusTraceSearch()"
        )
    }

    func testPaneToggleCommandsAreBoundInViewMenu() throws {
        let menuBuilder = try block("ArkTraceMainMenuBuilder")
        XCTAssertTrue(
            menuBuilder.contains("#selector(MainWindowController.toggleSidebarPane(_:))")
                && menuBuilder.contains("toggleSidebarItem.keyEquivalentModifierMask = [.command]"),
            "View menu must bind ⌘0 to toggle the sidebar"
        )
        XCTAssertTrue(
            menuBuilder.contains("#selector(MainWindowController.toggleInspectorPane(_:))")
                && menuBuilder.contains("toggleInspectorItem.keyEquivalentModifierMask = [.command, .option]"),
            "View menu must bind ⌥⌘0 to toggle the inspector"
        )
    }

    /// Both search fields are native AppKit `NSSearchField` controls that take
    /// keyboard focus deterministically via `window.makeFirstResponder(...)`.
    func testBothSearchFieldsAreFocusableFromTheMenu() throws {
        let sidebar = try block("TraceSidebarOutlineViewController")
        XCTAssertTrue(
            sidebar.contains("self.controller.processFilterFocusRequestID"),
            "sidebar process filter must observe processFilterFocusRequestID"
        )
        XCTAssertTrue(
            sidebar.contains("window.makeFirstResponder(self.filterSearchField)"),
            "⌘F must focus the sidebar's AppKit search field directly"
        )

        let toolbarSearch = try block("TraceSearchToolbarControl")
        XCTAssertTrue(
            toolbarSearch.contains("self.controller.searchFocusRequestID"),
            "toolbar trace search must observe searchFocusRequestID"
        )
        XCTAssertTrue(
            toolbarSearch.contains("window.makeFirstResponder(self.searchField)"),
            "⇧⌘F must focus the toolbar's AppKit search field directly"
        )
    }

    func testFocusedFieldsDrawNoRing() throws {
        let sidebar = try block("TraceSidebarOutlineViewController")
        let toolbarSearch = try block("TraceSearchToolbarControl")
        XCTAssertTrue(
            sidebar.contains("filterSearchField.focusRingType = .none"),
            "sidebar filter field must indicate focus by caret, not an outer ring"
        )
        XCTAssertTrue(
            toolbarSearch.contains("searchField.focusRingType = .none"),
            "toolbar search field must indicate focus by caret, not an outer ring"
        )
    }

    func testEdgeToEdgeNativeSplitsAndTimelineHosting() throws {
        let source = try source()
        XCTAssertFalse(
            source.contains("canvasGutter"),
            "edge-to-edge NSSplitViewController replaces the former 10pt canvasGutter workaround"
        )
        let mainSplit = try block("MainSplitViewController")
        XCTAssertTrue(mainSplit.contains("splitView.dividerStyle = .thin"))

        let stage = try block("TraceTimelineStageViewController")
        XCTAssertTrue(
            stage.contains("scrollView.documentView = timelineView"),
            "TimelineNSView must be hosted directly in a native AppKit NSScrollView"
        )
        XCTAssertTrue(
            stage.contains("NSPopover()")
                && stage.contains("popover.show(relativeTo: anchorRect, of: timelineView"),
            "flag tag editing must use a native NSPopover anchored to TimelineNSView"
        )
    }

    func testCaptureIsReachableFromMenuToolbarAndEmptyState() throws {
        let source = try source()
        XCTAssertTrue(
            source.contains("final class CaptureWindowController: NSWindowController"),
            "capture needs a dedicated window so the current trace remains inspectable"
        )
        XCTAssertTrue(
            source.contains(#"String(localized: "Capture Trace…")"#)
                && source.contains(#"keyEquivalent: "n""#),
            "File → Capture Trace… must have the native ⌘N command"
        )
        XCTAssertTrue(
            source.contains(#"symbol: "record.circle""#),
            "the main toolbar must expose capture"
        )
        XCTAssertTrue(
            source.contains(#"Button("Capture Trace…", action: openCapture)"#),
            "the no-document state must offer capture without requiring the menu"
        )
    }

    func testCaptureDurationUsesNativeEntryUnitAndQuickControls() throws {
        let source = try source()
        XCTAssertTrue(
            source.contains(#"TextField("#)
                && source.contains(#"value: $capture.durationInputValue"#),
            "capture duration must be directly editable"
        )
        XCTAssertTrue(
            source.contains(#"Picker("#)
                && source.contains("\"Duration unit\"")
                && source.contains(#".pickerStyle(.segmented)"#),
            "seconds and minutes must use a native segmented picker"
        )
        XCTAssertTrue(
            source.contains(#"ForEach(capture.durationUnit.quickValues"#)
                && source.contains(#".toggleStyle(.button)"#),
            "the selected unit must expose native quick-duration toggles"
        )
    }

    func testCaptureShowsTheResolvedHDCVersionBesideItsName() throws {
        let source = try source()
        XCTAssertTrue(
            source.contains(#"Text(verbatim: hdcDisplayName(url))"#)
                && source.contains(#"return "\(url.lastPathComponent) v\(version)""#),
            "the selected HDC name must include its asynchronously resolved version"
        )
    }

    func testCaptureDevicePickerShowsTwoLineMetadataAndFullAccessibleID() throws {
        let source = try source()
        XCTAssertTrue(
            source.contains(#"Text(verbatim: deviceDisplayName(device))"#)
                && source.contains(#"Text(verbatim: deviceDetail(device))"#)
                && source.contains(#"if let device = selectedDevice"#)
                && source.contains(#"VStack(alignment: .leading, spacing: 1)"#),
            "each device option must show its name above version, shortened ID and transport"
        )
        XCTAssertTrue(
            source.contains(#".accessibilityLabel(deviceAccessibilityLabel(device))"#)
                && source.contains(#"components.append("Device \(device.id)")"#),
            "the picker must preserve the complete device ID for assistive technologies"
        )
    }

    func testCaptureSavePanelLetsTheContentTypeAppendHTraceOnce() throws {
        let source = try source()
        XCTAssertTrue(
            source.contains(#"panel.nameFieldStringValue = defaultCaptureBaseName()"#)
                && source.contains(#"return "ArkTrace_\(formatter.string(from: Date()))""#),
            "the suggested base name must not duplicate NSSavePanel's .htrace extension"
        )
    }
}
