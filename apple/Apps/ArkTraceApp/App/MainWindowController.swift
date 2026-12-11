import AppKit
import ArkTraceAppSupport
import ArkTraceRendering
import SwiftUI

private extension NSToolbarItem.Identifier {
    static let captureTrace = NSToolbarItem.Identifier("arktrace.toolbar.capture")
    static let openTrace = NSToolbarItem.Identifier("arktrace.toolbar.open")
    static let reloadTrace = NSToolbarItem.Identifier("arktrace.toolbar.reload")
    static let documentStatusCapsule = NSToolbarItem.Identifier("arktrace.toolbar.statusCapsule")
    static let traceSearch = NSToolbarItem.Identifier("arktrace.toolbar.search")
    static let zoomCluster = NSToolbarItem.Identifier("arktrace.toolbar.zoomCluster")
    static let backupSavedState = NSToolbarItem.Identifier("arktrace.toolbar.backupSavedState")
    static let toggleInspector = NSToolbarItem.Identifier("arktrace.toolbar.toggleInspector")
}

/// Native AppKit main window controller owning `.fullSizeContentView` +
/// `.unifiedCompact` `NSToolbar`, frame autosave, window-wide trace drop
/// handling, Xcode/Instruments status capsule, and responder-chain commands.
///
/// Observation boundary: observes only `bootstrap.phase` / `bootstrap.controller`
/// and `sourceURL` (for window title). High-frequency toolbar controls each own
/// a dedicated, narrowly scoped toolbar controller or view so snapshot, hover,
/// search, and backup updates never trigger cross-toolbar invalidation.
@MainActor
final class MainWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate,
    NSMenuItemValidation
{
    private let bootstrap: NativeAppBootstrap
    private let rootContainer = TraceFileDropContainerView()

    private var bootstrapObservation: MainActorObservation?
    private var titleObservation: MainActorObservation?
    private var startupHostController: NSHostingController<NativeAppStartupView>?
    private(set) var splitController: MainSplitViewController?
    private var announcementBridge: TraceAnnouncementBridge?

    // Dedicated per-control toolbar owners (each owns its own observation boundary).
    private var statusCapsuleControl: DocumentStatusCapsuleControl?
    private var reloadToolbarControl: TraceReloadToolbarControl?
    private var searchToolbarControl: TraceSearchToolbarControl?
    private var zoomToolbarControl: TraceZoomToolbarControl?
    private var backupToolbarControl: TraceBackupToolbarControl?

    private let captureButton = NSButton()
    private let openButton = NSButton()
    private let inspectorToggleButton = NSButton()

    private var didMarkFirstAppearance = false

    init(bootstrap: NativeAppBootstrap) {
        self.bootstrap = bootstrap

        let defaultSize = CGSize(width: 1_280, height: 800)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "ArkTrace"
        window.minSize = NSSize(width: 640, height: 480)
        window.toolbarStyle = .unifiedCompact
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = false
        window.isReleasedWhenClosed = false
        window.contentView = rootContainer

        super.init(window: window)
        window.delegate = self

        rootContainer.onDropTraceURL = { [weak bootstrap] url in
            bootstrap?.open(url)
        }

        configureStaticToolbarControls()
        installToolbar(on: window)
        establishInitialFrame(for: window, defaultSize: defaultSize)

        bootstrapObservation = MainActorObservation { [weak self] in
            self?.syncBootstrapState()
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        bootstrapObservation?.cancel()
        titleObservation?.cancel()
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        if !didMarkFirstAppearance, let controller = bootstrap.controller, bootstrap.phase == .ready {
            didMarkFirstAppearance = true
            controller.markFirstWindowAppeared()
        }
    }

    // MARK: - Window Frame Persistence

    private func establishInitialFrame(for window: NSWindow, defaultSize: CGSize) {
        let restored = window.setFrameUsingName("ArkTraceMainWindow")
        if !restored {
            if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                let width = min(defaultSize.width, visible.width)
                let height = min(defaultSize.height, visible.height)
                let origin = NSPoint(
                    x: visible.midX - width / 2,
                    y: visible.midY - height / 2
                )
                window.setFrame(
                    NSRect(origin: origin, size: CGSize(width: width, height: height)),
                    display: false
                )
            } else {
                window.center()
            }
        }
        window.setFrameAutosaveName("ArkTraceMainWindow")
    }

    // MARK: - Bootstrap & Content Mounting

    private func syncBootstrapState() {
        let phase = bootstrap.phase
        let controller = bootstrap.controller

        if phase == .ready, let controller {
            if splitController == nil {
                mountWorkbench(for: controller)
            }
            if !didMarkFirstAppearance, window?.isVisible == true {
                didMarkFirstAppearance = true
                controller.markFirstWindowAppeared()
            }
        } else {
            mountStartupOverlay()
        }
    }

    private func mountStartupOverlay() {
        if let split = splitController {
            split.view.removeFromSuperview()
            splitController = nil
        }
        teardownControllerObservers()

        if startupHostController == nil {
            let host = NSHostingController(rootView: NativeAppStartupView(bootstrap: bootstrap))
            host.sizingOptions = []
            startupHostController = host
        }
        if let startupView = startupHostController?.view {
            rootContainer.installHostedContentView(startupView)
        }
        rebuildToolbarItems()
    }

    private func mountWorkbench(for controller: TraceDocumentController) {
        if let startup = startupHostController {
            startup.view.removeFromSuperview()
            startupHostController = nil
        }

        let split = MainSplitViewController(controller: controller)
        split.detailSplitController.onInspectorStateChange = { [weak self] in
            self?.syncInspectorToggleAppearance()
        }
        self.splitController = split
        rootContainer.installHostedContentView(split.view)

        self.statusCapsuleControl = DocumentStatusCapsuleControl(controller: controller)
        self.reloadToolbarControl = TraceReloadToolbarControl(controller: controller)
        self.searchToolbarControl = TraceSearchToolbarControl(
            controller: controller,
            onCancelToTimeline: { [weak split] in
                split?.detailSplitController.focusTimeline()
            }
        )
        self.zoomToolbarControl = TraceZoomToolbarControl(controller: controller)
        self.backupToolbarControl = TraceBackupToolbarControl(
            controller: controller,
            hostWindowProvider: { [weak self] in self?.window }
        )
        self.announcementBridge = TraceAnnouncementBridge(controller: controller)

        titleObservation?.cancel()
        titleObservation = MainActorObservation { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.window?.title = controller.sourceURL?.lastPathComponent ?? "ArkTrace"
        }

        syncInspectorToggleAppearance()
        rebuildToolbarItems()
    }

    private func teardownControllerObservers() {
        titleObservation?.cancel()
        titleObservation = nil
        statusCapsuleControl = nil
        reloadToolbarControl = nil
        searchToolbarControl = nil
        zoomToolbarControl = nil
        backupToolbarControl?.teardown()
        backupToolbarControl = nil
        announcementBridge = nil
    }

    // MARK: - Toolbar Configuration

    private func configureStaticToolbarControls() {
        let captureTitle = String(localized: "Capture")
        let captureHelp = String(localized: "Capture a trace from a connected OpenHarmony device")
        configureToolbarButton(
            captureButton,
            symbol: "record.circle",
            label: captureTitle,
            tooltip: captureHelp,
            identifier: "arktrace.toolbar.capture",
            action: #selector(openCaptureAction(_:))
        )

        let openTitle = String(localized: "Open")
        configureToolbarButton(
            openButton,
            symbol: "folder",
            label: openTitle,
            tooltip: String(localized: "Open Trace…"),
            identifier: "arktrace.toolbar.open",
            action: #selector(openTraceAction(_:))
        )

        configureToolbarButton(
            inspectorToggleButton,
            symbol: TraceInspectorDock.trailing.symbolName,
            label: String(localized: "Hide Inspector"),
            tooltip: String(localized: "Hide Inspector"),
            identifier: "arktrace.toolbar.toggleInspector",
            action: #selector(toggleInspectorPane(_:))
        )
    }

    private func configureToolbarButton(
        _ button: NSButton,
        symbol: String,
        label: String,
        tooltip: String,
        identifier: String,
        action: Selector
    ) {
        button.bezelStyle = .toolbar
        button.isBordered = true
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.imagePosition = .imageOnly
        button.title = ""
        button.target = self
        button.action = action
        button.toolTip = tooltip
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier(identifier)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 26),
        ])
    }

    private func installToolbar(on window: NSWindow) {
        let toolbar = NSToolbar(identifier: "ArkTraceMainToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
    }

    private func rebuildToolbarItems() {
        guard let window else { return }
        installToolbar(on: window)
    }

    private func syncInspectorToggleAppearance() {
        guard let detail = splitController?.detailSplitController else {
            inspectorToggleButton.isEnabled = false
            return
        }
        let isShowing = detail.isInspectorVisible
        let dock = detail.inspectorDock
        let title =
            isShowing
            ? String(localized: "Hide Inspector", comment: "Button that collapses the Inspector pane.")
            : String(localized: "Show Inspector", comment: "Button that restores the Inspector pane.")
        inspectorToggleButton.isEnabled = true
        inspectorToggleButton.image = NSImage(
            systemSymbolName: dock.symbolName,
            accessibilityDescription: title
        )
        inspectorToggleButton.contentTintColor = isShowing ? .controlAccentColor : .secondaryLabelColor
        inspectorToggleButton.toolTip = title
        inspectorToggleButton.setAccessibilityLabel(title)
    }

    // MARK: - NSToolbarDelegate

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        guard splitController != nil else {
            return [.captureTrace, .openTrace, .flexibleSpace]
        }
        return [
            .toggleSidebar,
            .sidebarTrackingSeparator,
            .captureTrace,
            .openTrace,
            .reloadTrace,
            .flexibleSpace,
            .documentStatusCapsule,
            .flexibleSpace,
            .traceSearch,
            .zoomCluster,
            .backupSavedState,
            .toggleInspector,
        ]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case .captureTrace:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = captureButton
            item.label = String(localized: "Capture")
            return item

        case .openTrace:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = openButton
            item.label = String(localized: "Open")
            return item

        case .reloadTrace:
            guard let control = reloadToolbarControl else { return nil }
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = control.button
            item.label = String(localized: "Reload")
            return item

        case .documentStatusCapsule:
            guard let capsule = statusCapsuleControl else { return nil }
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = capsule
            item.label = String(localized: "Trace Document Status")
            return item

        case .traceSearch:
            guard let searchControl = searchToolbarControl else { return nil }
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = searchControl.searchField
            item.label = String(localized: "Search Trace")
            return item

        case .zoomCluster:
            guard let zoomControl = zoomToolbarControl else { return nil }
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = zoomControl.stackView
            item.label = String(localized: "Zoom Controls")
            return item

        case .backupSavedState:
            guard let backupControl = backupToolbarControl else { return nil }
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = backupControl.containerView
            item.label = String(localized: "Back Up Saved State…")
            return item

        case .toggleInspector:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = inspectorToggleButton
            item.label = String(localized: "Inspector")
            return item

        default:
            return nil
        }
    }

    // MARK: - Responder Chain Actions & Menu Validation

    @objc func openCaptureAction(_ sender: Any?) {
        ArkTraceWindowRouter.shared.openCapture()
    }

    @objc func openTraceAction(_ sender: Any?) {
        ArkTraceWindowRouter.shared.presentOpenPanel()
    }

    @objc func toggleSidebarPane(_ sender: Any?) {
        splitController?.toggleSidebarCollapsed()
    }

    @objc func toggleInspectorPane(_ sender: Any?) {
        splitController?.detailSplitController.toggleInspector()
    }

    @objc func dockInspectorToRight(_ sender: Any?) {
        splitController?.detailSplitController.setInspectorDock(.trailing)
    }

    @objc func dockInspectorToBottom(_ sender: Any?) {
        splitController?.detailSplitController.setInspectorDock(.bottom)
    }

    @objc func zoomToSelectionAction(_ sender: Any?) {
        bootstrap.controller?.zoomToSelection()
    }

    @objc func zoomInAction(_ sender: Any?) {
        bootstrap.controller?.zoomIn()
    }

    @objc func zoomOutAction(_ sender: Any?) {
        bootstrap.controller?.zoomOut()
    }

    @objc func resetZoomAction(_ sender: Any?) {
        bootstrap.controller?.resetViewport()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let controller = bootstrap.phase == .ready ? bootstrap.controller : nil
        switch menuItem.action {
        case #selector(toggleSidebarPane(_:)):
            guard let split = splitController else { return false }
            menuItem.title =
                split.isSidebarCollapsed
                ? String(localized: "Show Sidebar")
                : String(localized: "Hide Sidebar")
            return true
        case #selector(toggleInspectorPane(_:)):
            guard let detail = splitController?.detailSplitController else { return false }
            menuItem.title =
                detail.isInspectorVisible
                ? String(localized: "Hide Inspector", comment: "Button that collapses the Inspector pane.")
                : String(localized: "Show Inspector", comment: "Button that restores the Inspector pane.")
            return true
        case #selector(dockInspectorToRight(_:)):
            guard let detail = splitController?.detailSplitController else { return false }
            menuItem.state = detail.inspectorDock == .trailing ? .on : .off
            return controller != nil
        case #selector(dockInspectorToBottom(_:)):
            guard let detail = splitController?.detailSplitController else { return false }
            menuItem.state = detail.inspectorDock == .bottom ? .on : .off
            return controller != nil
        case #selector(zoomToSelectionAction(_:)):
            return controller?.selectedRange != nil
        case #selector(zoomInAction(_:)), #selector(zoomOutAction(_:)), #selector(resetZoomAction(_:)):
            return controller?.snapshot != nil
        default:
            return true
        }
    }
}

