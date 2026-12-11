import AppKit
import ArkTraceAppSupport
import SwiftUI

/// Native edge-to-edge outer `NSSplitViewController` skeleton:
///
/// 1. Left collapsible Source List sidebar (`NSVisualEffectView(.sidebar)`,
///    `minThickness: 220`, `maxThickness: 380`, `⌘0`).
/// 2. Right adaptive detail split (`TraceDetailSplitViewController`) flush
///    against the 1px thin divider with opaque semantic background — no
///    artificial sidebar gutter padding is needed.
///
/// Observation boundary: reads ZERO `TraceDocumentController` properties.
@MainActor
final class MainSplitViewController: NSSplitViewController {
    let sidebarController: TraceSidebarOutlineViewController
    let detailSplitController: TraceDetailSplitViewController

    private(set) var sidebarItem: NSSplitViewItem!
    private(set) var detailItem: NSSplitViewItem!

    init(controller: TraceDocumentController) {
        self.sidebarController = TraceSidebarOutlineViewController(controller: controller)
        self.detailSplitController = TraceDetailSplitViewController(controller: controller)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.setAccessibilityIdentifier("arktrace.split.main")

        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarController)
        sidebarItem.minimumThickness = 220
        sidebarItem.maximumThickness = 380
        sidebarItem.canCollapse = true
        sidebarItem.allowsFullHeightLayout = true
        sidebarItem.holdingPriority = .defaultHigh

        detailItem = NSSplitViewItem(viewController: detailSplitController)
        detailItem.minimumThickness = 420
        detailItem.holdingPriority = .defaultLow

        addSplitViewItem(sidebarItem)
        addSplitViewItem(detailItem)

        splitView.autosaveName = "ArkTraceMainHorizontalSplit"

        sidebarController.onRequestExpandSidebar = { [weak self] in
            self?.ensureSidebarExpanded()
        }
        sidebarController.onReturnFocusToTimeline = { [weak self] in
            self?.detailSplitController.focusTimeline()
        }
    }

    var isSidebarCollapsed: Bool {
        sidebarItem?.isCollapsed ?? false
    }

    func toggleSidebarCollapsed() {
        guard let sidebarItem else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            sidebarItem.isCollapsed.toggle()
        } else {
            sidebarItem.animator().isCollapsed.toggle()
        }
    }

    func ensureSidebarExpanded() {
        guard let sidebarItem, sidebarItem.isCollapsed else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            sidebarItem.isCollapsed = false
        } else {
            sidebarItem.animator().isCollapsed = false
        }
    }
}

/// Adaptive inner `NSSplitViewController` pairing the native Timeline stage
/// with the dockable Inspector (trailing right column or bottom Instruments
/// drawer) while strictly enforcing `TraceViewerLayoutPolicy` / `AT-APP-003`.
///
/// Observation boundary: reads ZERO high-frequency `TraceDocumentController`
/// properties; layout decisions depend strictly on split view geometry and
/// persisted user preferences.
@MainActor
final class TraceDetailSplitViewController: NSSplitViewController {
    private static let inspectorVisibleKey = "inspectorVisible"
    private static let inspectorDockKey = "inspectorDock"

    private let controller: TraceDocumentController
    let timelineStageController: TraceTimelineStageViewController
    let inspectorController: TraceInspectorContainerViewController
    private let errorBannerHost: NSHostingController<TraceErrorBannerOverlay>

    private var timelineItem: NSSplitViewItem!
    private var inspectorItem: NSSplitViewItem!

    private(set) var inspectorDock: TraceInspectorDock
    private(set) var isInspectorVisible: Bool
    private var inspectorWasAutoCollapsed = false
    private var inspectorVisibilityGeneration: UInt64 = 0
    private var layoutProbeTask: Task<Void, Never>?
    private var lastObservedSize: CGSize = .zero
    private var isApplyingSplitAxis = false

    /// Called whenever visibility or dock edge changes so the window toolbar
    /// and View menu stay synchronized.
    var onInspectorStateChange: (() -> Void)?

