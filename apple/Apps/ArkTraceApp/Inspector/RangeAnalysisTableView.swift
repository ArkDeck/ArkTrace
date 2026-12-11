import AppKit
import ArkTraceAnalysis
import ArkTraceCore
import SwiftUI

/// Instruments-grade native AppKit `NSTableView` backing Range Analysis tabs:
/// resizable & sortable columns, tabular numerals, inline proportion bars,
/// right-click copy, and row activation to jump straight to a slice on the
/// timeline.
struct RangeAnalysisTableView: NSViewRepresentable {
    struct ColumnSpec: Equatable {
        let id: String
        let title: String
        let width: CGFloat
        let minWidth: CGFloat
        let maxWidth: CGFloat
        let alignment: NSTextAlignment
        let isSortable: Bool
    }

    enum CellContent: Equatable {
        case text(String, bold: Bool = false, monospaced: Bool = false, color: WorkbenchTone? = nil)
        case stateBadge(label: String, color: NSColor)
        case metricBar(text: String, fraction: Double, tone: WorkbenchTone = .accent)
    }

    struct RowModel: Equatable {
        let id: String
        let cells: [String: CellContent]
        let copyText: String
        let accessibilityLabel: String
        let accessibilityValue: String
        let tooltip: String?
    }

    let tableIdentifier: String
    let columns: [ColumnSpec]
    let rows: [RowModel]
    let sortColumnID: String?
    let sortAscending: Bool
    let onSortChange: @MainActor (String, Bool) -> Void
    let onRowActivate: (@MainActor (String) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(onSortChange: onSortChange, onRowActivate: onRowActivate)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .controlBackgroundColor

        let tableView = NSTableView()
        tableView.style = .plain
        tableView.rowHeight = WorkbenchMetrics.tableRowHeight
        tableView.intercellSpacing = NSSize(width: 8, height: 1)
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsColumnResizing = true
        tableView.allowsColumnReordering = false
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.gridStyleMask = []
        tableView.dataSource = context.coordinator
        tableView.delegate = context.coordinator
        tableView.target = context.coordinator
        tableView.action = #selector(Coordinator.handleSingleClick(_:))
        tableView.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
        tableView.setAccessibilityIdentifier(tableIdentifier)

        let menu = NSMenu()
        menu.delegate = context.coordinator
        tableView.menu = menu

        context.coordinator.tableView = tableView
        context.coordinator.configureColumns(columns, sortColumnID: sortColumnID, ascending: sortAscending)
        context.coordinator.updateRows(rows)

        scrollView.documentView = tableView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.onSortChange = onSortChange
        context.coordinator.onRowActivate = onRowActivate
        context.coordinator.tableView?.setAccessibilityIdentifier(tableIdentifier)
        context.coordinator.configureColumns(columns, sortColumnID: sortColumnID, ascending: sortAscending)
        context.coordinator.updateRows(rows)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        weak var tableView: NSTableView?
        var onSortChange: @MainActor (String, Bool) -> Void
        var onRowActivate: (@MainActor (String) -> Void)?

        private var columns: [ColumnSpec] = []
        private var rows: [RowModel] = []
        private var sortColumnID: String?
        private var sortAscending = false
        private var contextRowIndex: Int?
        private var isSyncingSortDescriptors = false

        init(
            onSortChange: @escaping @MainActor (String, Bool) -> Void,
            onRowActivate: (@MainActor (String) -> Void)?
        ) {
            self.onSortChange = onSortChange
            self.onRowActivate = onRowActivate
        }

        func configureColumns(_ nextColumns: [ColumnSpec], sortColumnID: String?, ascending: Bool) {
            guard let tableView else { return }
            let columnIDsChanged =
                columns.map(\.id) != nextColumns.map(\.id)
                || columns.map(\.title) != nextColumns.map(\.title)
            if columnIDsChanged {
                self.columns = nextColumns
                for existing in tableView.tableColumns {
                    tableView.removeTableColumn(existing)
                }
                for spec in nextColumns {
                    let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(spec.id))
                    col.title = spec.title
                    col.width = spec.width
                    col.minWidth = spec.minWidth
                    col.maxWidth = spec.maxWidth
                    col.resizingMask = [.userResizingMask, .autoresizingMask]
                    col.headerCell.alignment = spec.alignment
                    if spec.isSortable {
                        col.sortDescriptorPrototype = NSSortDescriptor(key: spec.id, ascending: false)
                    }
                    tableView.addTableColumn(col)
                }
            }

            if self.sortColumnID != sortColumnID || self.sortAscending != ascending || columnIDsChanged {
                self.sortColumnID = sortColumnID
                self.sortAscending = ascending
                isSyncingSortDescriptors = true
                if let sortColumnID {
                    tableView.sortDescriptors = [NSSortDescriptor(key: sortColumnID, ascending: ascending)]
                } else {
                    tableView.sortDescriptors = []
                }
                isSyncingSortDescriptors = false
            }
        }

