import ArkTraceAnalysis
import ArkTraceCore
import ArkTraceParser
import ArkTraceRendering
import ArkTraceRuntime
import Foundation
import OSLog
import Observation

/// Points-of-interest signposts for the app's cold-start and open chain.
/// Signposting writes to the in-memory os_log buffer only; it must never add
/// file or database I/O of its own (AT-PERF gate).
package struct TraceAppSignposts: Sendable {
    private let poster: OSSignposter

    public init(subsystem: String) {
        poster = OSSignposter(
            subsystem: subsystem,
            category: .pointsOfInterest
        )
    }

    public func event(_ name: StaticString) {
        poster.emitEvent(name)
    }
}

public enum TraceDocumentPhase: Hashable, Sendable {
    case idle
    case loading(TraceLoadingStage)
    case ready
    case failed
}

public enum TraceAppRecoveryAction: String, Hashable, Codable, Sendable {
    case retry
    case chooseAnotherFile
    case openCacheSettings
    case dismiss
}

public enum TraceAccessibilityPriority: String, Hashable, Codable, Sendable {
    case polite
    case urgent
}

/// Closed set of VoiceOver announcements.
///
/// Same reason as `TraceAppErrorTitle`: AppSupport is a library target, and
/// giving it a resource bundle would make SwiftPM's generated `Bundle.module`
/// accessor embed its build-machine path in the shipped binary. The message
/// therefore crosses the module boundary as a key plus its numeric argument,
/// and the App resolves it against the catalog (AT-APP-010).
public enum TraceAccessibilityMessage: Hashable, Codable, Sendable {
    case openingTrace
    case openingCancelled
    case traceClosed
    case traceCloseFailed
    case traceOpenFailed
    case operationFailed
    case rangeAnalysisComplete
    case traceLoadedWithoutTimedEvents
    case traceLoadedWithVisibleTracks(Int)
    case searchFoundResults(Int)
    case searchFoundAtLeastResults(Int)
    case error(TraceAppErrorTitle)

    public var localizationKey: String {
        switch self {
        case .openingTrace: "a11y.announce.openingTrace"
        case .openingCancelled: "a11y.announce.openingCancelled"
        case .traceClosed: "a11y.announce.traceClosed"
        case .traceCloseFailed: "a11y.announce.traceCloseFailed"
        case .traceOpenFailed: "a11y.announce.traceOpenFailed"
        case .operationFailed: "a11y.announce.operationFailed"
        case .rangeAnalysisComplete: "a11y.announce.rangeAnalysisComplete"
        case .traceLoadedWithoutTimedEvents: "a11y.announce.traceLoadedWithoutTimedEvents"
        case .traceLoadedWithVisibleTracks: "a11y.announce.traceLoadedWithVisibleTracks"
        case .searchFoundResults: "a11y.announce.searchFoundResults"
        case .searchFoundAtLeastResults: "a11y.announce.searchFoundAtLeastResults"
        case .error(let title): title.rawValue
        }
    }

    /// The single `%lld` argument the key expects, if any.
    public var countArgument: Int? {
        switch self {
        case .traceLoadedWithVisibleTracks(let value),
            .searchFoundResults(let value),
            .searchFoundAtLeastResults(let value):
            value
        default:
            nil
        }
    }

    public var sourceText: String {
        switch self {
        case .openingTrace: "Opening trace"
        case .openingCancelled: "Opening cancelled"
        case .traceClosed: "Trace closed"
        case .traceCloseFailed: "Trace close failed"
        case .traceOpenFailed: "Trace failed"
        case .operationFailed: "Operation failed"
        case .rangeAnalysisComplete: "Range analysis complete"
        case .traceLoadedWithoutTimedEvents: "Trace loaded, no timed events"
        case .traceLoadedWithVisibleTracks(let value): "Trace loaded, \(value) visible tracks"
        case .searchFoundResults(let value): "Search found \(value) results"
        case .searchFoundAtLeastResults(let value): "Search found at least \(value) results"
        case .error(let title): title.sourceText
        }
    }
}

public struct TraceAccessibilityAnnouncement: Hashable, Codable, Sendable {
    public let revision: UInt64
    public let kind: TraceAccessibilityMessage
    /// Source-language rendering. Kept so a caller that cannot localize still
    /// has something to say.
    public let message: String
    public let priority: TraceAccessibilityPriority

    public init(
        revision: UInt64,
        kind: TraceAccessibilityMessage,
        priority: TraceAccessibilityPriority
    ) {
        self.revision = revision
        self.kind = kind
        self.message = String(kind.sourceText.prefix(512))
        self.priority = priority
    }
}

/// A request to bring part of the timeline into view vertically.
///
/// The canvas is one tall document inside a scroll view, so "jump to these
/// lanes" is a scroll offset, and only the App can perform it. The controller
/// works out where the lanes are -- it is the side that knows both the track
/// list and the laid-out snapshot -- and hands over the y.
public struct TimelineScrollRequest: Hashable, Sendable {
    /// Monotonic, so asking twice for the same place still scrolls.
    public let id: UInt64
    /// Canvas y of the first lane, ruler included.
    public let y: Double

    public init(id: UInt64, y: Double) {
        self.id = id
        self.y = y
    }
}

public enum TraceViewerFocusRegion: String, Hashable, Sendable {
    case sidebar
    case search
    case timeline
    case inspector
    case errorRecovery
}

public enum TraceViewerFocusPolicy {
    /// Where the keyboard goes when the Inspector stops being on screen under
    /// it.
    ///
    /// The timeline, because that is the region the reader was working in and
    /// the one the Inspector describes. It used to be a disclosure control
    /// floating on the canvas; the control that brings the pane back now lives
    /// in the toolbar, where it is in the same place whichever edge the pane
    /// docks to -- and a toolbar item is not a focus region this policy can
    /// name.
    public static func afterInspectorVisibilityChange(
        current: TraceViewerFocusRegion?,
        inspectorVisible: Bool
    ) -> TraceViewerFocusRegion? {
        guard !inspectorVisible, current == .inspector else { return current }
        return .timeline
    }
}

public enum TraceViewerInspectorLayoutAction: Hashable, Sendable {
    case none
    case collapseAutomatically
    case expandAutomatically
}

/// Which edge of the detail area the Inspector is docked to.
///
/// The same choice Chrome DevTools offers, and for the same reason: a timeline
/// is wide and shallow, so beside the canvas the Inspector spends width the
/// analysis wants, while under it the Inspector spends height a stack of a few
/// dozen tracks can spare. Which of the two is right depends on the display and
/// on the question being asked, and neither belongs to the trace -- so this is
/// a preference of the viewer, not per-trace view state.
///
/// The reading and focus order (AT-APP-003) is unchanged by it: Sidebar,
/// Timeline, then Inspector, whether that last step is to the trailing side or
/// downwards.
public enum TraceInspectorDock: String, Hashable, Codable, Sendable, CaseIterable {
    case trailing
    case bottom
}

public enum TraceViewerLayoutPolicy {
    /// Below this, the canvas and the Inspector cannot both hold their minimum
    /// along the docked axis, and AT-APP-003 says which one gives way.
    ///
    /// Each number is that sum, not a round figure: trailing is the canvas'
    /// 420 points plus the pane's 250 plus the divider and window chrome
    /// between them; bottom is the canvas' 240 plus the pane's 160. The bottom
    /// dock therefore survives a much smaller window, which is most of why it
    /// exists.
    public static func minimumDetailExtent(for dock: TraceInspectorDock) -> Double {
        switch dock {
        case .trailing: 760
        case .bottom: 400
        }
    }

    public static func inspectorAction(
        detailWidth: Double,
        detailHeight: Double,
        dock: TraceInspectorDock,
        inspectorVisible: Bool,
        inspectorWasAutoCollapsed: Bool
    ) -> TraceViewerInspectorLayoutAction {
        // Both extents are checked, not just the docked one: a transient or
        // degenerate geometry -- a restoring window frame, a live resize --
        // must not move a pane the user did not ask to move.
        guard detailWidth.isFinite, detailHeight.isFinite,
            detailWidth > 0, detailHeight > 0
        else { return .none }
        let extent = dock == .trailing ? detailWidth : detailHeight
        if extent < minimumDetailExtent(for: dock) {
            return inspectorVisible ? .collapseAutomatically : .none
        }
        return !inspectorVisible && inspectorWasAutoCollapsed ? .expandAutomatically : .none
    }
}

/// Closed set of user-facing error titles.
///
/// AT-APP-008 asks for a localized title, but a library target cannot look one
/// up without gaining a resource bundle, and SwiftPM's generated
/// `Bundle.module` accessor embeds its build-machine path in the shipped
/// binary -- the reason `Package.swift` keeps the resource target out of the
/// production graph. So the title crosses the module boundary as a key, the
/// same shape `TraceAppRecoveryAction` already uses, and the App resolves it
/// against its own string catalog.
public enum TraceAppErrorTitle: String, Hashable, Codable, Sendable, CaseIterable {
    case traceCouldNotBeOpened = "error.title.traceCouldNotBeOpened"
    case bundledParserUnavailable = "error.title.bundledParserUnavailable"
    case cacheNeedsAttention = "error.title.cacheNeedsAttention"
    case openingCancelled = "error.title.openingCancelled"
    case couldNotFinish = "error.title.couldNotFinish"

    /// Source-language text. Used for the VoiceOver announcement AppSupport
    /// builds and as the fallback when no catalog entry is present.
    public var sourceText: String {
        switch self {
        case .traceCouldNotBeOpened: "Trace could not be opened"
        case .bundledParserUnavailable: "Bundled parser is unavailable"
        case .cacheNeedsAttention: "Trace cache needs attention"
        case .openingCancelled: "Opening was cancelled"
        case .couldNotFinish: "ArkTrace could not finish"
        }
    }
}

public struct TraceAppErrorPresentation: Hashable, Sendable {
    public let titleKey: TraceAppErrorTitle
    public let title: String
    public let reason: String
    public let recoveryAction: TraceAppRecoveryAction
    public let diagnostic: String

    public init(error: ArkTraceError) {
        switch error.code {
        case .traceFileUnreadable, .invalidArgument:
            titleKey = .traceCouldNotBeOpened
            recoveryAction = .chooseAnotherFile
        case .traceStreamerUnavailable, .traceStreamerIdentityMismatch:
            titleKey = .bundledParserUnavailable
            recoveryAction = .retry
        case .traceCacheCorrupt:
            titleKey = .cacheNeedsAttention
            recoveryAction = .openCacheSettings
        case .cancelled:
            titleKey = .openingCancelled
            recoveryAction = .dismiss
        default:
            titleKey = .couldNotFinish
            recoveryAction = error.retryable ? .retry : .dismiss
        }
        title = titleKey.sourceText
        reason = error.message
        let details = error.details.keys.sorted().prefix(16).map {
            "\($0)=\(String((error.details[$0] ?? "").prefix(128)))"
        }.joined(separator: ", ")
        diagnostic =
            "\(error.code.rawValue) · \(error.stage.rawValue)"
            + (details.isEmpty ? "" : " · \(details)")
    }
}