// MARK: - Window-Wide File Drop Container

/// Edge-to-edge host container accepting dropped trace files anywhere in the
/// window (`.htrace`, `.ftrace`, `.systrace`, `.trace`), mirroring SPEC §2.3.
@MainActor
private final class TraceFileDropContainerView: NSView {
    var onDropTraceURL: ((URL) -> Void)?
    private var hostedView: NSView?
    private let dropBorderView = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])

        dropBorderView.translatesAutoresizingMaskIntoConstraints = false
        dropBorderView.wantsLayer = true
        dropBorderView.layer?.borderWidth = 2.5
        dropBorderView.layer?.cornerRadius = 8
        dropBorderView.isHidden = true
        addSubview(dropBorderView)
        NSLayoutConstraint.activate([
            dropBorderView.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            dropBorderView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            dropBorderView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            dropBorderView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func installHostedContentView(_ view: NSView) {
        if hostedView === view { return }
        hostedView?.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view, positioned: .below, relativeTo: dropBorderView)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor),
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        hostedView = view
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard firstDroppedFileURL(from: sender) != nil else { return [] }
        setDropHighlight(true)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        setDropHighlight(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        setDropHighlight(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        setDropHighlight(false)
        guard let url = firstDroppedFileURL(from: sender) else { return false }
        onDropTraceURL?(url)
        return true
    }

    private func setDropHighlight(_ active: Bool) {
        dropBorderView.isHidden = !active
        guard active else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dropBorderView.layer?.borderColor = NSColor.controlAccentColor.cgColor
            dropBorderView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.05).cgColor
        }
    }

    private func firstDroppedFileURL(from draggingInfo: any NSDraggingInfo) -> URL? {
        guard
            let urls = draggingInfo.draggingPasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]
        else {
            return nil
        }
        return urls.first(where: \.isFileURL)
    }
}