        func updateRows(_ nextRows: [RowModel]) {
            guard rows != nextRows else { return }
            rows = nextRows
            tableView?.reloadData()
        }

        // MARK: - NSTableViewDataSource

        func numberOfRows(in tableView: NSTableView) -> Int {
            rows.count
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !isSyncingSortDescriptors,
                let primary = tableView.sortDescriptors.first,
                let key = primary.key
            else { return }
            sortColumnID = key
            sortAscending = primary.ascending
            onSortChange(key, primary.ascending)
        }

        // MARK: - NSTableViewDelegate

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let colID = tableColumn?.identifier.rawValue,
                row >= 0, row < rows.count
            else { return nil }
            let rowModel = rows[row]
            let content = rowModel.cells[colID] ?? .text("")
            let alignment = columns.first(where: { $0.id == colID })?.alignment ?? .left

            let reuseID = NSUserInterfaceItemIdentifier("RangeCell.\(colID)")
            let cell =
                (tableView.makeView(withIdentifier: reuseID, owner: self) as? RangeAnalysisTableCellView)
                ?? RangeAnalysisTableCellView(identifier: reuseID)
            cell.configure(
                content: content,
                alignment: alignment,
                tooltip: rowModel.tooltip,
                accessibilityLabel: rowModel.accessibilityLabel,
                accessibilityValue: rowModel.accessibilityValue
            )
            return cell
        }

        @objc func handleSingleClick(_ sender: NSTableView) {
            guard let onRowActivate else { return }
            let clicked = sender.clickedRow
            guard clicked >= 0, clicked < rows.count else { return }
            onRowActivate(rows[clicked].id)
        }

        @objc func handleDoubleClick(_ sender: NSTableView) {
            guard let onRowActivate else { return }
            let clicked = sender.clickedRow
            guard clicked >= 0, clicked < rows.count else { return }
            onRowActivate(rows[clicked].id)
        }

        // MARK: - Context Menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            contextRowIndex = nil
            guard let tableView else { return }
            let row = tableView.clickedRow
            guard row >= 0, row < rows.count else { return }
            contextRowIndex = row

            if onRowActivate != nil {
                let revealItem = NSMenuItem(
                    title: String(localized: "Reveal on Timeline"),
                    action: #selector(revealContextRow),
                    keyEquivalent: ""
                )
                revealItem.target = self
                revealItem.image = NSImage(systemSymbolName: "scope", accessibilityDescription: nil)
                menu.addItem(revealItem)
            }

            let copyItem = NSMenuItem(
                title: String(localized: "Copy Row"),
                action: #selector(copyContextRow),
                keyEquivalent: ""
            )
            copyItem.target = self
            copyItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            menu.addItem(copyItem)
        }

        @objc private func revealContextRow() {
            guard let row = contextRowIndex, row >= 0, row < rows.count else { return }
            onRowActivate?(rows[row].id)
        }

        @objc private func copyContextRow() {
            guard let row = contextRowIndex, row >= 0, row < rows.count else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(rows[row].copyText, forType: .string)
        }
    }
}

// MARK: - Native Table Cell with Inline Proportion Bar & State Swatch

@MainActor
private final class RangeAnalysisTableCellView: NSTableCellView {
    private let dotView = NSView()
    private let barTrack = NSView()
    private let barFill = NSView()
    private let label = NSTextField(labelWithString: "")