/// Top-level track organisation. CPU and CPU-counter lanes stay grouped by
/// kind because they are inherently cross-process — a CPU belongs to no one
/// process, so filing it under one would be a fiction. Everything owned by a
/// thread (its state lane, its named slices) or by a process (its counters) is
/// grouped by process instead, so one process's lanes sit together and collapse
/// together, which is what upstream's process → thread tree gives.
public enum TraceTrackGroupKind: String, Hashable, Codable, Sendable, CaseIterable {
    case cpu
    case cpuCounter
    case process
    /// Slices and threads with no owning process.
    case unattributed
}

public struct TraceTrackGroup: Hashable, Codable, Sendable, Identifiable {
    /// Stable across reloads and unique per group. `kind` alone cannot be the
    /// identity now that there is one group per process.
    public let id: String
    public let kind: TraceTrackGroupKind
    /// Set only on `.process` groups.
    public let processKey: ProcessKey?
    public let title: String
    public let capabilityAvailable: Bool
    public let truncated: Bool
    public var tracks: [TrackDescriptor]

    public init(
        id: String,
        kind: TraceTrackGroupKind,
        processKey: ProcessKey? = nil,
        title: String,
        capabilityAvailable: Bool,
        truncated: Bool,
        tracks: [TrackDescriptor]
    ) {
        self.id = id
        self.kind = kind
        self.processKey = processKey
        self.title = title
        self.capabilityAvailable = capabilityAvailable
        self.truncated = truncated
        self.tracks = tracks
    }

    public static func cpuGroupID() -> String { "cpu" }
    public static func cpuCounterGroupID() -> String { "cpu-counter" }
    public static func unattributedGroupID() -> String { "unattributed" }
    public static func processGroupID(_ key: ProcessKey) -> String {
        "process:\(key.ipid)"
    }
}

struct TraceOpenedDocument: Sendable {
    let repository: any TraceRepositoryProtocol
    let cacheHit: Bool
    let cacheMetadata: TraceCacheMetadata?
    /// Nil when this open has no cache entry, in which case view state stays
    /// session-scoped instead of failing.
    let viewStateAccess: TraceViewStateAccess?
    let close: @Sendable () async throws -> Void

    init(
        repository: any TraceRepositoryProtocol,
        cacheHit: Bool,
        cacheMetadata: TraceCacheMetadata?,
        viewStateStore: TraceViewStateStore? = nil,
        viewStateAccess: TraceViewStateAccess? = nil,
        close: @escaping @Sendable () async throws -> Void
    ) {
        self.repository = repository
        self.cacheHit = cacheHit
        self.cacheMetadata = cacheMetadata
        self.viewStateAccess = viewStateAccess ?? viewStateStore.map { TraceViewStateAccess(store: $0) }
        self.close = close
    }
}

typealias TraceDocumentOpener =
    @Sendable (
        _ source: URL,
        _ progress: @escaping TraceProgressHandler
    ) async throws -> TraceOpenedDocument

@MainActor
@Observable
public final class TraceDocumentController {
    public private(set) var phase: TraceDocumentPhase = .idle
    /// How far into the current loading stage the open has got, when that
    /// stage can say (parsing counts bytes, index creation counts indexes).
    /// Kept beside `phase` rather than inside it: the phase is a coarse state
    /// much of the app switches on, and a number that changes many times a
    /// second has no business in an enum that drives layout.
    public private(set) var loadingFraction: Double?
    public private(set) var sourceURL: URL?
    public private(set) var metadata: TraceMetadata?
    public private(set) var trackGroups: [TraceTrackGroup] = []
    public private(set) var snapshot: TimelineSnapshot? {
        didSet {
            inspectorByEventKeyCache = nil
        }
    }
    public private(set) var selectedEvent: TraceEventInspector?
    /// Where the selected event is, when it was resolved from a density band
    /// and so is not among the primitives the viewport drew. The canvas needs
    /// it to mark the selection; a selection made on a drawn event leaves it
    /// nil, because the canvas already knows where that one is.
    public private(set) var selectedEventLocation: TimelineEventLocation?
    /// Arguments of the selected slice, fetched on selection rather than with
    /// the snapshot: a viewport holds tens of thousands of slices and one
    /// query each would defeat the bounded-page design.
    public private(set) var selectedEventArguments: [TraceEventArgument] = []
    /// True when the set was longer than the Inspector's bound, so a partial
    /// list is never presented as the whole set.
    public private(set) var selectedEventArgumentsTruncated = false
    public private(set) var hoveredEvent: TraceEventInspector?
    public private(set) var selectedRange: TraceTimeRange?
    /// Flags and A/B marks the user placed. Session state, not query state:
    /// cleared when the document is replaced (AT-APP-002) and never written to
    /// analysis output.
    public private(set) var annotations = TimelineAnnotations()
    /// Session token for deferred annotation edits. Annotation IDs may be
    /// reused after open or reload, so editors must compare their captured
    /// token before applying an action to the current document. This is an
    /// action-time guard backed by the non-observable document generation.
    public var annotationSessionID: UInt64 { documentGeneration }
    /// Lanes the user pinned, in their arranged order. Ordered rather than a
    /// set because the point of pinning four lanes is to watch them side by
    /// side in a chosen order.
    public private(set) var favoriteTrackIDs: [TimelineTrackID] = []
    public private(set) var rangeAnalysis: TraceRangeAnalysis?
    /// Failure for the current selection. An ended request must not leave the
    /// range Inspector displaying progress, or publish into a newer selection.
    public private(set) var rangeAnalysisError: TraceAppErrorPresentation?
    public private(set) var searchResults = TraceSearchResults(items: [], truncated: false) {
        didSet {
            guard searchResults != oldValue else { return }
            searchSelectionIndex = nil
        }
    }
    /// Which result keyboard stepping is standing on, or `nil` before the
    /// first step. A new result set drops it: the index would otherwise point
    /// at a row from a previous query.
    public private(set) var searchSelectionIndex: Int?
    public private(set) var isSearching = false
    /// Live text of the toolbar search field. Owned here (not as view-local
    /// `@State`) so only the views that actually read it — the search field
    /// and the sidebar's results section — re-evaluate per keystroke, while
    /// the root layout and timeline chrome stay untouched.
    public var searchFieldText = ""
    /// Live text of the sidebar's process filter.
    ///
    /// A second search surface, deliberately: "which process is this" and
    /// "where does this happen" are different questions, and answering both
    /// from one field made the toolbar results a wall of processes whenever a
    /// name was also a slice name. This one narrows the lane tree and never
    /// leaves the sidebar; the toolbar field no longer matches processes at
    /// all (see ``search(_:)``).
    public var processFilterText = ""
    public private(set) var cacheInventory: TraceCacheInventory?
    /// The app never displays the raw report; it is observable state for the
    /// package (tests assert maintenance ran), so it stays off the public API.
    package private(set) var cacheMaintenanceReport: TraceCacheMaintenanceReport?
    public private(set) var recentDocuments: [TraceRecentDocument] = []
    public private(set) var errorPresentation: TraceAppErrorPresentation?
    public private(set) var canBackupViewState = false
    public private(set) var isBackingUpViewState = false
    public private(set) var viewStateBackup: TraceViewStateBackupPresentation?
    public private(set) var viewStateBackupError: TraceAppErrorPresentation?
    public private(set) var cacheHit = false
    public private(set) var accessibilityAnnouncement: TraceAccessibilityAnnouncement?
    public private(set) var timelineFocusRequestID: UInt64 = 0
    /// Bumped when the menu asks for the sidebar's process filter. A counter
    /// rather than a `Bool`: the answer to "focus it" is the same the second
    /// time it is asked, and a flag that has to be put back down invites the
    /// state where nobody put it back down.
    public private(set) var processFilterFocusRequestID: UInt64 = 0
    /// Bumped when the menu asks for the toolbar's search field.
    public private(set) var searchFocusRequestID: UInt64 = 0
    /// Where the timeline should scroll to next, or nil when nothing has been
    /// asked for. See ``revealTrackGroup(_:)``.
    public private(set) var timelineScrollRequest: TimelineScrollRequest?

    @ObservationIgnored private let opener: TraceDocumentOpener
    @ObservationIgnored private let maintenance: TraceCacheMaintenanceOperations?
    @ObservationIgnored private let recentStore: TraceRecentDocumentStore
    @ObservationIgnored private let signposts: TraceAppSignposts
    @ObservationIgnored private let loader = TimelineSnapshotLoader()
    @ObservationIgnored private var document: TraceOpenedDocument?
    @ObservationIgnored private var documentID: UInt64?
    @ObservationIgnored private var viewStateWriter: TraceViewStateWriteQueue?
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var backupTask: Task<Void, Never>?
    @ObservationIgnored private var viewportTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    @ObservationIgnored private var maintenanceTask: Task<Void, Never>?
    // A replaced task remains owned until it finishes. The current-task slots
    // above support UI cancellation; this set supports the product exit join.
    @ObservationIgnored private var ownedTasks: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextTaskID: UInt64 = 0
    @ObservationIgnored private var productShutdownRequested = false
    @ObservationIgnored private var productShutdownTask: Task<Void, any Error>?
    @ObservationIgnored private var pendingCleanupDocuments: [TraceOpenedDocument] = []
    @ObservationIgnored private var pendingCleanupError: (any Error)?
    /// Internal gate for proving that background housekeeping never gates Ready.
    @ObservationIgnored private let beforeCacheMaintenance: (@Sendable () async -> Void)?
    @ObservationIgnored private var documentGeneration: UInt64 = 0
    @ObservationIgnored private var viewportGeneration: UInt64 = 0
    @ObservationIgnored private var searchGeneration: UInt64 = 0
    @ObservationIgnored private var catalogThreads: [TraceThread] = []
    @ObservationIgnored private var pendingSelectionKey: EventKey?
    /// Monotonic annotation identity. A counter rather than a UUID so the ids
    /// a session produces are reproducible in tests.
    @ObservationIgnored private var nextAnnotationID = 1
    @ObservationIgnored private var argumentsTask: Task<Void, Never>?
    @ObservationIgnored private var densityResolutionTask: Task<Void, Never>?
    @ObservationIgnored private var scrollRequestGeneration: UInt64 = 0
    /// A group whose lanes were just made visible; its y is only knowable once
    /// the snapshot that contains them has been laid out.
    @ObservationIgnored private var pendingScrollGroupID: String?
    @ObservationIgnored private var announcementRevision: UInt64 = 0
    @ObservationIgnored private var firstWindowMarked = false
    @ObservationIgnored private var timelineDisplayMarked = false
    @ObservationIgnored private var inspectorByEventKeyCache: [EventKey: TraceEventInspector]?

    /// A viewport gesture arrives as a burst of wheel/trackpad samples. The
    /// canvas already transforms the previous immutable snapshot immediately,
    /// so starting a SQLite aggregate for every sample only creates work that
    /// the next sample cancels. One display-frame delay coalesces the burst while
    /// preserving the direct-manipulation frame already on screen.
    package static let viewportQueryCoalescingDelay: Duration = .milliseconds(16)
    package static let initialTimelineViewportHeight = 640.0

    public convenience init(
        bundleURL: URL = Bundle.main.bundleURL,
        recentStore: TraceRecentDocumentStore = TraceRecentDocumentStore()
    ) {
        self.init(
            configuration: .arkTrace(bundleURL: bundleURL),
            recentStore: recentStore
        )
    }

