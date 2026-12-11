import AppKit
import ArkTraceAppSupport
import ArkTraceCore
import ArkTraceRendering
import Foundation

private extension NSPasteboard.PasteboardType {
    static let pinnedTrackIndex = NSPasteboard.PasteboardType("com.arktrace.sidebar.pinnedTrackIndex")
}

/// Native AppKit Source List sidebar (`NSVisualEffectView(.sidebar)` +
/// `NSOutlineView(.sourceList)` + compact `NSSearchField` process filter).
///
/// Observation boundary: observes only `recentDocuments`, search state
/// (`searchFieldText`, `isSearching`, `searchResults`, `searchSelectionIndex`),
/// track catalog (`trackGroups`, `processFilterText`, `favoriteTrackIDs`), and
/// `processFilterFocusRequestID`. Never reads `snapshot`, `phase`, selection,
/// hover, range analysis, cache inventory, error presentation, metadata, or
/// `timelineFocusRequestID`, keeping viewport churn completely off the sidebar.
@MainActor
final class TraceSidebarOutlineViewController: NSViewController,
    NSOutlineViewDataSource,
    NSOutlineViewDelegate,
    NSSearchFieldDelegate,
    NSMenuDelegate
{
    private let controller: TraceDocumentController
    private var observations: [MainActorObservation] = []

    var onRequestExpandSidebar: (() -> Void)?
    var onReturnFocusToTimeline: (() -> Void)?

    // Chrome views
    private let visualEffectView = NSVisualEffectView()
    private let filterContainerView = NSView()
    private let filterSearchField = NSSearchField()
    private let filterCountLabel = NSTextField(labelWithString: "")
    private let filterSeparator = NSBox()
    private var filterHeightConstraint: NSLayoutConstraint?

    private let scrollView = NSScrollView()
    private let outlineView = TraceSidebarOutlineView()
    private let contextMenu = NSMenu()
    private var contextMenuRecentDocument: TraceRecentDocument?

    // Stable outline graph (pointer identity preserves disclosure state across reloads).
    private var rootNodes: [SidebarNode] = []
    private var nodeCache: [String: SidebarNode] = [:]
    private var childrenByNodeID: [String: [SidebarNode]] = [:]
    private var lastFilterFocusRequestID: UInt64 = 0
    private var isSyncingFromModel = false
    private var lastOutlineWidth: CGFloat = 0

    init(controller: TraceDocumentController) {
        self.controller = controller
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        for observation in observations {
            observation.cancel()
        }
    }

    override func loadView() {
        visualEffectView.material = .sidebar
        visualEffectView.blendingMode = .behindWindow
        visualEffectView.state = .followsWindowActiveState
        visualEffectView.translatesAutoresizingMaskIntoConstraints = false

        configureFilterBar()
        configureOutlineView()

        visualEffectView.addSubview(filterContainerView)
        visualEffectView.addSubview(filterSeparator)
        visualEffectView.addSubview(scrollView)

        let filterHeight = filterContainerView.heightAnchor.constraint(equalToConstant: 0)
        filterHeight.isActive = true
        filterHeightConstraint = filterHeight

        NSLayoutConstraint.activate([
            filterContainerView.topAnchor.constraint(equalTo: visualEffectView.safeAreaLayoutGuide.topAnchor),
            filterContainerView.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor),
            filterContainerView.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor),

            filterSeparator.topAnchor.constraint(equalTo: filterContainerView.bottomAnchor),
            filterSeparator.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor),
            filterSeparator.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor),
            filterSeparator.heightAnchor.constraint(equalToConstant: 1),

            scrollView.topAnchor.constraint(equalTo: filterSeparator.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: visualEffectView.bottomAnchor),
        ])

        self.view = visualEffectView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        installObservers()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let width = scrollView.contentView.bounds.width
        if width > 40, abs(width - lastOutlineWidth) >= 2 {
            lastOutlineWidth = width
            let rowCount = outlineView.numberOfRows
            if rowCount > 0 {
                outlineView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rowCount))
            }
        }
    }

    // MARK: - Configuration

    private func configureFilterBar() {
        filterContainerView.translatesAutoresizingMaskIntoConstraints = false
        filterContainerView.isHidden = true

        let placeholder = String(localized: "Filter by process name or PID")
        filterSearchField.translatesAutoresizingMaskIntoConstraints = false
        filterSearchField.controlSize = .small
        filterSearchField.font = .systemFont(ofSize: 11.5)
        filterSearchField.placeholderString = placeholder
        filterSearchField.focusRingType = .none
        filterSearchField.sendsSearchStringImmediately = true
        filterSearchField.sendsWholeSearchString = false
        filterSearchField.delegate = self
        filterSearchField.target = self
        filterSearchField.action = #selector(filterFieldAction(_:))
        filterSearchField.setAccessibilityLabel(String(localized: "Filter processes by name or PID"))
        filterSearchField.setAccessibilityIdentifier("arktrace.sidebar.processFilter")

        filterCountLabel.translatesAutoresizingMaskIntoConstraints = false
        filterCountLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        filterCountLabel.textColor = .secondaryLabelColor
        filterCountLabel.alignment = .right
        filterCountLabel.isHidden = true
        filterCountLabel.setContentHuggingPriority(.required, for: .horizontal)
        filterCountLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView(views: [filterSearchField, filterCountLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        filterContainerView.addSubview(stack)

        filterSeparator.translatesAutoresizingMaskIntoConstraints = false
        filterSeparator.boxType = .separator
        filterSeparator.isHidden = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: filterContainerView.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: filterContainerView.trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: filterContainerView.centerYAnchor),
            filterSearchField.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
        ])
    }

    private func configureOutlineView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SidebarColumn"))
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        unsafe outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.style = .sourceList
        outlineView.floatsGroupRows = false
        outlineView.indentationPerLevel = 12
        outlineView.intercellSpacing = NSSize(width: 0, height: 1)
        outlineView.usesAutomaticRowHeights = true
        outlineView.allowsEmptySelection = true
        outlineView.allowsMultipleSelection = false
        outlineView.autoresizesOutlineColumn = true
        outlineView.backgroundColor = .clear
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.registerForDraggedTypes([.pinnedTrackIndex])
        outlineView.setDraggingSourceOperationMask(.move, forLocal: true)
        outlineView.setAccessibilityIdentifier("arktrace.sidebar.outline")
        outlineView.setAccessibilityLabel(String(localized: "Tracks and Sessions"))

        outlineView.onStepSearchResult = { [weak self] delta in
            self?.stepSearchResultFromKeyboard(delta) ?? false
        }
        outlineView.onActivateSearchResult = { [weak self] in
            self?.activateSearchResultFromKeyboard() ?? false
        }

        contextMenu.delegate = self
        outlineView.menu = contextMenu

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = outlineView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
    }

    // MARK: - Isolated Observations

    private func installObservers() {
        // 1. Structure observer: recent documents, search results, track catalog, filter text, favorites.
        observations.append(
            MainActorObservation { [weak self] in
                self?.syncOutlineFromController()
            })

        // 2. Search cursor highlight observer (keeps keyboard stepping light).
        observations.append(
            MainActorObservation { [weak self] in
                guard let self else { return }
                let selectedIndex = self.controller.searchSelectionIndex
                self.syncSearchSelectionHighlight(selectedIndex)
            })

        // 3. Dedicated ⌘F focus observer.
        observations.append(
            MainActorObservation { [weak self] in
                guard let self else { return }
                let requestID = self.controller.processFilterFocusRequestID
                guard requestID != 0, requestID != self.lastFilterFocusRequestID else { return }
                self.lastFilterFocusRequestID = requestID
                self.onRequestExpandSidebar?()
                DispatchQueue.main.async { [weak self] in
                    guard let self, let window = unsafe self.filterSearchField.window else { return }
                    window.makeFirstResponder(self.filterSearchField)
                }
            })
    }

    // MARK: - Model Synchronization

    private func syncOutlineFromController() {
        guard !isSyncingFromModel else { return }
        isSyncingFromModel = true
        defer { isSyncingFromModel = false }

        let allGroups = controller.trackGroups
        let filteredGroups = controller.filteredTrackGroups()
        let filterText = controller.processFilterText
        let hasTracks = !allGroups.isEmpty

        // Show process filter only when a trace has tracks (AT-APP-003).
        filterContainerView.isHidden = !hasTracks
        filterSeparator.isHidden = !hasTracks
        filterHeightConstraint?.constant = hasTracks ? 34 : 0
        if filterSearchField.stringValue != filterText {
            filterSearchField.stringValue = filterText
        }
        let trimmedFilter = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasTracks && !trimmedFilter.isEmpty {
            filterCountLabel.stringValue = "\(filteredGroups.count)/\(allGroups.count)"
            filterCountLabel.isHidden = false
        } else {
            filterCountLabel.isHidden = true
        }

        // Preserve user-expanded state for track groups & pinned section.
        var expandedIDs = Set<String>()
        for (id, node) in nodeCache where outlineView.isItemExpanded(node) {
            expandedIDs.insert(id)
        }
        let hadPinnedBefore = nodeCache["section.pinned"] != nil

        var nextRoots: [SidebarNode] = []
        var nextChildren: [String: [SidebarNode]] = [:]
        var nextCache: [String: SidebarNode] = [:]

        func reuseNode(id: String, kind: SidebarNode.Kind) -> SidebarNode {
            if let existing = nodeCache[id] {
                existing.kind = kind
                nextCache[id] = existing
                return existing
            }
            let created = SidebarNode(id: id, kind: kind)
            nextCache[id] = created
            return created
        }

        // 1. Recent Documents
        let recents = Array(controller.recentDocuments.prefix(8))
        if !recents.isEmpty {
            let section = reuseNode(
                id: "section.recent",
                kind: .sectionHeader(title: String(localized: "Recent"), count: nil)
            )
            let items = recents.map { doc in
                reuseNode(id: "recent:\(doc.id)", kind: .recentDocument(doc))
            }
            nextRoots.append(section)
            nextChildren[section.id] = items
        }

        // 2. Search Results
        let showSearch = !controller.searchFieldText.isEmpty || controller.isSearching
        if showSearch {
            let results = controller.searchResults
            let count = controller.isSearching ? nil : results.items.count
            let section = reuseNode(
                id: "section.search",
                kind: .sectionHeader(title: String(localized: "Search Results"), count: count)
            )
            var searchChildren: [SidebarNode] = []
            if controller.isSearching {
                searchChildren.append(reuseNode(id: "search.loading", kind: .searchingIndicator))
            } else if results.items.isEmpty {
                searchChildren.append(
                    reuseNode(
                        id: "search.empty",
                        kind: .statusNotice(text: String(localized: "No matches"), symbol: nil)
                    )
                )
            } else {
                for (index, result) in results.items.enumerated() {
                    searchChildren.append(
                        reuseNode(
                            id: "search.item.\(index)",
                            kind: .searchResult(index: index, result: result)
                        )
                    )
                }
                if let position = controller.searchSelectionIndex {
                    let text = "\(position + 1) of \(results.items.count)" + (results.truncated ? "+" : "")
                    searchChildren.append(
                        reuseNode(id: "search.status", kind: .statusNotice(text: text, symbol: nil))
                    )
                } else if results.truncated {
                    searchChildren.append(
                        reuseNode(
                            id: "search.status",
                            kind: .statusNotice(text: String(localized: "More matches exist"), symbol: nil)
                        )
                    )
                }
            }
            nextRoots.append(section)
            nextChildren[section.id] = searchChildren
        }

        // 3. Pinned Tracks
        let favorites = controller.favoriteTracks()
        if !favorites.isEmpty {
            let pinnedNode = reuseNode(
                id: "section.pinned",
                kind: .pinnedGroup(count: favorites.count)
            )
            let pinnedItems = favorites.enumerated().map { idx, track in
                reuseNode(
                    id: "pinned:\(track.id.rawValue)",
                    kind: .track(track: track, isPinnedArea: true, pinnedIndex: idx)
                )
            }
            nextRoots.append(pinnedNode)
            nextChildren[pinnedNode.id] = pinnedItems
        }

        // 4. Track Groups (CPU, CPU Counters, Processes, Unattributed)
        if filteredGroups.isEmpty && hasTracks {
            let noMatch = reuseNode(
                id: "filter.empty",
                kind: .statusNotice(
                    text: String(localized: "No process matches the filter"),
                    symbol: "line.3.horizontal.decrease.circle"
                )
            )
            nextRoots.append(noMatch)
        } else if !filteredGroups.isEmpty {
            let tracksHeader = reuseNode(
                id: "section.tracks",
                kind: .sectionHeader(title: String(localized: "Tracks"), count: filteredGroups.count)
            )
            nextRoots.append(tracksHeader)
            var groupNodes: [SidebarNode] = []
            for group in filteredGroups {
                let groupNode = reuseNode(id: "group:\(group.id)", kind: .trackGroup(group))
                var groupChildren: [SidebarNode] = []
                if !group.capabilityAvailable {
                    groupChildren.append(
                        reuseNode(
                            id: "group.unavailable:\(group.id)",
                            kind: .statusNotice(
                                text: String(localized: "Not available in this trace"),
                                symbol: nil
                            )
                        )
                    )
                } else if group.tracks.isEmpty {
                    groupChildren.append(
                        reuseNode(
                            id: "group.empty:\(group.id)",
                            kind: .statusNotice(
                                text: String(localized: "No matching tracks"),
                                symbol: nil
                            )
                        )
                    )
                } else {
                    for track in group.tracks {
                        groupChildren.append(
                            reuseNode(
                                id: "track:\(group.id):\(track.id.rawValue)",
                                kind: .track(track: track, isPinnedArea: false, pinnedIndex: nil)
                            )
                        )
                    }
                }
                nextChildren[groupNode.id] = groupChildren
                groupNodes.append(groupNode)
            }
            nextChildren[tracksHeader.id] = groupNodes
        }

        // 5. Bounded truncation notice (stated once at the end of the tree).
        if controller.trackListTruncated {
            let truncatedNode = reuseNode(
                id: "tracks.truncated",
                kind: .statusNotice(
                    text: String(
                        localized:
                            "Some lanes are not listed: this trace has more threads or counter series than the list holds"
                    ),
                    symbol: "ellipsis.circle"
                )
            )
            nextRoots.append(truncatedNode)
        }

        rootNodes = nextRoots
        childrenByNodeID = nextChildren
        nodeCache = nextCache

        outlineView.reloadData()

        // Always keep top-level section headers expanded.
        for root in rootNodes {
            switch root.kind {
            case .sectionHeader:
                outlineView.expandItem(root)
            case .pinnedGroup:
                if !hadPinnedBefore || expandedIDs.contains(root.id) {
                    outlineView.expandItem(root)
                }
            default:
                break
            }
        }

        // Restore previously expanded track groups.
        if let tracksHeader = nodeCache["section.tracks"],
            let groupNodes = childrenByNodeID[tracksHeader.id]
        {
            for groupNode in groupNodes where expandedIDs.contains(groupNode.id) {
                outlineView.expandItem(groupNode)
            }
        }

        syncSearchSelectionHighlight(controller.searchSelectionIndex)
    }

    private func syncSearchSelectionHighlight(_ selectedIndex: Int?) {
        guard let selectedIndex,
            let node = nodeCache["search.item.\(selectedIndex)"]
        else { return }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return }
        let wasSyncing = isSyncingFromModel
        isSyncingFromModel = true
        if outlineView.selectedRow != row {
            outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        outlineView.scrollRowToVisible(row)
        isSyncingFromModel = wasSyncing
    }

    // MARK: - Search Keyboard Stepping (AT-APP-009)

    private func stepSearchResultFromKeyboard(_ delta: Int) -> Bool {
        let row = outlineView.selectedRow
        guard row >= 0,
            let node = outlineView.item(atRow: row) as? SidebarNode,
            case .searchResult(let index, _) = node.kind
        else { return false }
        controller.selectSearchResult(at: index)
        return controller.stepSearchResult(by: delta)
    }

    private func activateSearchResultFromKeyboard() -> Bool {
        let row = outlineView.selectedRow
        guard row >= 0,
            let node = outlineView.item(atRow: row) as? SidebarNode,
            case .searchResult(let index, _) = node.kind
        else { return false }
        controller.selectSearchResult(at: index)
        return controller.activateSearchResult()
    }

    // MARK: - Process Filter Field Delegate

    @objc private func filterFieldAction(_ sender: NSSearchField) {
        let next = sender.stringValue
        if controller.processFilterText != next {
            controller.processFilterText = next
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSSearchField, field === filterSearchField else { return }
        controller.processFilterText = field.stringValue
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            controller.announceProcessFilterResults()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            filterSearchField.stringValue = ""
            controller.processFilterText = ""
            onReturnFocusToTimeline?()
            return true
        default:
            return false
        }
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? SidebarNode else { return rootNodes.count }
        return childrenByNodeID[node.id]?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? SidebarNode else { return rootNodes[index] }
        return childrenByNodeID[node.id]![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        switch node.kind {
        case .sectionHeader, .pinnedGroup, .trackGroup:
            return !(childrenByNodeID[node.id]?.isEmpty ?? true)
        default:
            return false
        }
    }

    // MARK: - Pinned Drag & Drop Reordering

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any)
        -> (any NSPasteboardWriting)?
    {
        guard let node = item as? SidebarNode,
            case .track(_, true, let pinnedIndex?) = node.kind
        else { return nil }
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(String(pinnedIndex), forType: .pinnedTrackIndex)
        return pasteboardItem
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        validateDrop info: any NSDraggingInfo,
        proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        guard let targetNode = item as? SidebarNode,
            case .pinnedGroup(let count) = targetNode.kind,
            index >= 0, index <= count,
            info.draggingPasteboard.string(forType: .pinnedTrackIndex) != nil
        else { return [] }
        return .move
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        acceptDrop info: any NSDraggingInfo,
        item: Any?,
        childIndex index: Int
    ) -> Bool {
        guard let targetNode = item as? SidebarNode,
            case .pinnedGroup = targetNode.kind,
            let raw = info.draggingPasteboard.string(forType: .pinnedTrackIndex),
            let sourceIndex = Int(raw),
            index >= 0
        else { return false }
        controller.moveFavorite(from: sourceIndex, to: index)
        return true
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        if case .sectionHeader = node.kind { return true }
        return false
    }

    func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        switch node.kind {
        case .sectionHeader:
            return false
        case .pinnedGroup, .trackGroup:
            return true
        default:
            return false
        }
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        switch node.kind {
        case .recentDocument(let doc):
            return !doc.isMissing
        case .searchResult:
            return true
        default:
            return false
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncingFromModel else { return }
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? SidebarNode else { return }
        switch node.kind {
        case .recentDocument(let document):
            guard !document.isMissing else { return }
            controller.open(document.url)
            outlineView.deselectRow(row)
        case .searchResult(let index, _):
            controller.selectSearchResult(at: index)
            controller.activateSearchResult()
        default:
            break
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isSyncingFromModel,
            NSEvent.modifierFlags.contains(.option),
            let expandedNode = notification.userInfo?["NSObject"] as? SidebarNode,
            case .trackGroup = expandedNode.kind,
            let tracksHeader = nodeCache["section.tracks"],
            let peers = childrenByNodeID[tracksHeader.id]
        else { return }
        isSyncingFromModel = true
        for peer in peers where !outlineView.isItemExpanded(peer) {
            outlineView.expandItem(peer)
        }
        isSyncingFromModel = false
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isSyncingFromModel,
            NSEvent.modifierFlags.contains(.option),
            let collapsedNode = notification.userInfo?["NSObject"] as? SidebarNode,
            case .trackGroup = collapsedNode.kind,
            let tracksHeader = nodeCache["section.tracks"],
            let peers = childrenByNodeID[tracksHeader.id]
        else { return }
        isSyncingFromModel = true
        for peer in peers where outlineView.isItemExpanded(peer) {
            outlineView.collapseItem(peer)
        }
        isSyncingFromModel = false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any)
        -> NSView?
    {
        guard let node = item as? SidebarNode else { return nil }
        switch node.kind {
        case .sectionHeader(let title, let count):
            return makeSectionHeaderCell(title: title, count: count)

        case .pinnedGroup(let count):
            return makePinnedGroupCell(count: count)

        case .recentDocument(let document):
            return makeRecentDocumentCell(document: document)

        case .searchingIndicator:
            return makeSearchingCell()

        case .searchResult(let index, let result):
            return makeSearchResultCell(index: index, result: result)

        case .trackGroup(let group):
            return makeTrackGroupCell(group: group)

        case .track(let track, let isPinnedArea, _):
            return makeTrackCell(track: track, isPinnedArea: isPinnedArea)

        case .statusNotice(let text, let symbol):
            return makeStatusNoticeCell(text: text, symbol: symbol)
        }
    }

    // MARK: - Cell Builders

    private func makeSectionHeaderCell(title: String, count: Int?) -> NSView {
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        unsafe cell.textField = label

        var constraints: [NSLayoutConstraint] = [
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            label.topAnchor.constraint(equalTo: cell.topAnchor, constant: 5),
            label.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -3),
        ]

        if let count {
            let countBadge = NSTextField(labelWithString: "\(count)")
            countBadge.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
            countBadge.textColor = .tertiaryLabelColor
            countBadge.alignment = .right
            countBadge.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(countBadge)
            constraints.append(contentsOf: [
                label.trailingAnchor.constraint(lessThanOrEqualTo: countBadge.leadingAnchor, constant: -6),
                countBadge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                countBadge.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            ])
        } else {
            constraints.append(
                label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6)
            )
        }
        NSLayoutConstraint.activate(constraints)
        return cell
    }

    private func makePinnedGroupCell(count: Int) -> NSView {
        let cell = NSTableCellView()
        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        icon.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: nil)
        icon.contentTintColor = .controlAccentColor

        let label = NSTextField(labelWithString: String(localized: "Pinned"))
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false

        let countBadge = NSTextField(labelWithString: "\(count)")
        countBadge.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        countBadge.textColor = .secondaryLabelColor
        countBadge.alignment = .right
        countBadge.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(icon)
        cell.addSubview(label)
        cell.addSubview(countBadge)
        unsafe cell.imageView = icon
        unsafe cell.textField = label

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),

            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.topAnchor.constraint(equalTo: cell.topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -4),
            label.trailingAnchor.constraint(lessThanOrEqualTo: countBadge.leadingAnchor, constant: -6),

            countBadge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            countBadge.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    private func makeRecentDocumentCell(document: TraceRecentDocument) -> NSView {
        let cell = NSTableCellView()
        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        icon.image = NSImage(
            systemSymbolName: document.isMissing ? "clock.badge.xmark" : "clock",
            accessibilityDescription: nil
        )
        icon.contentTintColor = document.isMissing ? .tertiaryLabelColor : .secondaryLabelColor

        let label = NSTextField(labelWithString: document.url.lastPathComponent)
        label.font = .systemFont(ofSize: 12, weight: .regular)
        label.textColor = document.isMissing ? .tertiaryLabelColor : .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(icon)
        cell.addSubview(label)
        unsafe cell.imageView = icon
        unsafe cell.textField = label

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15),

            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: cell.topAnchor, constant: 5),
            label.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -5),
        ])

        cell.toolTip =
            document.isMissing
            ? "\(String(localized: "Missing")) — \(document.url.path)"
            : document.url.path
        cell.setAccessibilityLabel(
            document.isMissing
                ? "\(document.url.lastPathComponent), \(String(localized: "missing"))"
                : document.url.lastPathComponent
        )
        return cell
    }

    private func makeSearchingCell() -> NSView {
        let cell = NSTableCellView()
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: String(localized: "Searching…"))
        label.font = .systemFont(ofSize: 11.5)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(spinner)
        cell.addSubview(label)
        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            spinner.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: cell.topAnchor, constant: 5),
            label.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -5),
        ])
        return cell
    }

    private func makeSearchResultCell(index: Int, result: TraceSearchResult) -> NSView {
        let cell = NSTableCellView()
        let titleLabel = NSTextField(labelWithString: result.title)
        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [titleLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false

        if let subtitle = result.subtitle {
            let subLabel = NSTextField(labelWithString: subtitle)
            subLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
            subLabel.textColor = .secondaryLabelColor
            subLabel.lineBreakMode = .byTruncatingTail
            subLabel.maximumNumberOfLines = 1
            subLabel.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(subLabel)
        }

        cell.addSubview(stack)
        unsafe cell.textField = titleLabel
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: cell.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -4),
        ])

        cell.setAccessibilityIdentifier("arktrace.sidebar.searchResult.\(index)")
        return cell
    }

    private func makeTrackGroupCell(group: TraceTrackGroup) -> NSView {
        let id = NSUserInterfaceItemIdentifier("TrackGroupCell")
        let cell =
            (outlineView.makeView(withIdentifier: id, owner: self) as? SidebarTrackGroupCellView)
            ?? SidebarTrackGroupCellView(identifier: id)
        cell.configure(
            group: group,
            onReveal: { [weak controller] in
                controller?.revealTrackGroup(group.id)
            }
        )
        return cell
    }

    private func makeTrackCell(track: TrackDescriptor, isPinnedArea: Bool) -> NSView {
        let id = NSUserInterfaceItemIdentifier("TrackItemCell")
        let cell =
            (outlineView.makeView(withIdentifier: id, owner: self) as? SidebarTrackItemCellView)
            ?? SidebarTrackItemCellView(identifier: id)
        cell.configure(
            track: track,
            isFavorite: controller.isFavorite(track.id),
            isPinnedArea: isPinnedArea,
            onToggleVisibility: { [weak controller] in
                controller?.toggleTrack(track.id)
            },
            onToggleDepth: { [weak controller] in
                controller?.toggleTrackDepth(track.id)
            },
            onToggleFavorite: { [weak controller] in
                controller?.toggleFavorite(track.id)
            }
        )
        return cell
    }

    private func makeStatusNoticeCell(text: String, symbol: String?) -> NSView {
        let cell = NSTableCellView()
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        label.usesSingleLineMode = false
        label.cell?.wraps = true
        label.cell?.truncatesLastVisibleLine = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.translatesAutoresizingMaskIntoConstraints = false

        if let symbol {
            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.contentTintColor = .secondaryLabelColor
            cell.addSubview(icon)
            cell.addSubview(label)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                icon.topAnchor.constraint(equalTo: cell.topAnchor, constant: 5),
                icon.widthAnchor.constraint(equalToConstant: 14),
                icon.heightAnchor.constraint(equalToConstant: 14),

                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                label.topAnchor.constraint(equalTo: cell.topAnchor, constant: 4),
                label.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -4),
            ])
        } else {
            cell.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                label.topAnchor.constraint(equalTo: cell.topAnchor, constant: 4),
                label.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -4),
            ])
        }
        return cell
    }

    // MARK: - Context Menu (Recent Documents)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        contextMenuRecentDocument = nil

        let clickedRow = outlineView.clickedRow
        guard clickedRow >= 0,
            let node = outlineView.item(atRow: clickedRow) as? SidebarNode,
            case .recentDocument(let document) = node.kind
        else { return }

        contextMenuRecentDocument = document

        let openItem = NSMenuItem(
            title: String(localized: "Open"),
            action: #selector(openContextRecent),
            keyEquivalent: ""
        )
        openItem.target = self
        openItem.isEnabled = !document.isMissing
        menu.addItem(openItem)

        let removeItem = NSMenuItem(
            title: String(localized: "Remove from Recent"),
            action: #selector(removeContextRecent),
            keyEquivalent: ""
        )
        removeItem.target = self
        menu.addItem(removeItem)

        let showItem = NSMenuItem(
            title: String(localized: "Show in Finder"),
            action: #selector(showContextRecentInFinder),
            keyEquivalent: ""
        )
        showItem.target = self
        showItem.isEnabled = finderTarget(for: document) != nil
        menu.addItem(showItem)
    }

    @objc private func openContextRecent() {
        guard let doc = contextMenuRecentDocument, !doc.isMissing else { return }
        controller.open(doc.url)
    }

    @objc private func removeContextRecent() {
        guard let doc = contextMenuRecentDocument else { return }
        controller.removeRecentDocument(doc)
    }

    @objc private func showContextRecentInFinder() {
        guard let doc = contextMenuRecentDocument, let target = finderTarget(for: doc) else { return }
        if target == doc.url {
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } else {
            NSWorkspace.shared.open(target)
        }
    }

    private func finderTarget(for document: TraceRecentDocument) -> URL? {
        let manager = FileManager.default
        if manager.fileExists(atPath: document.url.path) { return document.url }
        let parent = document.url.deletingLastPathComponent()
        return manager.fileExists(atPath: parent.path) ? parent : nil
    }
}