// MARK: - Dedicated Per-Control Toolbar Owners (Fine-Grained Observation Boundaries)

/// Observation boundary: `sourceURL` (reload enabling) only.
@MainActor
private final class TraceReloadToolbarControl: NSObject {
    private let controller: TraceDocumentController
    private var observation: MainActorObservation?
    let button = NSButton()

    init(controller: TraceDocumentController) {
        self.controller = controller
        super.init()
        let title = String(localized: "Reload")
        button.bezelStyle = .toolbar
        button.isBordered = true
        button.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: title)
        button.imagePosition = .imageOnly
        button.title = ""
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.setAccessibilityIdentifier("arktrace.toolbar.reload")
        button.target = self
        button.action = #selector(reloadPressed)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 26),
        ])
        observation = MainActorObservation { [weak self] in
            guard let self else { return }
            self.button.isEnabled = self.controller.sourceURL != nil
        }
    }

    deinit { observation?.cancel() }

    @objc private func reloadPressed() {
        controller.reload()
    }
}

/// Observation boundary: toolbar trace search field (`searchFieldText`,
/// `searchFocusRequestID`, `metadata != nil`).
///
/// Focuses deterministically through AppKit `window.makeFirstResponder(...)`
/// on `⇧⌘F` and suppresses the outer focus ring (`focusRingType = .none`).
@MainActor
final class TraceSearchToolbarControl: NSObject, NSSearchFieldDelegate {
    private let controller: TraceDocumentController
    private let onCancelToTimeline: () -> Void
    private var textObservation: MainActorObservation?
    private var focusObservation: MainActorObservation?
    private var availabilityObservation: MainActorObservation?
    private var lastFocusRequestID: UInt64 = 0