    /// Builds the shared document engine from a product-owned, fixed profile.
    /// Trace-open requests cannot change its parser, storage or preference
    /// namespace.
    public convenience init(configuration: TraceProductConfiguration) {
        self.init(
            configuration: configuration,
            recentStore: TraceRecentDocumentStore(key: configuration.recentDocumentsKey)
        )
    }

    public convenience init(
        configuration: TraceProductConfiguration,
        recentStore: TraceRecentDocumentStore
    ) {
        let cache = configuration.cacheDirectory
        let staging = configuration.stagingDirectory
        let maintenance = try? TraceCacheMaintenance(
            cacheDirectory: cache,
            stagingDirectory: staging
        )
        self.init(
            recentStore: recentStore,
            maintenance: maintenance,
            signposts: TraceAppSignposts(subsystem: configuration.signpostSubsystem),
            opener: { source, progress in
                let parser = try TraceBundledParserResolver(
                    configuration: configuration
                ).resolve()
                let session = try await TraceSession.open(
                    source: source,
                    parser: parser,
                    stagingDirectory: staging,
                    storagePolicy: .contentAddressed(cacheDirectory: cache),
                    progress: progress
                )
                let cacheMetadata = await session.cacheMetadata
                let viewStateStore = TraceViewStateStore(
                    cacheDirectory: cache, metadata: cacheMetadata
                )
                let viewStateAccess = viewStateStore.map {
                    TraceViewStateAccess(
                        store: $0,
                        backupDirectory: configuration.viewStateBackup?.backupDirectory
                    )
                }
                return TraceOpenedDocument(
                    repository: await session.repository,
                    cacheHit: await session.cacheHit,
                    cacheMetadata: cacheMetadata,
                    viewStateAccess: viewStateAccess,
                    close: { try await session.close() }
                )
            }
        )
    }

    convenience init(
        recentStore: TraceRecentDocumentStore,
        maintenance: TraceCacheMaintenance?,
        signposts: TraceAppSignposts = TraceAppSignposts(
            subsystem: ArkTraceAppDistribution.bundleIdentifier
        ),
        beforeCacheMaintenance: (@Sendable () async -> Void)? = nil,
        opener: @escaping TraceDocumentOpener
    ) {
        self.init(
            recentStore: recentStore,
            maintenanceOperations: maintenance.map(TraceCacheMaintenanceOperations.init),
            signposts: signposts,
            beforeCacheMaintenance: beforeCacheMaintenance,
            opener: opener
        )
    }

    init(
        recentStore: TraceRecentDocumentStore,
        maintenanceOperations: TraceCacheMaintenanceOperations?,
        signposts: TraceAppSignposts,
        beforeCacheMaintenance: (@Sendable () async -> Void)? = nil,
        opener: @escaping TraceDocumentOpener
    ) {
        self.recentStore = recentStore
        maintenance = maintenanceOperations
        self.signposts = signposts
        self.beforeCacheMaintenance = beforeCacheMaintenance
        self.opener = opener
        recentDocuments = recentStore.documents()
        signposts.event("AppModelReady")
    }

    /// Idempotent first-window mark, called from the root view's `onAppear`.
    public func markFirstWindowAppeared() {
        guard !firstWindowMarked else { return }
        firstWindowMarked = true
        signposts.event("FirstWindowAppeared")
    }

    /// Idempotent per-document hook, called when the timeline canvas for the
    /// current document first appears on screen. It records the display
    /// signpost and hands the keyboard to the canvas.
    ///
    /// The second half is not decoration. `W`/`A`/`S`/`D`, the arrows and the
    /// range keys are all first-responder keys on the timeline, so until
    /// something makes that view first responder they do nothing at all: a
    /// freshly opened trace answered no shortcut until it had been clicked
    /// once, which reads as the shortcuts being broken rather than as focus
    /// sitting somewhere else. Opening a trace is a request to work on it, and
    /// the timeline is what one works on.
    public func markTimelineDisplayed() {
        guard !timelineDisplayMarked else { return }
        timelineDisplayMarked = true
        signposts.event("FirstTimelineDisplayed")
        timelineFocusRequestID &+= 1
    }

    deinit {
        let closing = document
        let writer = viewStateWriter
        openTask?.cancel()
        backupTask?.cancel()
        viewportTask?.cancel()
        searchTask?.cancel()
        analysisTask?.cancel()
        maintenanceTask?.cancel()
        argumentsTask?.cancel()
        densityResolutionTask?.cancel()
        for task in ownedTasks.values { task.cancel() }
        if let closing {
            Task {
                try? await writer?.flush()
                try? await closing.close()
            }
        }
    }

    public func open(_ url: URL) {
        guard !productShutdownRequested else { return }
        signposts.event("OpenRequested")
        cancelOutstandingWork()
        documentGeneration &+= 1
        let generation = documentGeneration
        clearViewerStateForReplacement()
        timelineDisplayMarked = false
        sourceURL = url.standardizedFileURL
        phase = .loading(.preparing)
        loadingFraction = nil
        errorPresentation = nil
        announce(.openingTrace)
        openTask = ownedTask { [weak self] in
            await self?.performOpen(url.standardizedFileURL, generation: generation)
        }
    }

    public func reload() {
        guard let sourceURL else { return }
        open(sourceURL)
    }

    /// Hides the current error without closing or replacing the document.
    public func dismissError() {
        errorPresentation = nil
    }

    /// Flush owned edits before taking the local backup snapshot. This busy
    /// barrier serializes local persistence and backup, without rebuilding a
    /// sidecar from the viewer's normalized favorite array.
    public func backupViewState(sessionID: UInt64) {
        guard !productShutdownRequested, sessionID == documentGeneration, phase == .ready, canBackupViewState,
            !isBackingUpViewState,
            let access = document?.viewStateAccess
        else { return }
        let generation = documentGeneration, writer = viewStateWriter
        isBackingUpViewState = true
        viewStateBackup = nil
        viewStateBackupError = nil
        backupTask = ownedTask { [weak self] in
            guard let self else { return }
            defer {
                if generation == self.documentGeneration {
                    self.isBackingUpViewState = false
                    self.backupTask = nil
                }
            }
            do {
                try await writer?.flush()
                try Task.checkCancellation()
                let report = try await access.backupSnapshot()
                guard generation == self.documentGeneration, !Task.isCancelled else { return }
                self.viewStateBackup = report
            } catch {
                guard generation == self.documentGeneration, !Task.isCancelled else { return }
                self.viewStateBackupError = TraceAppErrorPresentation(error: Self.typed(error, stage: .querying))
                self.presentNonfatal(error, generation: generation)
            }
        }
    }
    public func cancelViewStateBackup(sessionID: UInt64) {
        guard sessionID == documentGeneration else { return }
        backupTask?.cancel()
    }

    public func cancel() {
        guard !productShutdownRequested else { return }
        cancelOutstandingWork()
        documentGeneration &+= 1
        viewStateBackup = nil
        viewStateBackupError = nil
        canBackupViewState = false
        isBackingUpViewState = false
        phase = sourceURL == nil ? .idle : .loading(.cancelled)
        announce(.openingCancelled)
    }

    public func close() async {
        guard !productShutdownRequested else { return }
        await ownedTask { [self] in await closeDocument() }.value
    }

    private func closeDocument() async {
        cancelOutstandingWork()
        documentGeneration &+= 1
        viewStateBackup = nil
        viewStateBackupError = nil
        canBackupViewState = false
        isBackingUpViewState = false
        let generation = documentGeneration
        let closing = document
        let closingID = documentID
        let writer = viewStateWriter
        viewStateWriter = nil
        do {
            try await Self.flushAndClose(writer, document: closing)
            if documentID == closingID {
                document = nil
                documentID = nil
            }
            guard generation == documentGeneration else { return }
            document = nil
            viewStateWriter = nil
            resetDocumentState()
            announce(.traceClosed)
        } catch {
            if productShutdownRequested || generation != documentGeneration { rememberCleanupFailure(error) }
            guard generation == documentGeneration else { return }
            let typed = Self.typed(error, stage: .openingDatabase)
            errorPresentation = TraceAppErrorPresentation(error: typed)
            phase = .failed
            announce(errorAnnouncement(fallback: .traceCloseFailed), priority: .urgent)
        }
    }

    /// Stops admission and joins every owned operation, including replaced
    /// opens, before saving and releasing the document. The product owner must
    /// await this barrier before completing app termination.
    /// Caller cancellation does not abandon cleanup. A failed barrier can be
    /// retried, while admission remains closed.
    public func closeForProductShutdown() async throws {
        if let productShutdownTask { return try await productShutdownTask.value }
        productShutdownRequested = true
        documentGeneration &+= 1
        let tasks = Array(ownedTasks.values)
        cancelOutstandingWork()
        maintenanceTask?.cancel()
        for task in tasks { task.cancel() }
        let task = Task { [self] in
            defer { productShutdownTask = nil }
            for task in tasks { await task.value }
            var failure = pendingCleanupError
            pendingCleanupError = nil
            let residuals = pendingCleanupDocuments
            pendingCleanupDocuments = []
            for residual in residuals {
                do { try await residual.close() } catch {
                    pendingCleanupDocuments.append(residual)
                    failure = error
                }
            }
            var persistenceError: (any Error)?
            do {
                try await viewStateWriter?.flush()
                viewStateWriter = nil
            } catch { persistenceError = error }
            do {
                if let document { try await document.close() }
                document = nil
                documentID = nil
            } catch { failure = error }
            if failure == nil { failure = persistenceError }
            if let failure {
                errorPresentation = TraceAppErrorPresentation(error: Self.typed(failure, stage: .openingDatabase))
                phase = .failed
                announce(errorAnnouncement(fallback: .traceCloseFailed), priority: .urgent)
                throw failure
            }
            document = nil
            viewStateWriter = nil
            resetDocumentState()
            announce(.traceClosed)
        }
        productShutdownTask = task
        try await task.value
    }

    /// Captures the currently owned operations for semantic regression tests.
    /// Waiting neither cancels them nor changes the document generation. The
    /// caller captures this before replacing a document and bounds its gates.
    package func ownedOperationsCompletionForTesting() -> @Sendable () async -> Void {
        let tasks = Array(ownedTasks.values)
        return { for task in tasks { await task.value } }
    }

    private func ownedTask(_ operation: @escaping @MainActor @Sendable () async -> Void) -> Task<Void, Never> {
        let id = nextTaskID
        nextTaskID &+= 1
        let task = Task { [weak self] in
            defer { self?.ownedTasks.removeValue(forKey: id) }
            await operation()
        }
        ownedTasks[id] = task
        return task
    }

    private func rememberCleanupFailure(_ error: any Error) {
        if (error as? ArkTraceError)?.isOwnershipCleanupFailure == true, pendingCleanupError == nil {
            pendingCleanupError = error
        }
    }

    private func closeUnpublishedDocument(_ opened: TraceOpenedDocument) async -> (any Error)? {
        do {
            try await opened.close()
            return nil
        } catch {
            pendingCleanupDocuments.append(opened)
            if pendingCleanupError == nil { pendingCleanupError = error }
            return error
        }
    }

    /// A failed save remains visible, but cannot prevent native lease cleanup.
    /// Cleanup failure takes priority so the caller can retry that barrier.
    private static func flushAndClose(_ writer: TraceViewStateWriteQueue?, document: TraceOpenedDocument?) async throws
    {
        var persistenceError: (any Error)?
        do { try await writer?.flush() } catch { persistenceError = error }
        if let document { try await document.close() }
        if let persistenceError { throw persistenceError }
    }