// MARK: - Supporting Outline Types & Wrapping Non-Truncating Cells

private final class SidebarNode: NSObject {
    enum Kind {
        case sectionHeader(title: String, count: Int?)
        case pinnedGroup(count: Int)
        case recentDocument(TraceRecentDocument)
        case searchingIndicator
        case searchResult(index: Int, result: TraceSearchResult)
        case trackGroup(TraceTrackGroup)
        case track(track: TrackDescriptor, isPinnedArea: Bool, pinnedIndex: Int?)
        case statusNotice(text: String, symbol: String?)
    }

    let id: String
    var kind: Kind

    init(id: String, kind: Kind) {
        self.id = id
        self.kind = kind
    }
}

private final class TraceSidebarOutlineView: NSOutlineView {
    var onStepSearchResult: ((Int) -> Bool)?
    var onActivateSearchResult: (() -> Bool)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 126:  // Up arrow
            if onStepSearchResult?(-1) == true { return }
        case 125:  // Down arrow
            if onStepSearchResult?(1) == true { return }
        case 36, 76:  // Return / Enter
            if onActivateSearchResult?() == true { return }
        default:
            break
        }
        super.keyDown(with: event)
    }
}

/// Process / track group header cell.
///
/// Long process titles wrap across multiple lines without tail truncation so
/// trailing PIDs and suffixes remain legible. Clicking the title reveals the
/// group's lanes in the timeline while the adjacent disclosure triangle expands
/// or collapses the tree.
@MainActor
final class SidebarTrackGroupCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private var onReveal: (() -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        iconView.contentTintColor = .secondaryLabelColor
        iconView.setAccessibilityElement(false)

        // Wrapped, never truncated: trailing PIDs and process suffixes are the
        // identifying part of a group title.
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 0
        titleLabel.usesSingleLineMode = false
        titleLabel.cell?.wraps = true
        titleLabel.cell?.truncatesLastVisibleLine = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        titleLabel.setContentHuggingPriority(.required, for: .vertical)

        countLabel.translatesAutoresizingMaskIntoConstraints = false
        countLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        countLabel.textColor = .tertiaryLabelColor
        countLabel.alignment = .right
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(countLabel)
        unsafe self.imageView = iconView
        unsafe self.textField = titleLabel

        let click = NSClickGestureRecognizer(target: self, action: #selector(handleTitleClick))
        titleLabel.addGestureRecognizer(click)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            titleLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: countLabel.leadingAnchor, constant: -6),

            countLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            countLabel.topAnchor.constraint(equalTo: topAnchor, constant: 5),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(group: TraceTrackGroup, onReveal: @escaping () -> Void) {
        self.onReveal = onReveal
        titleLabel.stringValue = group.title
        countLabel.stringValue = group.tracks.isEmpty ? "" : "\(group.tracks.count)"
        iconView.image = NSImage(
            systemSymbolName: symbolName(for: group.kind),
            accessibilityDescription: nil
        )
        let helpText = String(localized: "Show these lanes in the timeline")
        titleLabel.toolTip = helpText
        setAccessibilityLabel(group.title)
        setAccessibilityHelp(helpText)
    }

    @objc private func handleTitleClick() {
        onReveal?()
    }

    private func symbolName(for kind: TraceTrackGroupKind) -> String {
        switch kind {
        case .cpu: "cpu"
        case .cpuCounter: "gauge.with.dots.needle.33percent"
        case .process: "square.stack.3d.up"
        case .unattributed: "questionmark.square.dashed"
        }
    }
}