    let searchField = NSSearchField()

    init(
        controller: TraceDocumentController,
        onCancelToTimeline: @escaping () -> Void
    ) {
        self.controller = controller
        self.onCancelToTimeline = onCancelToTimeline
        super.init()

        let placeholder = String(localized: "Search TID, thread, or slice")
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.controlSize = .regular
        searchField.font = .systemFont(ofSize: 12)
        searchField.placeholderString = placeholder
        searchField.focusRingType = .none
        searchField.sendsSearchStringImmediately = false
        searchField.sendsWholeSearchString = true
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchFieldSubmitted(_:))
        searchField.setAccessibilityLabel(placeholder)
        searchField.setAccessibilityIdentifier("arktrace.toolbar.searchField")
        NSLayoutConstraint.activate([
            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 190),
            searchField.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
            searchField.heightAnchor.constraint(equalToConstant: 26),
        ])

        textObservation = MainActorObservation { [weak self] in
            guard let self else { return }
            let text = self.controller.searchFieldText
            if self.searchField.stringValue != text {
                self.searchField.stringValue = text
            }
        }

        availabilityObservation = MainActorObservation { [weak self] in
            guard let self else { return }
            self.searchField.isEnabled = self.controller.metadata != nil
        }

        focusObservation = MainActorObservation { [weak self] in
            guard let self else { return }
            let requestID = self.controller.searchFocusRequestID
            guard requestID != 0, requestID != self.lastFocusRequestID else { return }
            self.lastFocusRequestID = requestID
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = unsafe self.searchField.window else { return }
                window.makeFirstResponder(self.searchField)
            }
        }
    }

    deinit {
        textObservation?.cancel()
        focusObservation?.cancel()
        availabilityObservation?.cancel()
    }

    @objc private func searchFieldSubmitted(_ sender: NSSearchField) {
        let value = sender.stringValue
        if controller.searchFieldText != value {
            controller.searchFieldText = value
        }
        controller.search(value)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSSearchField, field === searchField else { return }
        let value = field.stringValue
        controller.searchFieldText = value
        if value.isEmpty {
            controller.search("")
        }
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            controller.searchFieldText = searchField.stringValue
            controller.search(searchField.stringValue)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if !searchField.stringValue.isEmpty {
                searchField.stringValue = ""
                controller.searchFieldText = ""
                controller.search("")
            }
            onCancelToTimeline()
            return true
        default:
            return false
        }
    }
}

