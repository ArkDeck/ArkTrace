import AppKit
import ArkTraceAppSupport
import ArkTraceCore
import ArkTraceRendering
import SwiftUI

/// Observation boundary: selection, hover, range analysis, metadata, cache-hit,
/// and annotations shown in the Inspector pane. Never reads search machinery,
/// recent documents, or cache inventory.
struct TraceInspectorPane: View {
    var controller: TraceDocumentController
    var hostState: TraceInspectorHostState
    let onSelectDock: @MainActor (TraceInspectorDock) -> Void
    let onCollapse: @MainActor () -> Void

    private var dockBinding: Binding<TraceInspectorDock> {
        Binding(
            get: { hostState.dock },
            set: { onSelectDock($0) }
        )
    }

    private var contextBadge: (text: String, symbol: String, tone: WorkbenchTone)? {
        if controller.selectedEvent != nil {
            return (String(localized: "Event"), "scope", .accent)
        }
        if controller.selectedRange != nil {
            return (String(localized: "Range"), "selection.pin.in.out", .accent)
        }
        if controller.hoveredEvent != nil {
            return (String(localized: "Hover"), "cursorarrow.rays", .neutral)
        }
        if controller.metadata != nil {
            return (String(localized: "Trace"), "doc.text.magnifyingglass", .neutral)
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            contentArea
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .focusSection()
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text("Inspector")
                .font(WorkbenchFont.panelTitle)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)

            if let badge = contextBadge {
                WorkbenchPillBadge(text: badge.text, symbol: badge.symbol, tone: badge.tone)
            }

            Spacer(minLength: 4)

            if controller.metadata != nil {
                InspectorDockMenu(dock: dockBinding)
                InspectorFocusButton(
                    title: String(
                        localized: "Hide Inspector",
                        comment: "Button that collapses the Inspector pane."
                    ),
                    systemImage: "xmark",
                    showsTitle: false,
                    focusRequestID: hostState.hideFocusRequestID,
                    onFocusRequestConsumed: { requestID in
                        if hostState.hideFocusRequestID == requestID {
                            hostState.hideFocusRequestID = nil
                        }
                    },
                    action: onCollapse
                )
                .frame(width: 28, height: 24)
            }
        }
        .padding(.horizontal, WorkbenchMetrics.horizontalInset)
        .frame(height: WorkbenchMetrics.panelHeaderHeight)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    @ViewBuilder
    private var contentArea: some View {
        if let range = controller.selectedRange, controller.selectedEvent == nil {
            // Range Analysis uses full edge-to-edge native NSTableView tables,
            // especially powerful in Instruments-style bottom dock mode.
            RangeInspectorView(
                range: range,
                analysis: controller.rangeAnalysis,
                error: controller.rangeAnalysisError,
                dock: hostState.dock,
                annotations: controller.annotations,
                onRevealSlice: { controller.revealSliceAggregate($0) },
                controllerForAnnotations: controller
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchMetrics.sectionGap) {
                    if let event = controller.selectedEvent {
                        EventInspectorView(
                            event: event,
                            arguments: controller.selectedEventArguments,
                            argumentsTruncated: controller.selectedEventArgumentsTruncated
                        )
                    } else if let hovered = controller.hoveredEvent {
                        EventInspectorView(event: hovered, isHoverPreview: true)
                    } else if let metadata = controller.metadata {
                        traceMetadataSummary(metadata)
                    } else {
                        ContentUnavailableView {
                            Label("Nothing Selected", systemImage: "sidebar.trailing")
                                .font(WorkbenchFont.bodyMedium)
                        } description: {
                            Text("Select an event or drag a time range.")
                                .font(WorkbenchFont.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 160)
                    }

                    if !controller.annotations.isEmpty {
                        AnnotationInspectorView(controller: controller)
                    }
                }
                .padding(WorkbenchMetrics.horizontalInset)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func traceMetadataSummary(_ metadata: TraceMetadata) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchMetrics.contentGap) {
            WorkbenchSectionHeader("Trace Overview", symbol: "waveform.path.ecg") {
                WorkbenchPillBadge(
                    text: controller.cacheHit
                        ? String(localized: "Cache Hit")
                        : String(localized: "Cache Miss"),
                    symbol: controller.cacheHit ? "bolt.fill" : "internaldrive",
                    tone: controller.cacheHit ? .ok : .neutral
                )
            }
            WorkbenchPropertyGrid {
                WorkbenchCopyablePropertyRow(
                    label: String(localized: "Duration"),
                    value: time(metadata.durationNs)
                )
                WorkbenchCopyablePropertyRow(
                    label: String(localized: "Source bytes"),
                    value: bytes(metadata.sourceByteCount),
                    copyValue: String(metadata.sourceByteCount)
                )
                WorkbenchCopyablePropertyRow(
                    label: String(localized: "Schema"),
                    value: String(metadata.schemaFingerprint.prefix(12)),
                    copyValue: metadata.schemaFingerprint
                )
                WorkbenchCopyablePropertyRow(
                    label: String(localized: "Cache"),
                    value: controller.cacheHit
                        ? String(localized: "Hit")
                        : String(localized: "Miss"),
                    monospaced: false
                )
            }
        }
    }
}