/// One lane row in the native sidebar: visibility checkbox, wrapping multi-line
/// `processName · threadName` title (strictly non-truncating), optional call-depth
/// toggle for named-slice tracks, and pin toggle button.
@MainActor
final class SidebarTrackItemCellView: NSTableCellView {
    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let depthButton = NSButton()
    private let pinButton = NSButton()
    private var depthWidthConstraint: NSLayoutConstraint?

    private var onToggleVisibility: (() -> Void)?
    private var onToggleDepth: (() -> Void)?
    private var onToggleFavorite: (() -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        checkbox.translatesAutoresizingMaskIntoConstraints = false
        checkbox.controlSize = .small
        checkbox.target = self
        checkbox.action = #selector(checkboxToggled)

        // Wrapped, never truncated: what tells two lanes apart is the tail of
        // `process · thread`, so tail ellipsis would erase the identifying suffix.
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 0
        titleLabel.usesSingleLineMode = false
        titleLabel.cell?.wraps = true
        titleLabel.cell?.truncatesLastVisibleLine = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        titleLabel.setContentHuggingPriority(.required, for: .vertical)

        let titleClick = NSClickGestureRecognizer(target: self, action: #selector(checkboxToggled))
        titleLabel.addGestureRecognizer(titleClick)

        depthButton.translatesAutoresizingMaskIntoConstraints = false
        depthButton.isBordered = false
        depthButton.bezelStyle = .inline
        depthButton.imagePosition = .imageOnly
        depthButton.controlSize = .small
        depthButton.target = self
        depthButton.action = #selector(depthToggled)

        pinButton.translatesAutoresizingMaskIntoConstraints = false
        pinButton.isBordered = false
        pinButton.bezelStyle = .inline
        pinButton.imagePosition = .imageOnly
        pinButton.controlSize = .small
        pinButton.target = self
        pinButton.action = #selector(pinToggled)

        addSubview(checkbox)
        addSubview(titleLabel)
        addSubview(depthButton)
        addSubview(pinButton)
        unsafe self.textField = titleLabel

        let minTarget = TimelineAccessibilityLayout.minimumTargetPoints
        let depthWidth = depthButton.widthAnchor.constraint(equalToConstant: minTarget)
        depthWidthConstraint = depthWidth

        NSLayoutConstraint.activate([
            checkbox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            checkbox.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            checkbox.widthAnchor.constraint(greaterThanOrEqualToConstant: minTarget),
            checkbox.heightAnchor.constraint(greaterThanOrEqualToConstant: minTarget),

            titleLabel.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: 2),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            titleLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: depthButton.leadingAnchor, constant: -2),

            depthButton.trailingAnchor.constraint(equalTo: pinButton.leadingAnchor, constant: -2),
            depthButton.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            depthWidth,
            depthButton.heightAnchor.constraint(greaterThanOrEqualToConstant: minTarget),

            pinButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            pinButton.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            pinButton.widthAnchor.constraint(greaterThanOrEqualToConstant: minTarget),
            pinButton.heightAnchor.constraint(greaterThanOrEqualToConstant: minTarget),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(
        track: TrackDescriptor,
        isFavorite: Bool,
        isPinnedArea: Bool,
        onToggleVisibility: @escaping () -> Void,
        onToggleDepth: @escaping () -> Void,
        onToggleFavorite: @escaping () -> Void
    ) {
        self.onToggleVisibility = onToggleVisibility
        self.onToggleDepth = onToggleDepth
        self.onToggleFavorite = onToggleFavorite

        checkbox.state = track.isCollapsed ? .off : .on
        checkbox.setAccessibilityLabel(track.title)
        checkbox.setAccessibilityHelp(isPinnedArea ? String(localized: "In the pinned area") : nil)

        titleLabel.stringValue = track.title
        titleLabel.textColor = track.isCollapsed ? .secondaryLabelColor : .labelColor

        if case .namedSlice = track.source {
            depthButton.isHidden = false
            depthWidthConstraint?.constant = TimelineAccessibilityLayout.minimumTargetPoints
            let expanded = track.showsNestedDepth
            depthButton.image = NSImage(
                systemSymbolName: expanded ? "chevron.down" : "chevron.right",
                accessibilityDescription: nil
            )
            depthButton.contentTintColor = .secondaryLabelColor
            depthButton.toolTip =
                expanded
                ? String(localized: "Flatten call depth", comment: "Collapses a track's nested call stack to one row.")
                : String(
                    localized: "Show call depth", comment: "Expands a track's nested call stack into per-depth rows.")
            depthButton.setAccessibilityLabel(
                expanded
                    ? "Flatten call depth for \(track.title)"
                    : "Show call depth for \(track.title)"
            )
            depthButton.setAccessibilityValue(
                expanded ? String(localized: "Expanded") : String(localized: "Flattened")
            )
        } else {
            depthButton.isHidden = true
            depthWidthConstraint?.constant = 0
        }

        pinButton.image = NSImage(
            systemSymbolName: isFavorite ? "pin.fill" : "pin",
            accessibilityDescription: nil
        )
        pinButton.contentTintColor = isFavorite ? .controlAccentColor : .tertiaryLabelColor
        pinButton.toolTip = isFavorite ? String(localized: "Unpin lane") : String(localized: "Pin lane")
        pinButton.setAccessibilityLabel(isFavorite ? "Unpin \(track.title)" : "Pin \(track.title)")
    }

    @objc private func checkboxToggled() {
        onToggleVisibility?()
    }

    @objc private func depthToggled() {
        onToggleDepth?()
    }

    @objc private func pinToggled() {
        onToggleFavorite?()
    }
}