/// Observation boundary: zoom cluster with independent observations for
/// `selectedRange != nil` and `snapshot != nil`.
@MainActor
private final class TraceZoomToolbarControl: NSObject {
    private let controller: TraceDocumentController
    private var selectionObservation: MainActorObservation?
    private var snapshotObservation: MainActorObservation?

    let stackView = NSStackView()
    private let zoomSelectionButton = NSButton()
    private let zoomInButton = NSButton()
    private let zoomOutButton = NSButton()
    private let resetZoomButton = NSButton()

    init(controller: TraceDocumentController) {
        self.controller = controller
        super.init()

        configure(
            zoomSelectionButton,
            symbol: "viewfinder",
            label: String(localized: "Zoom Selection"),
            identifier: "arktrace.toolbar.zoomSelection",
            action: #selector(zoomSelection)
        )
        configure(
            zoomInButton,
            symbol: "plus.magnifyingglass",
            label: String(localized: "Zoom In"),
            identifier: "arktrace.toolbar.zoomIn",
            action: #selector(zoomIn)
        )
        configure(
            zoomOutButton,
            symbol: "minus.magnifyingglass",
            label: String(localized: "Zoom Out"),
            identifier: "arktrace.toolbar.zoomOut",
            action: #selector(zoomOut)
        )
        configure(
            resetZoomButton,
            symbol: "arrow.up.left.and.down.right.magnifyingglass",
            label: String(localized: "Reset Zoom"),
            identifier: "arktrace.toolbar.resetZoom",
            action: #selector(resetZoom)
        )

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 2
        stackView.translatesAutoresizingMaskIntoConstraints = false
        for button in [zoomSelectionButton, zoomInButton, zoomOutButton, resetZoomButton] {
            stackView.addArrangedSubview(button)
        }

        selectionObservation = MainActorObservation { [weak self] in
            guard let self else { return }
            self.zoomSelectionButton.isEnabled = self.controller.selectedRange != nil
        }
        snapshotObservation = MainActorObservation { [weak self] in
            guard let self else { return }
            let hasSnapshot = self.controller.snapshot != nil
            self.zoomInButton.isEnabled = hasSnapshot
            self.zoomOutButton.isEnabled = hasSnapshot
            self.resetZoomButton.isEnabled = hasSnapshot
        }
    }

    deinit {
        selectionObservation?.cancel()
        snapshotObservation?.cancel()
    }

