import Foundation
import XCTest

/// Source-level guard for the app's Observation boundaries across the native
/// AppKit + SwiftUI hybrid workbench.
///
/// Both SwiftUI views and AppKit `MainActorObservation` closures invalidate on
/// every `controller.` property read inside their scope. These tests inspect
/// declarations in `apple/Apps/ArkTraceApp` and fail if high-frequency state
/// creeps back into a controller or view that must remain isolated from
/// viewport, hover, search, or cache-inventory churn.
final class ObservationBoundaryTests: XCTestCase {
    private func block(_ name: String) throws -> String {
        try AppSource.read().declaration(named: name)
    }

    private func assertNoRead(
        of properties: [String],
        in declarationName: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let text = try block(declarationName)
        for property in properties {
            XCTAssertFalse(
                text.contains("controller.\(property)"),
                "\(declarationName) must not read controller.\(property); that read widens its invalidation set",
                file: file,
                line: line
            )
        }
    }

    func testHybridWorkbenchDeclarationsExist() throws {
        for name in [
            "MainWindowController",
            "MainSplitViewController",
            "TraceDetailSplitViewController",
            "DocumentStatusCapsuleControl",
            "TraceSidebarOutlineViewController",
            "TraceTimelineStageViewController",
            "TraceInspectorPane",
            "TraceErrorBannerOverlay",
            "TraceAnnouncementBridge",
            "TraceSearchToolbarControl",
            "SettingsRootView",
            "TraceCacheSettingsView",
        ] {
            _ = try block(name)
        }
    }

    /// The outer and inner split skeletons must read no high-frequency
    /// controller state: layout structure stays completely immune to per-frame
    /// viewport, hover, search, or cache-inventory updates.
    func testSplitSkeletonsReadNoHighFrequencyState() throws {
        let forbidden = [
            "snapshot", "phase", "selectedEvent", "selectedRange", "hoveredEvent",
            "searchResults", "searchFieldText", "isSearching", "rangeAnalysis", "rangeAnalysisError",
            "errorPresentation", "accessibilityAnnouncement", "cacheInventory",
            "metadata", "recentDocuments", "trackGroups", "timelineFocusRequestID",
            "canBackupViewState", "isBackingUpViewState", "viewStateBackup", "viewStateBackupError",
        ]
        try assertNoRead(of: forbidden, in: "MainSplitViewController")
        try assertNoRead(of: forbidden, in: "TraceDetailSplitViewController")
    }

    /// The main window shell isolates high-frequency toolbar updates inside
    /// dedicated per-control owners rather than reading them on the window
    /// controller itself.
    func testMainWindowShellIsolatesHighFrequencyReads() throws {
        try assertNoRead(
            of: [
                "selectedEvent", "hoveredEvent", "searchResults", "searchFieldText",
                "isSearching", "rangeAnalysis", "rangeAnalysisError", "errorPresentation",
                "accessibilityAnnouncement", "cacheInventory", "metadata", "recentDocuments",
                "trackGroups", "timelineFocusRequestID", "canBackupViewState",
                "isBackingUpViewState", "viewStateBackup", "viewStateBackupError",
            ],
            in: "MainWindowController"
        )
    }

    /// Viewport/snapshot and selection updates must never trigger a sidebar
    /// `NSOutlineView` reload.
    func testSidebarIgnoresViewportAndSelectionState() throws {
        try assertNoRead(
            of: [
                "snapshot", "phase", "selectedEvent", "selectedRange", "hoveredEvent",
                "rangeAnalysis", "rangeAnalysisError", "cacheInventory", "errorPresentation",
                "metadata", "timelineFocusRequestID",
            ],
            in: "TraceSidebarOutlineViewController"
        )
    }

    /// Search keystrokes, recent documents, and cache inventory must never
    /// invalidate the native timeline stage.
    func testTimelineStageIgnoresSearchAndInventoryState() throws {
        try assertNoRead(
            of: [
                "searchResults", "searchFieldText", "isSearching",
                "cacheInventory", "recentDocuments", "cacheMaintenanceReport",
            ],
            in: "TraceTimelineStageViewController"
        )
    }

    /// The toolbar status capsule observes coarse document lifecycle state only,
    /// never per-frame snapshots, hover samples, or range analyses.
    func testStatusCapsuleIgnoresViewportHoverAndRangeState() throws {
        try assertNoRead(
            of: [
                "snapshot", "selectedEvent", "selectedRange", "hoveredEvent",
                "rangeAnalysis", "rangeAnalysisError", "searchResults", "searchFieldText",
                "cacheInventory", "timelineFocusRequestID",
            ],
            in: "DocumentStatusCapsuleControl"
        )
    }

    /// Cache inventory updates must stay inside Settings.
    func testCacheInventoryIsReadOnlyInSettings() throws {
        for viewer in [
            "MainWindowController", "MainSplitViewController", "TraceDetailSplitViewController",
            "DocumentStatusCapsuleControl", "TraceSidebarOutlineViewController",
            "TraceTimelineStageViewController", "TraceInspectorPane", "TraceErrorBannerOverlay",
        ] {
            try assertNoRead(of: ["cacheInventory"], in: viewer)
        }
        let settings = try block("TraceCacheSettingsView")
        XCTAssertTrue(
            settings.contains("controller.cacheInventory"),
            "the Settings cache tab is the one place inventory is displayed"
        )
    }

    /// Error and accessibility state have dedicated single-purpose boundaries.
    func testErrorAndAccessibilityHaveDedicatedBoundaries() throws {
        let banner = try block("TraceErrorBannerOverlay")
        XCTAssertTrue(banner.contains("controller.errorPresentation"))
        try assertNoRead(
            of: ["snapshot", "searchResults", "trackGroups", "cacheInventory"],
            in: "TraceErrorBannerOverlay"
        )

        let bridge = try block("TraceAnnouncementBridge")
        XCTAssertTrue(bridge.contains("controller.accessibilityAnnouncement"))
        try assertNoRead(
            of: ["snapshot", "searchResults", "errorPresentation"],
            in: "TraceAnnouncementBridge"
        )
    }

    /// Inspector reads selection/metadata facts only — never the search machinery.
    func testInspectorPaneIgnoresSearchState() throws {
        try assertNoRead(
            of: ["searchResults", "searchFieldText", "isSearching", "recentDocuments"],
            in: "TraceInspectorPane"
        )
    }
}
