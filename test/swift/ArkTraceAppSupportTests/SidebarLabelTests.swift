import AppKit
import Foundation
import XCTest

/// Source-level and AppKit layout guard for the sidebar's lane and process-group
/// titles.
///
/// A lane is titled `processName · threadName`, and what tells two lanes apart
/// lives at the END of that string: dozens of lanes under one process share the
/// prefix, and the kernel has already cut the thread name to 15 characters. Tail
/// ellipsis removes exactly the identifying suffix (`kworker/2:2 · kwor…`).
/// In the native `NSOutlineView` sidebar, both group and lane cells MUST wrap
/// across multiple lines with automatic dynamic row height and zero truncation.
final class SidebarLabelTests: XCTestCase {
    private func assertCellWrapsWithoutTruncation(
        in declarationName: String,
        expectedAssignment: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let text = try AppSource.read().declaration(named: declarationName)
        XCTAssertTrue(
            text.contains(expectedAssignment),
            "\(declarationName) must assign \(expectedAssignment)",
            file: file,
            line: line
        )
        XCTAssertTrue(
            text.contains("NSTextField(wrappingLabelWithString:"),
            "\(declarationName) must use a wrapping NSTextField",
            file: file,
            line: line
        )
        XCTAssertTrue(
            text.contains("titleLabel.maximumNumberOfLines = 0"),
            "\(declarationName) must allow unlimited lines so long thread names never truncate",
            file: file,
            line: line
        )
        XCTAssertTrue(
            text.contains("titleLabel.lineBreakMode = .byWordWrapping"),
            "\(declarationName) must wrap by words instead of tail-truncating",
            file: file,
            line: line
        )
        XCTAssertTrue(
            text.contains("titleLabel.usesSingleLineMode = false")
                && text.contains("titleLabel.cell?.wraps = true")
                && text.contains("titleLabel.cell?.truncatesLastVisibleLine = false"),
            "\(declarationName) must disable single-line mode and last-line truncation",
            file: file,
            line: line
        )
        for forbidden in [".byTruncatingTail", ".byTruncatingMiddle", ".byTruncatingHead"] {
            XCTAssertFalse(
                text.contains(forbidden),
                "\(declarationName) must never truncate with \(forbidden)",
                file: file,
                line: line
            )
        }
    }

    /// The lane row: `processName · threadName`.
    func testLaneTitleWrapsWithoutTruncation() throws {
        try assertCellWrapsWithoutTruncation(
            in: "SidebarTrackItemCellView",
            expectedAssignment: "titleLabel.stringValue = track.title"
        )
    }

    /// The process group header: `processName [pid]`.
    func testProcessGroupTitleWrapsWithoutTruncation() throws {
        try assertCellWrapsWithoutTruncation(
            in: "SidebarTrackGroupCellView",
            expectedAssignment: "titleLabel.stringValue = group.title"
        )
    }

    /// Automatic row height and resize reflow keep multi-line cells visible.
    func testOutlineViewComputesDynamicRowHeights() throws {
        let controller = try AppSource.read().declaration(named: "TraceSidebarOutlineViewController")
        XCTAssertTrue(
            controller.contains("outlineView.usesAutomaticRowHeights = true"),
            "NSOutlineView must enable automatic row heights for multi-line cells"
        )
        XCTAssertTrue(
            controller.contains("outlineView.noteHeightOfRows(withIndexesChanged:"),
            "sidebar resize must reflow multi-line row heights"
        )
    }

    /// Runtime AppKit check confirming that the configured wrapping NSTextField
    /// expands vertically rather than clipping a long `process · thread` name.
    @MainActor
    func testWrappingNSTextFieldExpandsHeightForLongLaneName() {
        let field = NSTextField(wrappingLabelWithString: "com.example.render_service · kworker/u16:7-events_highpri")
        field.font = .systemFont(ofSize: 11.5)
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 0
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.truncatesLastVisibleLine = false
        field.preferredMaxLayoutWidth = 140

        let singleLine = NSTextField(labelWithString: "short")
        singleLine.font = .systemFont(ofSize: 11.5)

        XCTAssertGreaterThan(
            field.fittingSize.height,
            singleLine.fittingSize.height * 1.5,
            "a long process · thread label must wrap onto multiple lines at sidebar width"
        )
    }
}
