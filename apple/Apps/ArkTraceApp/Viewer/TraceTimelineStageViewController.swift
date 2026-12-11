import AppKit
import ArkTraceAppSupport
import ArkTraceCore
import ArkTraceRendering
import QuartzCore
import SwiftUI

/// Native AppKit timeline stage directly hosting `TimelineNSView` inside an
/// `NSScrollView` (eliminating the SwiftUI/AppKit double-scroll wrapper), with
/// a native `NSPopover` flag tag editor, viewport keyboard-focus border, and
/// phase-appropriate empty / loading / unavailable views.
///
/// Observation boundary: observes only `phase`, `snapshot`, `loadingFraction`,
/// `sourceURL`, `errorPresentation`, `selectedRange`, `selectedEvent`,
/// `selectedEventLocation`, `annotations`, `timelineFocusRequestID`, and
/// `timelineScrollRequest`. Never reads search state, recent documents, or
/// cache inventory.
@MainActor
final class TraceTimelineStageViewController: NSViewController, NSPopoverDelegate {
    private let controller: TraceDocumentController
    private var observations: [MainActorObservation] = []

    private let scrollView = NSScrollView()
    private let timelineView = TimelineNSView(frame: .zero)
    private let focusBorderView = TimelineFocusBorderView()

    private let emptyHostController: NSHostingController<TraceTimelineEmptyView>
    private let failedHostController: NSHostingController<TraceTimelineUnavailableView>
    private let loadingHostController: NSHostingController<TraceTimelineLoadingOverlayView>
    private let loadingPillHostController: NSHostingController<TraceTimelineLoadingPillView>

    private var activeFlagPopover: NSPopover?
    private var editingFlagSessionID: UInt64?
    private var lastFocusRequestID: UInt64 = 0
    private var lastScrollRequestID: UInt64 = 0
    private var lastClipSize: CGSize = .zero

