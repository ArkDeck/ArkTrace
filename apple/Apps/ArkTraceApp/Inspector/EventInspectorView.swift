import ArkTraceCore
import SwiftUI

/// Xcode-style dense property grid for a selected or hovered trace event,
/// supporting semantic category icons, status badges, monospaced numeric
/// alignment, and single-click / context-menu copy on every property.
struct EventInspectorView: View {
    let event: TraceEventInspector
    var arguments: [TraceEventArgument] = []
    var argumentsTruncated = false
    var isHoverPreview = false

    private var eventIconName: String {
        switch event.type {
        case .cpuSlice: "cpu"
        case .threadState: "arrow.triangle.branch"
        case .namedSlice: "rectangle.3.group"
        case .counter: "chart.xyaxis.line"
        case .frame: "film"
        }
    }

    private var durationText: String {
        event.isOpenEnded
            ? String(localized: "Open ended")
            : time(event.semanticDurationNs ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchMetrics.sectionGap) {
            eventHeader

            VStack(alignment: .leading, spacing: WorkbenchMetrics.contentGap) {
                WorkbenchSectionHeader("Timing", symbol: "clock")
                WorkbenchPropertyGrid {
                    WorkbenchCopyablePropertyRow(
                        label: String(localized: "Start"),
                        value: time(event.range.startNs)
                    )
                    WorkbenchCopyablePropertyRow(
                        label: String(localized: "Duration"),
                        value: durationText
                    )
                    WorkbenchCopyablePropertyRow(
                        label: String(localized: "End"),
                        value: time(event.range.endNs)
                    )
                }
            }

            VStack(alignment: .leading, spacing: WorkbenchMetrics.contentGap) {
                WorkbenchSectionHeader("Execution", symbol: "list.bullet.rectangle")
                WorkbenchPropertyGrid {
                    WorkbenchCopyablePropertyRow(
                        label: String(localized: "Type"),
                        value: event.type.rawValue
                    )
                    WorkbenchCopyablePropertyRow(
                        label: String(localized: "Identity"),
                        value: "\(event.key.table.rawValue):\(event.key.rowID)"
                    )
                    optionalRow(String(localized: "Process"), event.processName, monospaced: false)
                    optionalRow(String(localized: "Thread"), event.threadName, monospaced: false)
                    optionalRow("PID", event.pid)
                    optionalRow("TID", event.tid)
                    optionalRow("CPU", event.cpu)
                    optionalRow(String(localized: "Process key"), event.processKey?.ipid)
                    optionalRow(String(localized: "Thread key"), event.threadKey?.itid)
                    optionalRow(String(localized: "Category"), event.category, monospaced: false)
                    optionalRow(String(localized: "State"), event.state)
                    optionalRow(String(localized: "Priority"), event.priority)
                    optionalRow(String(localized: "Value"), event.value)
                    optionalRow(String(localized: "Unit"), event.unit, monospaced: false)
                }
            }

            if !arguments.isEmpty {
                VStack(alignment: .leading, spacing: WorkbenchMetrics.contentGap) {
                    WorkbenchSectionHeader("Arguments", symbol: "curlybraces") {
                        WorkbenchPillBadge(text: "\(arguments.count)")
                    }
                    WorkbenchPropertyGrid {
                        ForEach(arguments.enumerated(), id: \.offset) { _, argument in
                            WorkbenchCopyablePropertyRow(
                                label: argument.key,
                                value: argument.value,
                                accessibilityValueOverride: argument.typeName.map {
                                    "\(argument.value), \($0)"
                                } ?? argument.value
                            )
                        }
                    }
                    if argumentsTruncated {
                        Label("More arguments exist", systemImage: "ellipsis.circle")
                            .font(WorkbenchFont.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var eventHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 7) {
                Image(systemName: eventIconName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)

                Text(verbatim: event.name ?? event.type.rawValue)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                Spacer(minLength: 4)
            }

            HStack(spacing: 6) {
                if isHoverPreview {
                    WorkbenchPillBadge(
                        text: String(localized: "Hover"),
                        symbol: "cursorarrow.rays",
                        tone: .neutral
                    )
                }
                WorkbenchPillBadge(text: event.type.rawValue, tone: .accent)
                WorkbenchPillBadge(
                    text: durationText,
                    symbol: "timer",
                    tone: event.isOpenEnded ? .warning : .neutral
                )
                if let state = event.state {
                    WorkbenchPillBadge(text: state, tone: .neutral)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: WorkbenchMetrics.cornerRadius)
        )
        .overlay {
            RoundedRectangle(cornerRadius: WorkbenchMetrics.cornerRadius)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        }
    }

    @ViewBuilder
    private func optionalRow<T: CustomStringConvertible>(
        _ label: String,
        _ value: T?,
        monospaced: Bool = true
    ) -> some View {
        if let value {
            WorkbenchCopyablePropertyRow(
                label: label,
                value: value.description,
                monospaced: monospaced
            )
        }
    }
}