    /// Re-reads the recent list from its bookmarks.
    ///
    /// The list is otherwise only rebuilt when a trace opens, so a file
    /// deleted in Finder while ArkTrace sat in the background would keep
    /// showing as openable. The app calls this when it comes back to the
    /// front.
    public func refreshRecentDocuments() {
        let refreshed = recentStore.documents()
        guard refreshed != recentDocuments else { return }
        recentDocuments = refreshed
    }

    /// Drops one entry from the recent list. Nothing on disk is touched: this
    /// is the user tidying their own shortcut list, most often after the
    /// trace behind an entry is gone.
    public func removeRecentDocument(_ document: TraceRecentDocument) {
        recentStore.remove(document.url)
        recentDocuments = recentStore.documents()
    }

    /// Brings a sidebar group's lanes into view: the name of a process is the
    /// obvious thing to press when you want to look at that process, and until
    /// now it only opened a list.
    ///
    /// Lanes that are hidden are shown first -- jumping to something that is
    /// not drawn is not a jump -- and because their y exists only once they are
    /// in a laid-out snapshot, the scroll waits for that snapshot rather than
    /// guessing an offset.
    public func revealTrackGroup(_ groupID: String) {
        guard let index = trackGroups.firstIndex(where: { $0.id == groupID }),
            !trackGroups[index].tracks.isEmpty
        else { return }
        guard trackGroups[index].tracks.allSatisfy(\.isCollapsed) else {
            publishScrollTarget(for: groupID)
            return
        }
        for trackIndex in trackGroups[index].tracks.indices {
            let track = trackGroups[index].tracks[trackIndex]
            // Revealing a hidden lane must not silently re-expand a call stack
            // the user chose to flatten.
            trackGroups[index].tracks[trackIndex] = TrackDescriptor(
                title: track.title, source: track.source, isCollapsed: false,
                showsNestedDepth: track.showsNestedDepth
            )
        }
        pendingScrollGroupID = groupID
        scheduleSnapshot(preference: .automatic)
    }

    private func publishScrollTarget(for groupID: String) {
        guard let group = trackGroups.first(where: { $0.id == groupID }),
            let snapshot
        else { return }
        let ids = Set(group.tracks.map(\.id))
        guard let lane = snapshot.tracks.first(where: { ids.contains($0.descriptor.id) })
        else { return }
        scrollRequestGeneration &+= 1
        timelineScrollRequest = TimelineScrollRequest(
            id: scrollRequestGeneration,
            y: Double(TimelineGeometry.rulerHeight) + lane.y
        )
    }

    public func toggleTrack(_ id: TimelineTrackID) {
        updateTrack(id) { current in
            TrackDescriptor(
                title: current.title,
                source: current.source,
                isCollapsed: !current.isCollapsed,
                showsNestedDepth: current.showsNestedDepth
            )
        }
    }

    /// Flattens or restores a track's call-depth rows. Separate from
    /// ``toggleTrack(_:)``: hiding a lane and flattening its call stack are
    /// different requests. Flattening only changes the rendered layout — the
    /// session keeps every slice and expanding restores them.
    public func toggleTrackDepth(_ id: TimelineTrackID) {
        updateTrack(id) { current in
            TrackDescriptor(
                title: current.title,
                source: current.source,
                isCollapsed: current.isCollapsed,
                showsNestedDepth: !current.showsNestedDepth
            )
        }
    }

    private func updateTrack(
        _ id: TimelineTrackID,
        _ transform: (TrackDescriptor) -> TrackDescriptor
    ) {
        for groupIndex in trackGroups.indices {
            guard
                let trackIndex = trackGroups[groupIndex].tracks.firstIndex(where: {
                    $0.id == id
                })
            else { continue }
            trackGroups[groupIndex].tracks[trackIndex] = transform(
                trackGroups[groupIndex].tracks[trackIndex]
            )
            scheduleSnapshot(preference: .automatic)
            return
        }
    }

    public func selectEvent(_ key: EventKey?) {
        densityResolutionTask?.cancel()
        pendingSelectionKey = nil
        selectedEventLocation = nil
        selectedEvent = key.flatMap { inspector(for: $0) }
        if key != nil { selectRange(nil) }
        loadArguments(for: key)
    }