    private func configure(
        _ button: NSButton,
        symbol: String,
        label: String,
        identifier: String,
        action: Selector
    ) {
        button.bezelStyle = .toolbar
        button.isBordered = true
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.imagePosition = .imageOnly
        button.title = ""
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier(identifier)
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 30),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 26),
        ])
    }

    @objc private func zoomSelection() { controller.zoomToSelection() }
    @objc private func zoomIn() { controller.zoomIn() }
    @objc private func zoomOut() { controller.zoomOut() }
    @objc private func resetZoom() { controller.resetViewport() }
}

/// Observation boundary: low-frequency saved-state backup availability
/// (`canBackupViewState`). Reuses `InspectorFocusButton.NativeButton` and
/// `InspectorFocusButton.Coordinator` so closing the backup sheet deterministically
/// restores keyboard focus to the triggering toolbar control without leaking stale
/// focus across document replacement.
@MainActor
private final class TraceBackupToolbarControl: NSObject {
    private let controller: TraceDocumentController
    private let hostWindowProvider: () -> NSWindow?
    private var availabilityObservation: MainActorObservation?

    let containerView = NSView()
    private let button = InspectorFocusButton.NativeButton()
    private var coordinator: InspectorFocusButton.Coordinator!
    private var activeSheetWindow: NSWindow?
    private var reviewedContext: InspectorFocusButton.FocusContext?
    private var focusGeneration: UInt64 = 0

    private var currentFocusContext: InspectorFocusButton.FocusContext {
        .init(documentID: ObjectIdentifier(controller), sessionID: controller.annotationSessionID)
    }

    init(
        controller: TraceDocumentController,
        hostWindowProvider: @escaping () -> NSWindow?
    ) {
        self.controller = controller
        self.hostWindowProvider = hostWindowProvider
        super.init()

        let title = String(localized: "Back Up Saved State…")
        button.bezelStyle = .toolbar
        button.isBordered = true
        button.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: title)
        button.imagePosition = .imageOnly
        button.title = ""
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.setAccessibilityIdentifier("arktrace.toolbar.backupSavedState")
        button.translatesAutoresizingMaskIntoConstraints = false

        coordinator = InspectorFocusButton.Coordinator(
            onFocusRequestConsumed: { _ in },
            action: { [weak self] in self?.presentBackupSheet() }
        )
        coordinator.bind(button)
        coordinator.isFocusContextCurrent = { [weak self] context in
            guard let self else { return false }
            return context == self.currentFocusContext && self.controller.canBackupViewState
        }

        containerView.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
            button.topAnchor.constraint(equalTo: containerView.topAnchor),
            button.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 26),
        ])

        availabilityObservation = MainActorObservation { [weak self] in
            guard let self else { return }
            let available = self.controller.canBackupViewState
            self.button.isEnabled = available
            self.containerView.isHidden = !available
            if !available {
                self.coordinator.invalidateFocus()
            }
        }
    }

    deinit {
        availabilityObservation?.cancel()
    }

    func teardown() {
        availabilityObservation?.cancel()
        coordinator?.invalidateFocus()
    }

    private func presentBackupSheet() {
        guard activeSheetWindow == nil, controller.canBackupViewState,
            let hostWindow = hostWindowProvider()
        else { return }

        let context = currentFocusContext
        reviewedContext = context
        let sessionID = controller.annotationSessionID
        let reviewView = TraceViewStateBackupReview(
            controller: controller,
            sessionID: sessionID,
            onDismiss: { [weak self] in self?.dismissBackupSheet() }
        )
        let hosting = NSHostingController(rootView: reviewView)
        let sheetWindow = NSWindow(contentViewController: hosting)
        sheetWindow.styleMask = [.titled, .closable]
        sheetWindow.isReleasedWhenClosed = false
        activeSheetWindow = sheetWindow

        hostWindow.beginSheet(sheetWindow) { [weak self] _ in
            guard let self else { return }
            self.activeSheetWindow = nil
            self.restoreFocusIfContextMatches(context)
        }
    }

    private func dismissBackupSheet() {
        guard let sheet = activeSheetWindow, let hostWindow = hostWindowProvider() else { return }
        hostWindow.endSheet(sheet)
    }

    private func restoreFocusIfContextMatches(_ context: InspectorFocusButton.FocusContext) {
        defer { reviewedContext = nil }
        guard reviewedContext == context,
            currentFocusContext == context,
            controller.canBackupViewState,
            let window = unsafe button.window
        else { return }
        focusGeneration &+= 1
        coordinator.focusContext = context
        coordinator.lastFocusRequestID = focusGeneration
        coordinator.scheduleFocus(on: button, in: window, requestID: focusGeneration)
    }
}