    init(controller: TraceDocumentController) {
        self.controller = controller
        self.emptyHostController = NSHostingController(
            rootView: TraceTimelineEmptyView(
                openCapture: { ArkTraceWindowRouter.shared.openCapture() },
                openPanel: { ArkTraceWindowRouter.shared.presentOpenPanel() }
            )
        )
        self.failedHostController = NSHostingController(
            rootView: TraceTimelineUnavailableView(
                reason: String(localized: "The trace could not be opened."),
                openPanel: { ArkTraceWindowRouter.shared.presentOpenPanel() }
            )
        )
        self.loadingHostController = NSHostingController(
            rootView: TraceTimelineLoadingOverlayView(
                stage: .preparing,
                fraction: nil,
                fileName: nil,
                cancel: { [weak controller] in controller?.cancel() },
                openPanel: { ArkTraceWindowRouter.shared.presentOpenPanel() }
            )
        )
        self.loadingPillHostController = NSHostingController(
            rootView: TraceTimelineLoadingPillView(
                stage: .preparing,
                fraction: nil,
                cancel: { [weak controller] in controller?.cancel() }
            )
        )
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        for observation in observations {
            observation.cancel()
        }
        NotificationCenter.default.removeObserver(self)
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        configureTimelineAndScrollView()
        focusBorderView.translatesAutoresizingMaskIntoConstraints = false
        focusBorderView.isHidden = true

        root.addSubview(scrollView)
        root.addSubview(focusBorderView)

        for host in [emptyHostController, failedHostController, loadingHostController] as [NSViewController] {
            addChild(host)
            if let hosting = host as? NSHostingController<TraceTimelineEmptyView> {
                hosting.sizingOptions = []
            } else if let hosting = host as? NSHostingController<TraceTimelineUnavailableView> {
                hosting.sizingOptions = []
            } else if let hosting = host as? NSHostingController<TraceTimelineLoadingOverlayView> {
                hosting.sizingOptions = []
            }
            let childView = host.view
            childView.translatesAutoresizingMaskIntoConstraints = false
            childView.isHidden = true
            root.addSubview(childView)
            NSLayoutConstraint.activate([
                childView.topAnchor.constraint(equalTo: root.topAnchor),
                childView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                childView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                childView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
        }

        loadingPillHostController.sizingOptions = [.intrinsicContentSize]
        addChild(loadingPillHostController)
        let pillView = loadingPillHostController.view
        pillView.translatesAutoresizingMaskIntoConstraints = false
        pillView.isHidden = true
        root.addSubview(pillView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            focusBorderView.topAnchor.constraint(equalTo: scrollView.topAnchor),
            focusBorderView.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            focusBorderView.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            focusBorderView.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),

            pillView.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            pillView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
        ])

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipViewFrameDidChange(_:)),
            name: NSView.frameDidChangeNotification,
            object: scrollView.contentView
        )
        installObservers()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        syncDocumentSizeIfNeeded()
    }

    func focusTimeline() {
        timelineView.requestKeyboardFocus()
    }

    // MARK: - Setup

    private func configureTimelineAndScrollView() {
        timelineView.accessibilityLabelText = String(localized: .a11YTimelineLabel)
        timelineView.setAccessibilityIdentifier("arktrace.timeline")
        timelineView.focusRingType = .none

        timelineView.onSelectEvent = { [weak self] key in
            self?.closeFlagPopover()
            self?.controller.selectEvent(key)
        }
        timelineView.onSelectDensityBand = { [weak self] hit in
            self?.closeFlagPopover()
            self?.controller.selectDensityBand(hit)
        }
        timelineView.onKeyboardFocusVisibleChange = { [weak self] visible in
            self?.focusBorderView.isHidden = !visible
        }
        timelineView.onHoverEvent = { [weak controller] key in
            controller?.hoverEvent(key)
        }
        timelineView.onSelectRange = { [weak controller] range in
            controller?.selectRange(range)
        }
        timelineView.onCreateFlag = { [weak self] timestampNs in
            self?.closeFlagPopover()
            self?.controller.addFlag(atNs: timestampNs)
        }
        timelineView.onSelectFlag = { [weak self] hit in
            self?.presentFlagPopover(for: hit)
        }
        timelineView.onAnnotationCommand = { [weak controller] command in
            controller?.handleAnnotationCommand(command)
        }
        timelineView.onViewportIntent = { [weak controller] intent in
            controller?.handleViewportIntent(intent)
        }
        timelineView.onVisibleRegionChange = { [weak controller] offset, height in
            controller?.updateTimelineVisibleRegion(verticalOffsetPoints: offset, heightPoints: height)
        }
        timelineView.onZoomSelection = { [weak controller] in
            controller?.zoomToSelection()
        }
        timelineView.onResetViewport = { [weak controller] in
            controller?.resetViewport()
        }

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = timelineView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .windowBackgroundColor
        scrollView.setAccessibilityIdentifier("arktrace.timeline.scroll")
    }

    // MARK: - Isolated Observations

    private func installObservers() {
        // 1. Coarse phase + snapshot observation.
        observations.append(
            MainActorObservation { [weak self] in
                self?.syncPhaseAndSnapshot()
            })

        // 2. Selection, location, and annotations overlay observation.
        observations.append(
            MainActorObservation { [weak self] in
                self?.syncOverlays()
            })

        // 3. Timeline keyboard focus request observation.
        observations.append(
            MainActorObservation { [weak self] in
                guard let self else { return }
                let requestID = self.controller.timelineFocusRequestID
                guard requestID != 0, requestID != self.lastFocusRequestID else { return }
                self.lastFocusRequestID = requestID
                DispatchQueue.main.async { [weak self] in
                    self?.timelineView.requestKeyboardFocus()
                }
            })

        // 4. Vertical scroll-to-group request observation.
        observations.append(
            MainActorObservation { [weak self] in
                guard let self else { return }
                guard let request = self.controller.timelineScrollRequest,
                    request.id != self.lastScrollRequestID
                else { return }
                self.lastScrollRequestID = request.id
                self.scrollTimelineVertically(to: CGFloat(request.y))
            })
    }

    private func syncPhaseAndSnapshot() {
        let phase = controller.phase
        let snapshot = controller.snapshot
        let fraction = controller.loadingFraction
        let fileName = controller.sourceURL?.lastPathComponent

        if let session = editingFlagSessionID, session != controller.annotationSessionID {
            closeFlagPopover()
        }

        timelineView.snapshot = snapshot
        timelineView.interactionBounds = controller.timelineBounds

        switch phase {
        case .idle:
            closeFlagPopover()
            scrollView.isHidden = true
            focusBorderView.isHidden = true
            emptyHostController.view.isHidden = false
            failedHostController.view.isHidden = true
            loadingHostController.view.isHidden = true
            loadingPillHostController.view.isHidden = true

        case .failed where snapshot == nil:
            closeFlagPopover()
            scrollView.isHidden = true
            focusBorderView.isHidden = true
            emptyHostController.view.isHidden = true
            failedHostController.rootView = TraceTimelineUnavailableView(
                reason: controller.errorPresentation?.reason
                    ?? String(localized: "The trace could not be opened."),
                openPanel: { ArkTraceWindowRouter.shared.presentOpenPanel() }
            )
            failedHostController.view.isHidden = false
            loadingHostController.view.isHidden = true
            loadingPillHostController.view.isHidden = true

        default:
            emptyHostController.view.isHidden = true
            failedHostController.view.isHidden = true

            let hasSnapshot = snapshot != nil
            scrollView.isHidden = !hasSnapshot
            if hasSnapshot {
                syncDocumentSize(for: snapshot!)
                controller.markTimelineDisplayed()
            } else {
                focusBorderView.isHidden = true
            }

            if case .loading(let stage) = phase {
                if hasSnapshot {
                    loadingHostController.view.isHidden = true
                    loadingPillHostController.rootView = TraceTimelineLoadingPillView(
                        stage: stage,
                        fraction: fraction,
                        cancel: { [weak controller] in controller?.cancel() }
                    )
                    loadingPillHostController.view.isHidden = false
                } else {
                    loadingPillHostController.view.isHidden = true
                    loadingHostController.rootView = TraceTimelineLoadingOverlayView(
                        stage: stage,
                        fraction: fraction,
                        fileName: fileName,
                        cancel: { [weak controller] in controller?.cancel() },
                        openPanel: { ArkTraceWindowRouter.shared.presentOpenPanel() }
                    )
                    loadingHostController.view.isHidden = false
                }
            } else {
                loadingHostController.view.isHidden = true
                loadingPillHostController.view.isHidden = true
            }
        }
    }

    private func syncOverlays() {
        timelineView.annotations = controller.annotations
        timelineView.selection = controller.selectedRange
        timelineView.selectedEventKey = controller.selectedEvent?.key
        timelineView.selectedEventLocation = controller.selectedEventLocation
    }

    // MARK: - Sizing & Vertical Scrolling

    @objc private func clipViewFrameDidChange(_ notification: Notification) {
        let clipSize = scrollView.contentView.bounds.size
        guard clipSize != lastClipSize else { return }
        lastClipSize = clipSize
        syncDocumentSizeIfNeeded()
    }

    private func syncDocumentSizeIfNeeded() {
        guard let snapshot = timelineView.snapshot else { return }
        syncDocumentSize(for: snapshot)
    }

    private static let rulerHeightPoints: Double = 22

    private func syncDocumentSize(for snapshot: TimelineSnapshot) {
        let clipSize = scrollView.contentView.bounds.size
        let tracksBottom = snapshot.tracks.last.map { $0.y + $0.height } ?? 0
        let contentWidth = max(420, snapshot.viewport.widthPoints)
        let contentHeight = max(360, tracksBottom + Self.rulerHeightPoints)
        let targetSize = CGSize(
            width: max(clipSize.width, CGFloat(contentWidth)),
            height: max(clipSize.height, CGFloat(contentHeight))
        )
        if abs(timelineView.frame.width - targetSize.width) >= 1
            || abs(timelineView.frame.height - targetSize.height) >= 1
        {
            timelineView.frame = NSRect(origin: .zero, size: targetSize)
        }
    }

    private func scrollTimelineVertically(to y: CGFloat) {
        let clipView = scrollView.contentView
        let maxY = max(0, timelineView.bounds.height - clipView.bounds.height)
        let clampedY = min(maxY, max(0, y))
        let targetOrigin = NSPoint(x: clipView.bounds.origin.x, y: clampedY)

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            clipView.setBoundsOrigin(targetOrigin)
            scrollView.reflectScrolledClipView(clipView)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clipView.animator().setBoundsOrigin(targetOrigin)
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
                }
            }
        }
    }

    // MARK: - Native NSPopover Flag Tag Editor

    private func presentFlagPopover(for hit: TimelineFlagHit) {
        closeFlagPopover()
        let sessionID = controller.annotationSessionID
        guard let flag = controller.annotations.flags.first(where: { $0.id == hit.id }) else {
            return
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.delegate = self

        let editor = FlagTagEditor(
            flag: flag,
            rename: { [weak self] label in
                guard let self, sessionID == self.controller.annotationSessionID else { return }
                self.controller.updateFlag(id: flag.id, label: label)
            },
            cycleColor: { [weak self] in
                guard let self, sessionID == self.controller.annotationSessionID else { return }
                let nextIndex = TimelineAnnotationColor.nextIndex(
                    after: self.controller.annotations.flags.first(where: { $0.id == flag.id })?.colorIndex
                        ?? flag.colorIndex
                )
                self.controller.updateFlag(id: flag.id, colorIndex: nextIndex)
            },
            remove: { [weak self] in
                guard let self, sessionID == self.controller.annotationSessionID else { return }
                self.controller.removeFlag(id: flag.id)
                self.closeFlagPopover()
            },
            dismiss: { [weak self] in
                self?.closeFlagPopover()
            }
        )

        let hosting = NSHostingController(rootView: editor)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        activeFlagPopover = popover
        editingFlagSessionID = sessionID

        let anchorRect =
            hit.marker.isEmpty
            ? NSRect(x: hit.marker.origin.x, y: hit.marker.origin.y, width: 12, height: 12)
            : hit.marker
        popover.show(relativeTo: anchorRect, of: timelineView, preferredEdge: .maxY)
    }

    private func closeFlagPopover() {
        activeFlagPopover?.performClose(nil)
        activeFlagPopover = nil
        editingFlagSessionID = nil
    }

    func popoverDidClose(_ notification: Notification) {
        if let popover = notification.object as? NSPopover, popover === activeFlagPopover {
            activeFlagPopover = nil
            editingFlagSessionID = nil
        }
    }
}