    /// Selects the real event under a press on a density band.
    ///
    /// A band summarizes a bucket and names no event, so there is nothing for
    /// ``selectEvent(_:)`` to look up in the snapshot: the press has to be
    /// resolved against the store first. That is one bounded query away from
    /// the press (see ``TimelineSnapshotLoader/resolveEvent(_:track:deadline:repository:)``),
    /// which is what makes the dense part of a capture -- the part where every
    /// track is drawn as bands -- inspectable at all, instead of only after
    /// zooming in far enough for detail primitives to appear.
    ///
    /// The result is dropped if the document or the viewport moved on while it
    /// was in flight, on the same generation rule every other query here
    /// follows (AT-LOD-005).
    public func selectDensityBand(_ hit: TimelineDensityHit) {
        guard !productShutdownRequested else { return }
        densityResolutionTask?.cancel()
        guard let repository = document?.repository,
            let track = trackGroups.flatMap(\.tracks).first(where: {
                $0.id == hit.trackID
            })
        else { return }
        let documentGeneration = documentGeneration
        let viewportGeneration = viewportGeneration
        let loader = loader
        densityResolutionTask = ownedTask { [weak self] in
            let resolved = try? await loader.resolveEvent(
                hit,
                track: track,
                deadline: ContinuousClock.now.advanced(by: .seconds(5)),
                repository: repository
            )
            guard let resolved, !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                    self.documentGeneration == documentGeneration,
                    self.viewportGeneration == viewportGeneration
                else { return }
                self.pendingSelectionKey = nil
                self.selectedEvent = resolved
                self.selectedEventLocation = TimelineEventLocation(
                    trackID: hit.trackID, range: resolved.range
                )
                self.selectRange(nil)
                self.loadArguments(for: resolved.key)
            }
        }
    }

    /// Looks up the selected slice's arguments. A trace without an `args` table
    /// simply yields none — the Inspector then shows no section at all rather
    /// than an empty one or an error (AT-DB-004 optional capability).
    private func loadArguments(for key: EventKey?) {
        guard !productShutdownRequested else { return }
        argumentsTask?.cancel()
        selectedEventArguments = []
        selectedEventArgumentsTruncated = false
        guard let key, key.table == .callstack,
            let event = selectedEvent, event.key == key,
            let repository = document?.repository
        else { return }
        let generation = documentGeneration
        argumentsTask = ownedTask { [weak self] in
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            // Resolve only this event's argsetid, keeping it out of the covering
            // viewport query (DESIGN §14.2.4).
            guard !Task.isCancelled,
                let lookup = try? SelectedEventArgumentLookup(event: event, deadline: deadline),
                let slices = try? await repository.slices(lookup.sliceQuery),
                lookup.allowsPublication(now: .now, isCancelled: Task.isCancelled),
                let argSetID = slices.items.first?.argSetID,
                let query = try? lookup.argumentsQuery(argSetID: argSetID),
                let page = try? await repository.arguments(query)
            else { return }
            guard let self,
                lookup.allowsPublication(now: .now, isCancelled: Task.isCancelled),
                generation == self.documentGeneration,
                self.selectedEvent?.key == key
            else { return }
            self.selectedEventArguments = page.items
            self.selectedEventArgumentsTruncated = page.truncated
        }
    }

    public func hoverEvent(_ key: EventKey?) {
        let value = key.flatMap { inspector(for: $0) }
        guard value != hoveredEvent else { return }
        hoveredEvent = value
    }

    public func selectRange(_ range: TraceTimeRange?) {
        guard !productShutdownRequested else { return }
        analysisTask?.cancel()
        if let previousError = rangeAnalysisError, errorPresentation == previousError {
            errorPresentation = nil
        }
        selectedRange = range
        rangeAnalysis = nil
        rangeAnalysisError = nil
        guard let range, let repository = document?.repository else { return }
        let generation = documentGeneration
        analysisTask = ownedTask { [weak self] in
            do {
                // Dragging may update the selection every frame. Debounce the
                // Store/Analysis work while keeping the canvas interaction synchronous.
                try await Task.sleep(for: .milliseconds(150))
                let value = try await TraceRangeAnalysisEngine(repository: repository).analyze(
                    TraceRangeAnalysisRequest(range: range)
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.documentGeneration == generation,
                        self.selectedRange == range
                    else { return }
                    self.rangeAnalysis = value
                    self.announce(.rangeAnalysisComplete)
                }
            } catch {
                guard !Task.isCancelled, let self,
                    self.documentGeneration == generation,
                    self.selectedRange == range
                else { return }
                let typed = Self.typed(error, stage: .analyzing)
                guard typed.code != .cancelled else { return }
                self.rangeAnalysisError = TraceAppErrorPresentation(error: typed)
                self.presentNonfatal(typed, generation: generation)
            }
        }
    }

    /// The lane tree as the sidebar shows it: every group while the filter is
    /// empty, otherwise the groups whose title contains the filter text.
    ///
    /// Matching the title is matching what the reader is looking at. A process
    /// group is titled `name [pid]`, so one case-insensitive contains-match
    /// covers the two things the filter promises -- the process name and its
    /// PID -- and nothing can quietly join in behind them.
    public func filteredTrackGroups() -> [TraceTrackGroup] {
        let needle = processFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return trackGroups }
        return trackGroups.filter {
            $0.title.range(of: needle, options: [.caseInsensitive]) != nil
        }
    }

    /// True when the lane tree is a bounded view of the trace: the thread or
    /// series directory it was built from hit its limit, so some lanes are not
    /// listed at all. The sidebar has to say so once -- a filter that cannot
    /// see everything must not look like it can.
    public var trackListTruncated: Bool {
        trackGroups.contains { $0.truncated }
    }

    /// Opens the sidebar's process filter and puts the keyboard in it.
    public func focusProcessFilter() {
        processFilterFocusRequestID &+= 1
    }

    /// Puts the keyboard in the toolbar's search field.
    public func focusTraceSearch() {
        searchFocusRequestID &+= 1
    }

    /// Announces how many processes the filter is showing.
    ///
    /// Called when the field is submitted rather than per keystroke: an
    /// announcement on every character interrupts the typing it is describing,
    /// and AT-APP-011 asks for merged notifications, not a running commentary.
    public func announceProcessFilterResults() {
        announce(.searchFoundResults(filteredTrackGroups().count))
    }

    public func search(_ text: String) {
        guard !productShutdownRequested else { return }
        searchTask?.cancel()
        searchGeneration &+= 1
        let generation = searchGeneration
        let documentGeneration = self.documentGeneration
        guard !text.isEmpty, let repository = document?.repository else {
            searchResults = TraceSearchResults(items: [], truncated: false)
            isSearching = false
            return
        }
        isSearching = true
        searchTask = ownedTask { [weak self] in
            do {
                let result = try await TraceViewerSearchEngine(repository: repository).search(
                    // Processes belong to the sidebar's filter now. Leaving
                    // them here too would put the same process in two lists
                    // and crowd out the events this field exists to find.
                    TraceViewerSearchRequest(text: text, domains: [.thread, .slice])
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.searchGeneration == generation else { return }
                    self.searchResults = result
                    self.isSearching = false
                    self.announce(
                        result.truncated
                            ? .searchFoundAtLeastResults(result.items.count)
                            : .searchFoundResults(result.items.count)
                    )
                }
            } catch {
                await MainActor.run {
                    guard let self, self.searchGeneration == generation else { return }
                    self.isSearching = false
                }
                self?.presentNonfatal(error, generation: documentGeneration)
            }
        }
    }

    /// Walks the result list one row at a time, revealing as it goes.
    ///
    /// Deliberately does *not* move keyboard focus: stepping is only usable if
    /// the next press lands in the same list, so the timeline is updated
    /// underneath while focus stays where the user is typing (AT-APP-009).
    /// ``activateSearchResult()`` is the separate, explicit "go there" step.
    @discardableResult
    public func stepSearchResult(by delta: Int) -> Bool {
        let items = searchResults.items
        guard !items.isEmpty, delta != 0 else { return false }
        let target: Int
        if let searchSelectionIndex {
            target = searchSelectionIndex + delta
            // Stops at the ends rather than wrapping: a wrap in a truncated
            // result list reads as "there is more" when there is not.
            guard items.indices.contains(target) else { return false }
        } else {
            target = delta > 0 ? 0 : items.count - 1
        }
        searchSelectionIndex = target
        reveal(items[target], movesFocus: false)
        return true
    }

    /// Commits the stepped-to result. Same reveal, but focus follows to the
    /// timeline, which is where the user is going next.
    @discardableResult
    public func activateSearchResult() -> Bool {
        guard let searchSelectionIndex,
            searchResults.items.indices.contains(searchSelectionIndex)
        else { return false }
        reveal(searchResults.items[searchSelectionIndex])
        return true
    }

    /// Selects a row without revealing it, so pointer selection and keyboard
    /// stepping share one cursor.
    public func selectSearchResult(at index: Int) {
        guard searchResults.items.indices.contains(index) else { return }
        searchSelectionIndex = index
    }

    public func reveal(_ result: TraceSearchResult) {
        reveal(result, movesFocus: true)
    }

    private func reveal(_ result: TraceSearchResult, movesFocus: Bool) {
        switch result.kind {
        case .process:
            let threadKeys = Set(
                catalogThreads.filter { $0.processKey == result.processKey }.map(\.key)
            )
            expandTracks(threadKeys: threadKeys)
        case .thread:
            if let threadKey = result.threadKey {
                admitThreadTracks(threadKey: threadKey, title: result.title)
            }
            expandTracks(threadKeys: result.threadKey.map { [$0] } ?? [])
        case .slice:
            admitNamedSliceTrack(threadKey: result.threadKey, title: result.title)
            expandTracks(threadKeys: result.threadKey.map { [$0] } ?? [])
            pendingSelectionKey = result.eventKey
        }
        if let range = result.range { revealRange(range) }
        if movesFocus { timelineFocusRequestID &+= 1 }
        scheduleSnapshot(preference: result.eventKey == nil ? .automatic : .detail)
    }

    /// Jumps from a slice-name row to that name's first occurrence in the
    /// selected range. Deliberately builds a `TraceSearchResult` and goes
    /// through ``reveal(_:)`` rather than adding a second reveal path — track
    /// admission, expansion, range framing and focus already live there.
    public func revealSliceAggregate(_ aggregate: TraceSliceNameAggregate) {
        reveal(
            TraceSearchResult(
                kind: .slice,
                title: aggregate.name,
                subtitle: nil,
                processKey: nil,
                threadKey: aggregate.firstThreadKey,
                eventKey: aggregate.firstEventKey,
                range: aggregate.firstRange
            )
        )
    }

    // MARK: - Annotations

    /// Places a flag at `timestampNs`. Colours cycle so consecutive flags stay
    /// distinguishable without asking the user to pick one.
    @discardableResult
    public func addFlag(atNs timestampNs: Int64, label: String? = nil) -> TimelineFlag? {
        guard !productShutdownRequested, !isBackingUpViewState else { return nil }
        guard let bounds = try? traceBounds() else { return nil }
        let clamped = min(max(timestampNs, bounds.startNs), bounds.endNs)
        let flag = TimelineFlag(
            id: allocateAnnotationID(),
            timestampNs: clamped,
            label: label ?? "Flag \(annotations.flags.count + 1)",
            colorIndex: annotations.flags.count
        )
        annotations.flags.append(flag)
        persistViewState()
        return flag
    }

    public func updateFlag(id: Int, label: String? = nil, colorIndex: Int? = nil) {
        guard !productShutdownRequested, !isBackingUpViewState else { return }
        guard let index = annotations.flags.firstIndex(where: { $0.id == id }) else {
            return
        }
        if let label { annotations.flags[index].label = label }
        if let colorIndex { annotations.flags[index].colorIndex = colorIndex }
        persistViewState()
    }

    public func removeFlag(id: Int) {
        guard !productShutdownRequested, !isBackingUpViewState else { return }
        annotations.flags.removeAll { $0.id == id }
        persistViewState()
    }

    /// Turns the current selection — a dragged range, or the selected event's
    /// own extent — into a mark. Upstream's `m` keeps only the latest transient
    /// mark; `Shift+m` accumulates.
    @discardableResult
    public func addMark(isPersistent: Bool, label: String? = nil) -> TimelineMark? {
        guard !productShutdownRequested, !isBackingUpViewState else { return nil }
        let range = selectedRange ?? selectedEvent.map(\.range)
        guard let range, range.startNs < range.endNs else { return nil }
        if !isPersistent { annotations.marks.removeAll { !$0.isPersistent } }
        let mark = TimelineMark(
            id: allocateAnnotationID(),
            range: range,
            label: label ?? (isPersistent ? "Mark \(annotations.marks.count + 1)" : "Mark"),
            colorIndex: annotations.marks.count,
            isPersistent: isPersistent
        )
        annotations.marks.append(mark)
        persistViewState()
        return mark
    }

    public func updateMark(id: Int, label: String? = nil, colorIndex: Int? = nil) {
        guard !productShutdownRequested, !isBackingUpViewState else { return }
        guard let index = annotations.marks.firstIndex(where: { $0.id == id }) else {
            return
        }
        if let label { annotations.marks[index].label = label }
        if let colorIndex { annotations.marks[index].colorIndex = colorIndex }
        persistViewState()
    }

    public func removeMark(id: Int) {
        guard !productShutdownRequested, !isBackingUpViewState else { return }
        annotations.marks.removeAll { $0.id == id }
        persistViewState()
    }

    /// IO runs outside MainActor. The queue retains only the active and latest
    /// snapshots and begins immediately; document close/replacement drains it.
    private func persistViewState() {
        guard !productShutdownRequested else { return }
        viewStateWriter?.submit(
            TraceViewStateStore.Restored(
                annotations: annotations, favoriteTrackIDs: favoriteTrackIDs))
    }

    private func allocateAnnotationID() -> Int {
        let used = Set(annotations.flags.map(\.id) + annotations.marks.map(\.id))
        while used.contains(nextAnnotationID) { nextAnnotationID = nextAnnotationID == .max ? 1 : nextAnnotationID + 1 }
        let result = nextAnnotationID
        nextAnnotationID = result == .max ? 1 : result + 1
        return result
    }

    // MARK: - Favourite tracks

    public func isFavorite(_ id: TimelineTrackID) -> Bool {
        favoriteTrackIDs.contains(id)
    }

    /// Pins or unpins a lane. Pinning also makes it visible — pinning a hidden
    /// lane and then not seeing it would be a trap.
    public func toggleFavorite(_ id: TimelineTrackID) {
        guard !productShutdownRequested, !isBackingUpViewState else { return }
        if favoriteTrackIDs.contains(id) {
            favoriteTrackIDs.removeAll { $0 == id }
        } else {
            guard favoriteTracks().count < Self.maximumFavoriteTracks else { return }
            favoriteTrackIDs.append(id)
            updateTrack(id) { current in
                TrackDescriptor(
                    title: current.title,
                    source: current.source,
                    isCollapsed: false,
                    showsNestedDepth: current.showsNestedDepth
                )
            }
        }
        persistViewState()
    }

    /// Reorders the pinned set. Upstream lets the user drag pinned rows; the
    /// order is the whole point of pinning several at once.
    public func moveFavorite(from source: Int, to destination: Int) {
        guard !productShutdownRequested, !isBackingUpViewState else { return }
        let visible = favoriteTracks().map(\.id)
        guard visible.indices.contains(source), (0...visible.count).contains(destination)
        else { return }
        let id = visible[source]
        let count = favoriteTrackIDs.count { $0 == id }
        favoriteTrackIDs.removeAll { $0 == id }
        var reordered = visible
        reordered.remove(at: source)
        let index = destination > source ? destination - 1 : destination
        let target = reordered.indices.contains(index) ? favoriteTrackIDs.firstIndex(of: reordered[index]) : nil
        favoriteTrackIDs.insert(contentsOf: repeatElement(id, count: count), at: target ?? favoriteTrackIDs.count)
        persistViewState()
    }

    /// The pinned descriptors, in pinned order, skipping ids the current trace
    /// no longer has.
    public func favoriteTracks() -> [TrackDescriptor] {
        let byID = Dictionary(
            trackGroups.flatMap(\.tracks).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var seen = Set<TimelineTrackID>()
        return Array(
            favoriteTrackIDs.compactMap { id -> TrackDescriptor? in
                guard let track = byID[id], seen.insert(id).inserted else { return nil }
                return track
            }.prefix(Self.maximumFavoriteTracks))
    }

    /// A pinned area only helps while it stays scannable; past this it is just
    /// a second copy of the sidebar.
    static let maximumFavoriteTracks = 12

    /// Reveals a specific trace-relative time range (such as a flag's instant or
    /// a saved mark interval) and hands keyboard focus to the timeline.
    public func revealTimeRange(_ range: TraceTimeRange) {
        revealRange(range)
        timelineFocusRequestID &+= 1
    }

    public func handleAnnotationCommand(_ command: TimelineAnnotationCommand) {
        guard let viewport = snapshot?.viewport else { return }
        let anchor = viewport.range.startNs + viewport.range.durationNs / 2
        switch command {
        case .createMark(let isPersistent):
            addMark(isPersistent: isPersistent)
        case .nextFlag:
            annotations.flag(after: anchor).map { revealRange($0.pointRange) }
        case .previousFlag:
            annotations.flag(before: anchor).map { revealRange($0.pointRange) }
        case .nextMark:
            annotations.mark(after: anchor).map { revealRange($0.range) }
        case .previousMark:
            annotations.mark(before: anchor).map { revealRange($0.range) }
        case .scrollNearestFlagIntoView:
            // Bare `,`/`.` upstream: bring the closest flag back on screen
            // without treating it as "move to the next one".
            let nearest = annotations.orderedFlags.min {
                abs($0.timestampNs - anchor) < abs($1.timestampNs - anchor)
            }
            guard let nearest,
                nearest.timestampNs < viewport.range.startNs
                    || nearest.timestampNs > viewport.range.endNs
            else { return }
            revealRange(nearest.pointRange)
        }
    }

    public func handleViewportIntent(_ intent: TimelineViewportIntent) {
        guard let bounds = try? traceBounds() else { return }
        do {
            let range: TraceTimeRange
            switch intent {
            case .panPoints(let points, let sourceViewport):
                let delta = sourceViewport.nanosecondDelta(forPoints: points)
                range = try TimelineInteraction.pan(
                    range: sourceViewport.range, deltaNs: delta, within: bounds
                )
                setViewport(range, basedOn: sourceViewport)
            case .zoom(let anchor, let scale, let sourceViewport):
                range = try TimelineInteraction.zoom(
                    range: sourceViewport.range,
                    anchorNs: anchor,
                    scale: scale,
                    within: bounds
                )
                setViewport(range, basedOn: sourceViewport)
            }
        } catch {
            presentNonfatal(error, generation: documentGeneration)
        }
    }

    /// Updates only the vertical data window. AppKit performs the actual
    /// scroll immediately; this schedules a coalesced snapshot so repository
    /// work follows the lanes in the clip view instead of every expanded lane.
    public func updateTimelineVisibleRegion(
        verticalOffsetPoints: Double,
        heightPoints: Double
    ) {
        guard verticalOffsetPoints.isFinite, heightPoints.isFinite,
            verticalOffsetPoints >= 0, heightPoints > 0,
            let old = snapshot?.viewport
        else { return }
        guard
            abs(old.verticalOffsetPoints - verticalOffsetPoints) >= 1
                || abs(old.heightPoints - heightPoints) >= 1
        else { return }
        do {
            let viewport = try TimelineViewport(
                range: old.range,
                widthPoints: old.widthPoints,
                heightPoints: heightPoints,
                verticalOffsetPoints: verticalOffsetPoints,
                generation: nextViewportGeneration()
            )
            snapshot =
                snapshot?.displaying(viewport: viewport, isLoading: true)
                ?? TimelineSnapshot(
                    viewport: viewport, tracks: [], generation: viewport.generation,
                    dataQuality: TraceDataQuality(), isLoading: true
                )
            scheduleSnapshot(preference: .automatic)
        } catch {
            presentNonfatal(error, generation: documentGeneration)
        }
    }

    public func zoomToSelection() {
        guard let selectedRange else { return }
        setViewport(selectedRange)
    }

    public func resetViewport() {
        guard let bounds = try? traceBounds() else { return }
        setViewport(bounds)
    }

    public var timelineBounds: TraceTimeRange? { try? traceBounds() }

    public func zoomIn() { zoomBy(scale: 0.5) }

    public func zoomOut() { zoomBy(scale: 2) }

    public func refreshCacheInventory() async {
        guard !productShutdownRequested, let maintenance else { return }
        await ownedTask { [self] in
            do { cacheInventory = try await maintenance.inventory() } catch {
                rememberCleanupFailure(error)
                presentNonfatal(error, generation: documentGeneration)
            }
        }.value
    }

    /// Cache housekeeping is not a precondition for reading a trace, so it no
    /// longer sits in front of `open`. It used to run two full inventories and
    /// an owner-record scan there, which on a cache near its entry bound is
    /// thousands of open/flock/lstat calls between the user's click and the
    /// first byte of parsing (AT-PERF-002).
    ///
    /// Running it just after a successful open is also when eviction is most
    /// relevant, and the entry that was just opened holds a shared lease, so
    /// maintenance skips it rather than competing for it.
    private func scheduleCacheMaintenance() {
        guard !productShutdownRequested, let maintenance, maintenanceTask == nil else { return }
        let generation = documentGeneration
        let beforeCacheMaintenance = self.beforeCacheMaintenance
        maintenanceTask = ownedTask { [weak self] in
            let outcome: Result<TraceCacheMaintenanceReport, any Error>
            do {
                await beforeCacheMaintenance?()
                try Task.checkCancellation()
                outcome = .success(try await maintenance.maintain())
            } catch { outcome = .failure(error) }
            guard let self else { return }
            self.maintenanceTask = nil
            switch outcome {
            case .success(let report):
                self.cacheMaintenanceReport = report
                self.cacheInventory = report.after
            case .failure(let error):
                // Housekeeping that merely could not run is not worth
                // interrupting the user for, but a failure that left an owned
                // residual behind is, and the rest of the codebase gives that
                // priority too.
                if (error as? ArkTraceError)?.isOwnershipCleanupFailure == true {
                    self.rememberCleanupFailure(error)
                    self.presentNonfatal(error, generation: generation)
                }
            }
        }
    }

    /// Joins the background housekeeping task. Internal test seam so a test
    /// can assert maintenance still runs after an open without polling; it is
    /// deliberately not part of the public API.
    package func awaitCacheMaintenanceForTesting() async {
        await maintenanceTask?.value
    }

    public func purgeUnusedCache() async {
        guard !productShutdownRequested, let maintenance else { return }
        await ownedTask { [self] in
            do {
                cacheMaintenanceReport = try await maintenance.purgeUnused()
                cacheInventory = cacheMaintenanceReport?.after
            } catch {
                rememberCleanupFailure(error)
                presentNonfatal(error, generation: documentGeneration)
            }
        }.value
    }

    private func performOpen(_ url: URL, generation: UInt64) async {
        let previous = document
        let previousID = documentID
        let previousWriter = viewStateWriter
        var opened: TraceOpenedDocument?
        do {
            try await Self.flushAndClose(previousWriter, document: previous)
            if documentID == previousID {
                document = nil
                documentID = nil
                viewStateWriter = nil
            }
            guard generation == documentGeneration, !Task.isCancelled else { return }
            document = nil
            viewStateWriter = nil
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let progress: TraceProgressHandler = { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.documentGeneration == generation,
                        progress.stage != .ready, progress.stage != .failed,
                        progress.stage != .cancelled
                    else { return }
                    self.phase = .loading(progress.stage)
                    self.loadingFraction = progress.fraction
                }
            }
            opened = try await opener(url, progress)
            signposts.event("CacheParserReady")
            guard generation == documentGeneration, !Task.isCancelled else {
                if let opened { _ = await closeUnpublishedDocument(opened) }
                return
            }
            guard let opened else { return }
            let catalog = try await Self.loadCatalog(repository: opened.repository)
            signposts.event("CatalogReady")
            guard generation == documentGeneration, !Task.isCancelled else {
                _ = await closeUnpublishedDocument(opened)
                return
            }
            await loader.resetLayoutCache()
            let loaded: TimelineSnapshot?
            if catalog.metadata.durationNs == 0 {
                loaded = nil
            } else {
                let viewportGeneration = nextViewportGeneration()
                let viewport = try TimelineViewport(
                    range: try TraceTimeRange.query(
                        startNs: 0, endNs: catalog.metadata.durationNs
                    ),
                    widthPoints: 1_200,
                    heightPoints: Self.initialTimelineViewportHeight,
                    generation: viewportGeneration
                )
                let request = try ViewportRequest(
                    viewport: viewport,
                    tracks: catalog.groups.flatMap(\.tracks),
                    pixelWidth: 2_400,
                    generation: viewportGeneration,
                    deadline: ContinuousClock.now.advanced(by: .seconds(10))
                )
                loaded = try await loader.load(request, repository: opened.repository)
            }
            guard generation == documentGeneration, !Task.isCancelled else {
                _ = await closeUnpublishedDocument(opened)
                return
            }
            let access = opened.viewStateAccess
            let restoration = try await access?.restore()
            guard generation == documentGeneration, !Task.isCancelled else {
                _ = await closeUnpublishedDocument(opened)
                return
            }
            document = opened
            documentID = generation
            viewStateWriter = access.map { access in
                TraceViewStateWriteQueue(
                    save: { try await access.save($0) },
                    failed: { [weak self] error in
                        self?.presentNonfatal(error, generation: generation)
                    })
            }
            // Restore this trace's bookmarks. Keyed by content hash, so the
            // same bytes bring back the same annotations wherever they live now.
            if let state = restoration?.state { applyRestoredViewState(state) }
            canBackupViewState = access?.canBackup ?? false
            metadata = catalog.metadata
            catalogThreads = catalog.threads
            trackGroups = catalog.groups
            snapshot = loaded
            cacheHit = opened.cacheHit
            sourceURL = url
            try? recentStore.record(url)
            recentDocuments = recentStore.documents()
            errorPresentation = nil
            phase = .ready
            announce(
                catalog.metadata.durationNs == 0
                    ? .traceLoadedWithoutTimedEvents
                    : .traceLoadedWithVisibleTracks(
                        catalog.groups.flatMap(\.tracks).filter { !$0.isCollapsed }.count
                    )
            )
            if let restoreError = restoration?.error { presentNonfatal(restoreError, generation: generation) }
            scheduleCacheMaintenance()
        } catch {
            rememberCleanupFailure(error)
            var reportedError = error
            if let opened, let cleanupError = await closeUnpublishedDocument(opened) {
                reportedError = cleanupError
            }
            guard generation == documentGeneration else { return }
            let typed = Self.typed(reportedError, stage: .openingDatabase)
            if !typed.isOwnershipCleanupFailure && (typed.code == .cancelled || Task.isCancelled) {
                phase = .loading(.cancelled)
                announce(.openingCancelled)
            } else {
                errorPresentation = TraceAppErrorPresentation(error: typed)
                phase = .failed
                announce(errorAnnouncement(fallback: .traceOpenFailed), priority: .urgent)
            }
        }
    }

    private func setViewport(
        _ range: TraceTimeRange,
        basedOn sourceViewport: TimelineViewport? = nil
    ) {
        guard let old = sourceViewport ?? snapshot?.viewport else { return }
        guard range != old.range else { return }
        do {
            let viewport = try TimelineViewport(
                range: range,
                widthPoints: old.widthPoints,
                heightPoints: old.heightPoints,
                verticalOffsetPoints: old.verticalOffsetPoints,
                generation: nextViewportGeneration()
            )
            snapshot =
                snapshot?.displaying(viewport: viewport, isLoading: true)
                ?? TimelineSnapshot(
                    viewport: viewport, tracks: [], generation: viewport.generation,
                    dataQuality: TraceDataQuality(), isLoading: true
                )
            scheduleSnapshot(preference: .automatic)
        } catch {
            presentNonfatal(error, generation: documentGeneration)
        }
    }

    private func revealRange(_ eventRange: TraceTimeRange) {
        guard let bounds = try? traceBounds() else { return }
        let cap = max(1, bounds.durationNs / 20)
        let (scaledDuration, durationOverflow) = eventRange.durationNs.multipliedReportingOverflow(by: 4)
        let padding = min(cap, durationOverflow ? cap : max(1, scaledDuration))
        let start = max(bounds.startNs, eventRange.startNs - min(eventRange.startNs, padding))
        let (rawEnd, overflow) = eventRange.endNs.addingReportingOverflow(padding)
        let end = min(bounds.endNs, overflow ? bounds.endNs : rawEnd)
        guard start < end,
            let range = try? TraceTimeRange.query(startNs: start, endNs: end)
        else { return }
        setViewport(range)
    }

    private func scheduleSnapshot(preference: TimelineDetailPreference) {
        guard !productShutdownRequested else { return }
        viewportTask?.cancel()
        guard let repository = document?.repository,
            let viewport = snapshot?.viewport
        else { return }
        let documentGeneration = documentGeneration
        let viewportGeneration = viewport.generation
        let tracks = trackGroups.flatMap(\.tracks)
        let focusedEventKey = pendingSelectionKey
        viewportTask = ownedTask { [weak self] in
            do {
                if preference == .automatic {
                    try await Task.sleep(for: Self.viewportQueryCoalescingDelay)
                    try Task.checkCancellation()
                }
                let request = try ViewportRequest(
                    viewport: viewport,
                    tracks: tracks,
                    pixelWidth: max(1, Int(viewport.widthPoints * 2)),
                    generation: viewportGeneration,
                    preference: preference,
                    focusedEventKey: focusedEventKey,
                    deadline: ContinuousClock.now.advanced(by: .seconds(10))
                )
                guard
                    let loaded = try await self?.loader.load(
                        request, repository: repository
                    ), !Task.isCancelled
                else { return }
                await MainActor.run {
                    guard let self,
                        self.documentGeneration == documentGeneration,
                        self.viewportGeneration == viewportGeneration
                    else { return }
                    self.snapshot = loaded
                    if let pending = self.pendingScrollGroupID {
                        self.pendingScrollGroupID = nil
                        self.publishScrollTarget(for: pending)
                    }
                    if let key = self.pendingSelectionKey,
                        self.inspector(for: key) != nil
                    {
                        self.selectEvent(key)
                    }
                }
            } catch {
                self?.presentNonfatal(error, generation: documentGeneration)
            }
        }
    }

    private func inspector(for key: EventKey) -> TraceEventInspector? {
        if let cache = inspectorByEventKeyCache {
            return cache[key]
        }
        guard let snapshot else { return nil }
        var map: [EventKey: TraceEventInspector] = [:]
        map.reserveCapacity(snapshot.primitiveCount)
        for track in snapshot.tracks {
            for primitive in track.primitives {
                if case .detail(let detail) = primitive, let inspector = detail.inspector,
                    map[detail.eventKey] == nil
                {
                    map[detail.eventKey] = inspector
                }
            }
        }
        inspectorByEventKeyCache = map
        return map[key]
    }

    private func expandTracks(threadKeys: Set<ThreadKey>) {
        guard !threadKeys.isEmpty else { return }
        for groupIndex in trackGroups.indices {
            for trackIndex in trackGroups[groupIndex].tracks.indices {
                let track = trackGroups[groupIndex].tracks[trackIndex]
                let matches: Bool
                switch track.source {
                case .threadState(let key):
                    matches = threadKeys.contains(key)
                case .namedSlice(let key):
                    matches = key.map(threadKeys.contains) ?? false
                default:
                    matches = false
                }
                if matches, track.isCollapsed {
                    // Revealing a hidden track must not silently re-expand a
                    // call stack the user chose to flatten.
                    trackGroups[groupIndex].tracks[trackIndex] = TrackDescriptor(
                        title: track.title, source: track.source, isCollapsed: false,
                        showsNestedDepth: track.showsNestedDepth
                    )
                }
            }
        }
    }

    private func traceBounds() throws -> TraceTimeRange {
        guard let metadata else {
            throw ArkTraceError(
                code: .invalidArgument,
                stage: .request,
                message: "No trace is open"
            )
        }
        return try TraceTimeRange.query(startNs: 0, endNs: metadata.durationNs)
    }

    private func nextViewportGeneration() -> UInt64 {
        viewportGeneration &+= 1
        return viewportGeneration
    }

    private func cancelOutstandingWork() {
        openTask?.cancel()
        backupTask?.cancel()
        viewportTask?.cancel()
        searchTask?.cancel()
        analysisTask?.cancel()
        argumentsTask?.cancel()
        densityResolutionTask?.cancel()
        densityResolutionTask = nil
        openTask = nil
        backupTask = nil
        viewportTask = nil
        searchTask = nil
        analysisTask = nil
        argumentsTask = nil
    }

    private func resetDocumentState() {
        clearViewerStateForReplacement()
        phase = .idle
        sourceURL = nil
        loadingFraction = nil
        errorPresentation = nil
    }

    private func clearViewerStateForReplacement() {
        viewStateBackup = nil
        viewStateBackupError = nil
        canBackupViewState = false
        isBackingUpViewState = false
        metadata = nil
        trackGroups = []
        snapshot = nil
        timelineScrollRequest = nil
        pendingScrollGroupID = nil
        selectedEvent = nil
        selectedEventLocation = nil
        selectedEventArguments = []
        selectedEventArgumentsTruncated = false
        hoveredEvent = nil
        selectedRange = nil
        // Annotations belong to the trace that was open, so a replacement
        // session must not inherit them (AT-APP-002).
        annotations = TimelineAnnotations()
        favoriteTrackIDs = []
        nextAnnotationID = 1
        rangeAnalysis = nil
        rangeAnalysisError = nil
        searchResults = TraceSearchResults(items: [], truncated: false)
        processFilterText = ""
        isSearching = false
        cacheHit = false
        catalogThreads = []
        pendingSelectionKey = nil
    }

    private func applyRestoredViewState(_ state: TraceViewStateStore.Restored) {
        annotations = state.annotations
        let maximum = (annotations.flags.map(\.id) + annotations.marks.map(\.id)).max()
        nextAnnotationID = maximum.map { $0 == .max ? 1 : $0 + 1 } ?? 1
        // Unknown and duplicate identities remain opaque saved records.
        favoriteTrackIDs = state.favoriteTrackIDs
    }

    private func zoomBy(scale: Double) {
        guard let viewport = snapshot?.viewport else { return }
        let anchor = viewport.range.startNs + viewport.range.durationNs / 2
        handleViewportIntent(
            .zoom(anchorNs: anchor, scale: scale, sourceViewport: viewport)
        )
    }

    private func admitThreadTracks(threadKey: ThreadKey, title: String) {
        if metadata?.capabilities.threadStates == true {
            admitTrack(
                descriptor: TrackDescriptor(
                    title: title,
                    source: .threadState(threadKey)
                )
            )
        }
        admitNamedSliceTrack(threadKey: threadKey, title: title)
    }

    private func admitNamedSliceTrack(threadKey: ThreadKey?, title: String) {
        guard metadata?.capabilities.namedSlices == true else { return }
        admitTrack(
            descriptor: TrackDescriptor(
                title: threadKey == nil ? "Unattributed Slices" : title,
                source: .namedSlice(threadKey)
            )
        )
    }

    /// Which group a track belongs to. Derived from the track's own source so
    /// admission and catalog assembly cannot disagree about where a lane lives.
    private func groupID(for source: TimelineTrackSource) -> String {
        switch source {
        case .cpu:
            return TraceTrackGroup.cpuGroupID()
        case .cpuCounter:
            return TraceTrackGroup.cpuCounterGroupID()
        case .processCounter(_, let processKey), .frame(let processKey):
            return processKey.map(TraceTrackGroup.processGroupID)
                ?? TraceTrackGroup.unattributedGroupID()
        case .threadState(let threadKey):
            return processGroupID(forThread: threadKey)
        case .namedSlice(let threadKey):
            guard let threadKey else { return TraceTrackGroup.unattributedGroupID() }
            return processGroupID(forThread: threadKey)
        }
    }

    private func processGroupID(forThread threadKey: ThreadKey) -> String {
        guard
            let processKey = catalogThreads.first(where: { $0.key == threadKey })?
                .processKey
        else { return TraceTrackGroup.unattributedGroupID() }
        return TraceTrackGroup.processGroupID(processKey)
    }

    private func admitTrack(descriptor: TrackDescriptor) {
        let id = groupID(for: descriptor.source)
        guard let group = trackGroups.firstIndex(where: { $0.id == id }) else {
            // Revealing a thread whose process was not in the catalog page:
            // create the process node rather than dropping the track.
            appendGroup(id: id, descriptor: descriptor)
            return
        }
        if let existing = trackGroups[group].tracks.firstIndex(where: {
            $0.id == descriptor.id
        }) {
            if trackGroups[group].tracks[existing].isCollapsed {
                // Preserve the user's depth choice while making it visible.
                trackGroups[group].tracks[existing] = TrackDescriptor(
                    title: descriptor.title,
                    source: descriptor.source,
                    isCollapsed: false,
                    showsNestedDepth: trackGroups[group].tracks[existing]
                        .showsNestedDepth
                )
            }
            return
        }
        trackGroups[group].tracks.append(descriptor)
    }

    private func appendGroup(id: String, descriptor: TrackDescriptor) {
        let thread = catalogThreads.first { thread in
            switch descriptor.source {
            case .threadState(let key): return thread.key == key
            case .namedSlice(let key): return key.map { thread.key == $0 } ?? false
            default: return false
            }
        }
        guard let processKey = thread?.processKey else { return }
        trackGroups.append(
            TraceTrackGroup(
                id: id,
                kind: .process,
                processKey: processKey,
                title: Self.processGroupTitle(
                    name: thread?.processName, pid: thread?.pid, key: processKey
                ),
                capabilityAvailable: true,
                truncated: false,
                tracks: [descriptor]
            )
        )
    }

    private func presentNonfatal(_ error: Error, generation: UInt64) {
        guard generation == documentGeneration else { return }
        let typed = Self.typed(error, stage: .analyzing)
        guard typed.code != .cancelled else { return }
        errorPresentation = TraceAppErrorPresentation(error: typed)
        announce(errorAnnouncement(fallback: .operationFailed), priority: .urgent)
    }

    private func announce(
        _ kind: TraceAccessibilityMessage,
        priority: TraceAccessibilityPriority = .polite
    ) {
        announcementRevision &+= 1
        accessibilityAnnouncement = TraceAccessibilityAnnouncement(
            revision: announcementRevision,
            kind: kind,
            priority: priority
        )
    }

    /// The banner already decided which typed title this error shows; the
    /// announcement must say the same thing.
    private func errorAnnouncement(
        fallback: TraceAccessibilityMessage
    ) -> TraceAccessibilityMessage {
        errorPresentation.map { .error($0.titleKey) } ?? fallback
    }

    private static func typed(
        _ error: Error,
        stage: ArkTraceError.Stage
    ) -> ArkTraceError {
        if let typed = error as? ArkTraceError { return typed }
        if error is CancellationError || Task.isCancelled {
            return ArkTraceError(
                code: .cancelled,
                stage: stage,
                message: "Operation was cancelled",
                retryable: true
            )
        }
        return ArkTraceError(
            code: .internalError,
            stage: stage,
            message: "ArkTrace could not complete the operation"
        )
    }

    private struct Catalog {
        let metadata: TraceMetadata
        let threads: [TraceThread]
        let groups: [TraceTrackGroup]
    }

    private static func loadCatalog(
        repository: any TraceRepositoryProtocol
    ) async throws -> Catalog {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        let metadata = try await repository.metadata()
        if metadata.durationNs == 0 {
            return Catalog(
                metadata: metadata,
                threads: [],
                groups: Self.crossProcessGroups(
                    metadata: metadata, cpuTracks: [], cpuCounterTracks: [],
                    cpuTruncated: false, counterTruncated: false
                )
                    + [
                        TraceTrackGroup(
                            id: TraceTrackGroup.unattributedGroupID(),
                            kind: .unattributed,
                            title: "Unattributed",
                            capabilityAvailable: metadata.capabilities.namedSlices,
                            truncated: false, tracks: []
                        )
                    ]
            )
        }
        let range = try TraceTimeRange.query(startNs: 0, endNs: metadata.durationNs)
        // Identity discovery and the lightweight activity sample are separate
        // from event detail. All catalog reads share the same deadline.
        let wantsCpuCatalog = metadata.capabilities.cpuScheduling
        let wantsCounters =
            metadata.capabilities.cpuCounters
            || metadata.capabilities.processCounters
        let batch = try TraceRepositoryEventBatch(
            counterSeries: wantsCounters
                ? [CounterSeriesQuery(range: range, limit: 2_000, deadline: deadline)] : [],
            threads: [ThreadQuery(limit: 1_000, deadline: deadline)]
        )
        async let cpuCatalogRead: TraceCPUCatalog =
            wantsCpuCatalog
            ? repository.cpuCatalog(TraceCPUCatalogQuery(range: range, deadline: deadline))
            : .unavailable
        let batchResult = try await repository.eventBatch(batch)
        let cpuCatalog = try await cpuCatalogRead
        guard let threads = batchResult.threads.first else {
            throw ArkTraceError(
                code: .internalError,
                stage: .querying,
                message: "Catalog batch omitted the thread directory"
            )
        }
        let cpuPage = cpuCatalog.cpus
        // Lanes come from the series directory, not from a page of samples: a
        // sample page is bounded by samples, so one busy series hides the rest
        // (a real capture puts 13 of its 66 series in the first 2,000 samples).
        let counterPage: TraceEventPage<CounterSeriesDescriptor> =
            wantsCounters
            ? (batchResult.counterSeries.first ?? .unavailable)
            : .unavailable
        let cpus = cpuPage.items.map(\.cpu)
        let cpuTracks = cpus.enumerated().map {
            TrackDescriptor(
                title: "CPU \($0.element)",
                source: .cpu($0.element),
                isCollapsed: $0.offset >= 16
            )
        }
        let cpuCounterTracks = uniqueCounterTracks(
            counterPage.items.filter { $0.scope == .cpu }
        )
        var groups = crossProcessGroups(
            metadata: metadata,
            cpuTracks: cpuTracks,
            cpuCounterTracks: cpuCounterTracks,
            cpuTruncated: cpuPage.truncated,
            counterTruncated: counterPage.truncated
        )
        // Which processes have frames at all. One bounded probe rather than a
        // lane per process speculatively: a capture without frame data must not
        // sprout empty lanes.
        let framePage = try? await repository.frames(
            TraceFrameQuery(
                range: range, limit: 20_000, deadline: deadline
            )
        )
        let frameProcessKeys = Set(
            (framePage?.capabilityAvailable == true ? framePage?.items ?? [] : [])
                .compactMap(\.processKey)
        )
        groups.append(
            contentsOf: processGroups(
                metadata: metadata,
                threads: threads.items,
                threadsTruncated: threads.truncated,
                activity: cpuCatalog.activity.items,
                counters: counterPage.items.filter { $0.scope == .process },
                counterTruncated: counterPage.truncated,
                frameProcessKeys: frameProcessKeys
            )
        )
        return Catalog(metadata: metadata, threads: threads.items, groups: groups)
    }

    /// Groups that belong to no single process. Kept first so the lanes that
    /// describe the whole machine stay at a stable, predictable place.
    private static func crossProcessGroups(
        metadata: TraceMetadata,
        cpuTracks: [TrackDescriptor],
        cpuCounterTracks: [TrackDescriptor],
        cpuTruncated: Bool,
        counterTruncated: Bool
    ) -> [TraceTrackGroup] {
        [
            TraceTrackGroup(
                id: TraceTrackGroup.cpuGroupID(),
                kind: .cpu,
                title: "CPUs",
                capabilityAvailable: metadata.capabilities.cpuScheduling,
                truncated: cpuTruncated,
                tracks: cpuTracks
            ),
            TraceTrackGroup(
                id: TraceTrackGroup.cpuCounterGroupID(),
                kind: .cpuCounter,
                title: "CPU Counters",
                capabilityAvailable: metadata.capabilities.cpuCounters,
                truncated: counterTruncated,
                tracks: cpuCounterTracks
            ),
        ]
    }

    /// How many processes start expanded. A real trace has 785 processes behind
    /// its first 1,000 threads and only 36 of them own more than one thread, so
    /// expanding everything would bury the few that matter. Busiest first, the
    /// rest collapsed but present and searchable.
    static let defaultExpandedProcessCount = 8

    /// One collapsible node per process: its threads' state and slice lanes
    /// adjacent, then its counters. Ordered by scheduled time so the processes
    /// that did the work come first.
    private static func processGroups(
        metadata: TraceMetadata,
        threads: [TraceThread],
        threadsTruncated: Bool,
        activity: [TraceCPUActivity],
        counters: [CounterSeriesDescriptor],
        counterTruncated: Bool,
        frameProcessKeys: Set<ProcessKey> = []
    ) -> [TraceTrackGroup] {
        // This is the same bounded scheduling sample as event detail used
        // previously; CPU identity completeness is independent of its limit.
        var scheduledByProcess: [ProcessKey: Int] = [:]
        for slice in activity {
            guard let key = slice.processKey else { continue }
            scheduledByProcess[key, default: 0] += 1
        }

        var threadsByProcess: [ProcessKey: [TraceThread]] = [:]
        var unattributedThreads: [TraceThread] = []
        for thread in threads {
            if let key = thread.processKey {
                threadsByProcess[key, default: []].append(thread)
            } else {
                unattributedThreads.append(thread)
            }
        }
        var countersByProcess: [ProcessKey: [CounterSeriesDescriptor]] = [:]
        var unattributedCounters: [CounterSeriesDescriptor] = []
        for series in counters {
            if let key = series.processKey {
                countersByProcess[key, default: []].append(series)
            } else {
                unattributedCounters.append(series)
            }
        }

        let processKeys = Set(threadsByProcess.keys)
            .union(countersByProcess.keys)
            .union(frameProcessKeys)
        let ordered = processKeys.sorted {
            let lhs = scheduledByProcess[$0] ?? 0
            let rhs = scheduledByProcess[$1] ?? 0
            if lhs != rhs { return lhs > rhs }
            let lhsThreads = threadsByProcess[$0]?.count ?? 0
            let rhsThreads = threadsByProcess[$1]?.count ?? 0
            if lhsThreads != rhsThreads { return lhsThreads > rhsThreads }
            return $0.ipid < $1.ipid
        }

        var groups: [TraceTrackGroup] = []
        for (offset, key) in ordered.enumerated() {
            let processThreads = (threadsByProcess[key] ?? []).sorted {
                if $0.tid != $1.tid { return $0.tid < $1.tid }
                return $0.key.itid < $1.key.itid
            }
            let expanded = offset < defaultExpandedProcessCount
            var tracks: [TrackDescriptor] = []
            for thread in processThreads {
                // State and slices for one thread sit next to each other, which
                // is the point of grouping by process.
                if metadata.capabilities.threadStates {
                    tracks.append(
                        TrackDescriptor(
                            title: threadTrackTitle(thread),
                            source: .threadState(thread.key),
                            isCollapsed: !expanded
                        )
                    )
                }
                if metadata.capabilities.namedSlices {
                    tracks.append(
                        TrackDescriptor(
                            title: threadTrackTitle(thread),
                            source: .namedSlice(thread.key),
                            isCollapsed: !expanded
                        )
                    )
                }
            }
            // One frame lane per process that has frames; expected and actual
            // share it as two rows.
            if frameProcessKeys.contains(key) {
                tracks.append(
                    TrackDescriptor(
                        title: "Frames",
                        source: .frame(key),
                        isCollapsed: !expanded
                    )
                )
            }
            tracks.append(
                contentsOf: uniqueCounterTracks(
                    countersByProcess[key] ?? [], isCollapsed: !expanded
                )
            )
            guard !tracks.isEmpty else { continue }
            let name =
                processThreads.compactMap(\.processName).first
                ?? countersByProcess[key]?.compactMap(\.processName).first
            let pid =
                processThreads.compactMap(\.pid).first
                ?? countersByProcess[key]?.compactMap(\.pid).first
            groups.append(
                TraceTrackGroup(
                    id: TraceTrackGroup.processGroupID(key),
                    kind: .process,
                    processKey: key,
                    title: processGroupTitle(name: name, pid: pid, key: key),
                    capabilityAvailable: true,
                    truncated: threadsTruncated,
                    tracks: tracks
                )
            )
        }

        var unattributedTracks: [TrackDescriptor] = []
        if metadata.capabilities.namedSlices {
            unattributedTracks.append(
                TrackDescriptor(
                    title: "Unattributed Slices",
                    source: .namedSlice(nil),
                    isCollapsed: true
                )
            )
        }
        for thread in unattributedThreads {
            if metadata.capabilities.threadStates {
                unattributedTracks.append(
                    TrackDescriptor(
                        title: threadTrackTitle(thread),
                        source: .threadState(thread.key),
                        isCollapsed: true
                    )
                )
            }
            if metadata.capabilities.namedSlices {
                unattributedTracks.append(
                    TrackDescriptor(
                        title: threadTrackTitle(thread),
                        source: .namedSlice(thread.key),
                        isCollapsed: true
                    )
                )
            }
        }
        unattributedTracks.append(
            contentsOf: uniqueCounterTracks(unattributedCounters, isCollapsed: true)
        )
        if !unattributedTracks.isEmpty {
            groups.append(
                TraceTrackGroup(
                    id: TraceTrackGroup.unattributedGroupID(),
                    kind: .unattributed,
                    title: "Unattributed",
                    capabilityAvailable: metadata.capabilities.namedSlices
                        || metadata.capabilities.threadStates,
                    truncated: counterTruncated,
                    tracks: unattributedTracks
                )
            )
        }
        return groups
    }

    private static func processGroupTitle(
        name: String?,
        pid: Int64?,
        key: ProcessKey
    ) -> String {
        let label = name.flatMap { $0.isEmpty ? nil : $0 }
        switch (label, pid) {
        case (let label?, let pid?): return "\(label) [\(pid)]"
        case (let label?, nil): return label
        case (nil, let pid?): return "PID \(pid)"
        case (nil, nil): return "ipid \(key.ipid)"
        }
    }

    /// One title form for every per-thread track, so the same thread reads the
    /// same way whichever group it appears in. Process name first because that
    /// is what disambiguates: thread names collide across processes far more
    /// often than they identify.
    static func threadTrackTitle(_ thread: TraceThread) -> String {
        let threadName = thread.name ?? "TID \(thread.tid)"
        guard let processName = thread.processName, !processName.isEmpty else {
            return threadName
        }
        return "\(processName) · \(threadName)"
    }

    private static func uniqueCounterTracks(
        _ series: [CounterSeriesDescriptor],
        isCollapsed: Bool? = nil
    ) -> [TrackDescriptor] {
        var seen: Set<String> = []
        var result: [TrackDescriptor] = []
        for item in series {
            let source: TimelineTrackSource =
                item.scope == .cpu
                ? .cpuCounter(filterID: item.filterID, cpu: item.cpu)
                : .processCounter(filterID: item.filterID, processKey: item.processKey)
            let id = source.stableID.rawValue
            guard seen.insert(id).inserted else { continue }
            result.append(
                TrackDescriptor(
                    title: item.unit.map { "\(item.name) (\($0))" } ?? item.name,
                    source: source,
                    // Inside a process group the group's own expansion decides;
                    // a flat kind group falls back to its own running cap.
                    isCollapsed: isCollapsed ?? (result.count >= 16)
                )
            )
        }
        return result.sorted { $0.id < $1.id }
    }
}