    init(controller: TraceDocumentController) {
        self.controller = controller
        let savedDock =
            UserDefaults.standard.string(forKey: Self.inspectorDockKey)
            .flatMap(TraceInspectorDock.init(rawValue:)) ?? .trailing
        let savedVisible =
            UserDefaults.standard.object(forKey: Self.inspectorVisibleKey)
            as? Bool ?? true
        self.inspectorDock = savedDock
        self.isInspectorVisible = savedVisible
        self.timelineStageController = TraceTimelineStageViewController(controller: controller)
        self.inspectorController = TraceInspectorContainerViewController(
            controller: controller,
            dock: savedDock
        )
        self.errorBannerHost = NSHostingController(
            rootView: TraceErrorBannerOverlay(
                controller: controller,
                openPanel: { ArkTraceWindowRouter.shared.presentOpenPanel() },
                openCacheSettings: { ArkTraceWindowRouter.shared.openSettings(pane: .cache) },
                onDismissMoveFocus: {}
            )
        )
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        layoutProbeTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        splitView.dividerStyle = .thin
        splitView.isVertical = (inspectorDock == .trailing)
        splitView.setAccessibilityIdentifier("arktrace.split.detail")

        timelineItem = NSSplitViewItem(viewController: timelineStageController)
        timelineItem.holdingPriority = .defaultLow

        inspectorItem = NSSplitViewItem(viewController: inspectorController)
        inspectorItem.canCollapse = true
        inspectorItem.holdingPriority = .defaultHigh
        inspectorItem.isCollapsed = !isInspectorVisible

        addSplitViewItem(timelineItem)
        addSplitViewItem(inspectorItem)
        configureAxisConstraints(for: inspectorDock)

        inspectorController.onSelectDock = { [weak self] nextDock in
            self?.setInspectorDock(nextDock)
        }
        inspectorController.onRequestCollapse = { [weak self] in
            self?.collapseInspector(movesFocusOut: true, initiatedByLayout: false)
        }

        // Mount floating error recovery banner in the bottom-leading corner
        // without interfering with split geometry.
        errorBannerHost.rootView = TraceErrorBannerOverlay(
            controller: controller,
            openPanel: { ArkTraceWindowRouter.shared.presentOpenPanel() },
            openCacheSettings: { ArkTraceWindowRouter.shared.openSettings(pane: .cache) },
            onDismissMoveFocus: { [weak self] in
                self?.focusTimeline()
            }
        )
        errorBannerHost.sizingOptions = [.intrinsicContentSize]
        addChild(errorBannerHost)
        let bannerView = errorBannerHost.view
        bannerView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bannerView)
        NSLayoutConstraint.activate([
            bannerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bannerView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bannerView.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor),
        ])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        let currentSize = splitView.bounds.size
        guard
            abs(currentSize.width - lastObservedSize.width) >= 1
                || abs(currentSize.height - lastObservedSize.height) >= 1
        else { return }
        lastObservedSize = currentSize
        scheduleLayoutPolicyCheck(for: currentSize)
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        guard !isApplyingSplitAxis, let inspectorItem else { return }
        let collapsedNow = inspectorItem.isCollapsed
        if collapsedNow == isInspectorVisible {
            // User dragged the divider into or out of collapsed state.
            isInspectorVisible = !collapsedNow
            inspectorWasAutoCollapsed = false
            UserDefaults.standard.set(isInspectorVisible, forKey: Self.inspectorVisibleKey)
            onInspectorStateChange?()
        }
    }

    func focusTimeline() {
        timelineStageController.focusTimeline()
    }

    func toggleInspector() {
        if isInspectorVisible {
            collapseInspector(movesFocusOut: isFirstResponderInsideInspector(), initiatedByLayout: false)
        } else {
            expandInspector(restoringInspectorFocus: false, initiatedByLayout: false)
        }
    }

    func setInspectorDock(_ dock: TraceInspectorDock) {
        guard inspectorDock != dock else { return }
        inspectorDock = dock
        UserDefaults.standard.set(dock.rawValue, forKey: Self.inspectorDockKey)
        inspectorController.updateDock(dock)

        isApplyingSplitAxis = true
        splitView.isVertical = (dock == .trailing)
        configureAxisConstraints(for: dock)
        applyDefaultDividerPosition(for: dock)
        splitView.adjustSubviews()
        isApplyingSplitAxis = false

        onInspectorStateChange?()
        scheduleLayoutPolicyCheck(for: splitView.bounds.size)
    }

    private func configureAxisConstraints(for dock: TraceInspectorDock) {
        switch dock {
        case .trailing:
            timelineItem.minimumThickness = 420
            inspectorItem.minimumThickness = 260
            inspectorItem.maximumThickness = 460
        case .bottom:
            timelineItem.minimumThickness = 240
            inspectorItem.minimumThickness = 180
            inspectorItem.maximumThickness = 440
        }
    }

    private func applyDefaultDividerPosition(for dock: TraceInspectorDock) {
        guard isInspectorVisible else { return }
        let bounds = splitView.bounds
        switch dock {
        case .trailing:
            guard bounds.width > 740 else { return }
            let targetInspectorWidth: CGFloat = 320
            splitView.setPosition(bounds.width - targetInspectorWidth, ofDividerAt: 0)
        case .bottom:
            guard bounds.height > 440 else { return }
            let targetInspectorHeight: CGFloat = 240
            splitView.setPosition(bounds.height - targetInspectorHeight, ofDividerAt: 0)
        }
    }

    private func scheduleLayoutPolicyCheck(for size: CGSize) {
        layoutProbeTask?.cancel()
        let initialGeneration = inspectorVisibilityGeneration
        let dock = inspectorDock
        layoutProbeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(150))
                try Task.checkCancellation()
            } catch {
                return
            }
            guard let self, self.inspectorVisibilityGeneration == initialGeneration else { return }
            let liveSize = self.splitView.bounds.size
            switch TraceViewerLayoutPolicy.inspectorAction(
                detailWidth: Double(liveSize.width),
                detailHeight: Double(liveSize.height),
                dock: dock,
                inspectorVisible: self.isInspectorVisible,
                inspectorWasAutoCollapsed: self.inspectorWasAutoCollapsed
            ) {
            case .none:
                return
            case .collapseAutomatically:
                self.inspectorWasAutoCollapsed = true
                self.collapseInspector(
                    movesFocusOut: self.isFirstResponderInsideInspector(),
                    initiatedByLayout: true
                )
            case .expandAutomatically:
                self.inspectorWasAutoCollapsed = false
                self.expandInspector(
                    restoringInspectorFocus: false,
                    initiatedByLayout: true
                )
            }
        }
    }

    private func collapseInspector(movesFocusOut: Bool, initiatedByLayout: Bool) {
        inspectorVisibilityGeneration &+= 1
        let generation = inspectorVisibilityGeneration
        if !initiatedByLayout {
            inspectorWasAutoCollapsed = false
            UserDefaults.standard.set(false, forKey: Self.inspectorVisibleKey)
        }
        isInspectorVisible = false
        setInspectorCollapsed(true)
        onInspectorStateChange?()

        guard movesFocusOut else { return }
        let nextRegion = TraceViewerFocusPolicy.afterInspectorVisibilityChange(
            current: .inspector,
            inspectorVisible: false
        )
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self,
                self.inspectorVisibilityGeneration == generation,
                !self.isInspectorVisible,
                nextRegion == .timeline
            else { return }
            self.focusTimeline()
        }
    }

    private func expandInspector(restoringInspectorFocus: Bool, initiatedByLayout: Bool) {
        inspectorVisibilityGeneration &+= 1
        let generation = inspectorVisibilityGeneration
        inspectorWasAutoCollapsed = false
        if !initiatedByLayout {
            UserDefaults.standard.set(true, forKey: Self.inspectorVisibleKey)
        }
        isInspectorVisible = true
        setInspectorCollapsed(false)
        onInspectorStateChange?()

        guard restoringInspectorFocus else { return }
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self,
                self.inspectorVisibilityGeneration == generation,
                self.isInspectorVisible
            else { return }
            self.inspectorController.requestHideButtonFocus(requestID: generation)
        }
    }

    private func setInspectorCollapsed(_ collapsed: Bool) {
        guard let inspectorItem, inspectorItem.isCollapsed != collapsed else { return }
        isApplyingSplitAxis = true
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            inspectorItem.isCollapsed = collapsed
        } else {
            inspectorItem.animator().isCollapsed = collapsed
        }
        isApplyingSplitAxis = false
    }

    private func isFirstResponderInsideInspector() -> Bool {
        guard let responder = unsafe view.window?.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: inspectorController.view)
    }
}