    private var dotWidthConstraint: NSLayoutConstraint?
    private var barWidthConstraint: NSLayoutConstraint?
    private var barFillWidthConstraint: NSLayoutConstraint?
    private var currentFraction: Double = 0
    private var currentBarTone: WorkbenchTone = .accent
    private var currentDotColor: NSColor?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3.5
        dotView.isHidden = true

        barTrack.translatesAutoresizingMaskIntoConstraints = false
        barTrack.wantsLayer = true
        barTrack.layer?.cornerRadius = 2.5
        barTrack.isHidden = true

        barFill.translatesAutoresizingMaskIntoConstraints = false
        barFill.wantsLayer = true
        barFill.layer?.cornerRadius = 2.5
        barTrack.addSubview(barFill)

        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(dotView)
        addSubview(barTrack)
        addSubview(label)
        unsafe self.textField = label

        let dotW = dotView.widthAnchor.constraint(equalToConstant: 0)
        dotWidthConstraint = dotW
        let barW = barTrack.widthAnchor.constraint(equalToConstant: 0)
        barWidthConstraint = barW
        let fillW = barFill.widthAnchor.constraint(equalToConstant: 0)
        barFillWidthConstraint = fillW

        NSLayoutConstraint.activate([
            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotW,
            dotView.heightAnchor.constraint(equalToConstant: 7),

            barTrack.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 4),
            barTrack.centerYAnchor.constraint(equalTo: centerYAnchor),
            barW,
            barTrack.heightAnchor.constraint(equalToConstant: 5),

            barFill.leadingAnchor.constraint(equalTo: barTrack.leadingAnchor),
            barFill.topAnchor.constraint(equalTo: barTrack.topAnchor),
            barFill.bottomAnchor.constraint(equalTo: barTrack.bottomAnchor),
            fillW,

            label.leadingAnchor.constraint(equalTo: barTrack.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func configure(
        content: RangeAnalysisTableView.CellContent,
        alignment: NSTextAlignment,
        tooltip: String?,
        accessibilityLabel: String,
        accessibilityValue: String
    ) {
        self.toolTip = tooltip
        label.alignment = alignment
        setAccessibilityLabel(accessibilityLabel)
        setAccessibilityValue(accessibilityValue)

        switch content {
        case .text(let value, let bold, let monospaced, let tone):
            dotView.isHidden = true
            dotWidthConstraint?.constant = 0
            barTrack.isHidden = true
            barWidthConstraint?.constant = 0
            barFillWidthConstraint?.constant = 0
            currentDotColor = nil

            if monospaced {
                label.font = .monospacedDigitSystemFont(ofSize: 11, weight: bold ? .medium : .regular)
            } else {
                label.font = .systemFont(ofSize: 11.5, weight: bold ? .medium : .regular)
            }
            label.textColor = tone?.nsColor ?? .labelColor
            label.stringValue = value

        case .stateBadge(let stateText, let color):
            dotView.isHidden = false
            dotWidthConstraint?.constant = 7
            barTrack.isHidden = true
            barWidthConstraint?.constant = 0
            barFillWidthConstraint?.constant = 0
            currentDotColor = color

            label.font = .systemFont(ofSize: 11.5, weight: .medium)
            label.textColor = .labelColor
            label.stringValue = stateText

        case .metricBar(let text, let fraction, let tone):
            dotView.isHidden = true
            dotWidthConstraint?.constant = 0
            barTrack.isHidden = false
            let barTotalWidth: CGFloat = 42
            barWidthConstraint?.constant = barTotalWidth
            currentFraction = min(max(0, fraction), 1)
            barFillWidthConstraint?.constant = max(
                currentFraction > 0 ? 2 : 0, barTotalWidth * CGFloat(currentFraction))
            currentBarTone = tone
            currentDotColor = nil

            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .labelColor
            label.stringValue = text
        }

        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if let dotColor = currentDotColor {
                dotView.layer?.backgroundColor = dotColor.cgColor
            }
            barTrack.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.35).cgColor
            barFill.layer?.backgroundColor = currentBarTone.nsColor.cgColor
        }
    }
}