// MARK: - Focus Border & Stage Supporting Views

/// Non-hit-tested viewport focus ring drawn on the stationary scroll container
/// rather than the scrolling `TimelineNSView` document view.
@MainActor
private final class TimelineFocusBorderView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.borderWidth = 3
        updateBorderColor()
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderColor()
    }

    private func updateBorderColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
        }
    }
}

private struct TraceTimelineEmptyView: View {
    let openCapture: @MainActor () -> Void
    let openPanel: @MainActor () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Open a trace", systemImage: "waveform.path.ecg")
        } description: {
            Text("Open, drop, or choose a recent .htrace/.ftrace/.systrace file.")
        } actions: {
            HStack(spacing: 12) {
                Button("Capture Trace…", action: openCapture)
                    .buttonStyle(.borderedProminent)
                    .arktraceAccessibleTarget()
                Button("Open Trace…", action: openPanel)
                    .arktraceAccessibleTarget()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct TraceTimelineUnavailableView: View {
    let reason: String
    let openPanel: @MainActor () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Trace unavailable", systemImage: "exclamationmark.triangle")
        } description: {
            Text(reason)
        } actions: {
            Button("Open Trace…", action: openPanel)
                .arktraceAccessibleTarget()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct TraceTimelineLoadingOverlayView: View {
    let stage: TraceLoadingStage
    let fraction: Double?
    let fileName: String?
    let cancel: @MainActor () -> Void
    let openPanel: @MainActor () -> Void

    var body: some View {
        TraceLoadingPane(
            stage: stage,
            fraction: fraction,
            fileName: fileName,
            cancel: cancel,
            openPanel: openPanel
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct TraceTimelineLoadingPillView: View {
    let stage: TraceLoadingStage
    let fraction: Double?
    let cancel: @MainActor () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(
                fraction.map {
                    "\(stageLabel(stage)) · \(Int($0 * 100))%"
                } ?? stageLabel(stage)
            )
            .font(WorkbenchFont.tabularSecondary)
            Button("Cancel", action: cancel)
                .buttonStyle(.link)
                .font(WorkbenchFont.secondary)
                .arktraceAccessibleTarget()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.1), radius: 6, y: 2)
    }
}
