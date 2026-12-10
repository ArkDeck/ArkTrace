import AppKit
import ArkTraceAppSupport
import Observation
import SwiftUI

/// Observable host state bridging `TraceDetailSplitViewController`'s dock edge
/// and hide-button focus requests into `TraceInspectorPane` without widening
/// `TraceDocumentController`'s observation graph.
@MainActor
@Observable
final class TraceInspectorHostState {
    var dock: TraceInspectorDock
    var hideFocusRequestID: UInt64?

    init(dock: TraceInspectorDock) {
        self.dock = dock
    }
}

/// Native AppKit container hosting `TraceInspectorPane` edge-to-edge inside
/// `TraceDetailSplitViewController` with zero SwiftUI-proposed frame fights
/// against `NSSplitView` dragging.
@MainActor
final class TraceInspectorContainerViewController: NSViewController {
    private let hostState: TraceInspectorHostState
    private let hostingController: NSHostingController<TraceInspectorPane>

    var onSelectDock: ((TraceInspectorDock) -> Void)?
    var onRequestCollapse: (() -> Void)?

    init(controller: TraceDocumentController, dock: TraceInspectorDock) {
        let state = TraceInspectorHostState(dock: dock)
        self.hostState = state
        self.hostingController = NSHostingController(
            rootView: TraceInspectorPane(
                controller: controller,
                hostState: state,
                onSelectDock: { _ in },
                onCollapse: {}
            )
        )
        super.init(nibName: nil, bundle: nil)
        self.hostingController.rootView = TraceInspectorPane(
            controller: controller,
            hostState: state,
            onSelectDock: { [weak self] nextDock in
                self?.onSelectDock?(nextDock)
            },
            onCollapse: { [weak self] in
                self?.onRequestCollapse?()
            }
        )
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        hostingController.sizingOptions = []
        addChild(hostingController)
        let hostedView = hostingController.view
        hostedView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hostedView)

        NSLayoutConstraint.activate([
            hostedView.topAnchor.constraint(equalTo: container.topAnchor),
            hostedView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hostedView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hostedView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        self.view = container
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }

    func updateDock(_ dock: TraceInspectorDock) {
        hostState.dock = dock
    }

    func requestHideButtonFocus(requestID: UInt64) {
        hostState.hideFocusRequestID = requestID
    }
}
