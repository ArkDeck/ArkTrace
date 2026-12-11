import AppKit
import ArkTraceAnalysis
import ArkTraceAppSupport
import ArkTraceCore
import ArkTraceRendering
import SwiftUI

/// Instruments-grade Range Analysis workbench with native multi-column sortable
/// `NSTableView` tabs (Slices by Name, Top Threads, Thread States, CPU
/// Utilization, Long Slices), inline proportion bars, and click-to-reveal slice
/// navigation on the timeline.
struct RangeInspectorView: View {
    let range: TraceTimeRange
    let analysis: TraceRangeAnalysis?
    let error: TraceAppErrorPresentation?
    var dock: TraceInspectorDock = .trailing
    var annotations: TimelineAnnotations = TimelineAnnotations()
    var onRevealSlice: (TraceSliceNameAggregate) -> Void = { _ in }
    var controllerForAnnotations: TraceDocumentController? = nil

    private enum AnalysisTab: String, CaseIterable, Identifiable {
        case slices
        case topThreads
        case threadStates
        case cpu
        case longSlices
        case annotations

        var id: String { rawValue }
    }

    @State private var selectedTab: AnalysisTab = .slices
    @State private var sliceSortColumnID = "total"
    @State private var sliceSortAscending = false
    @State private var threadSortColumnID = "occupied"
    @State private var threadSortAscending = false
    @State private var stateSortColumnID = "duration"
    @State private var stateSortAscending = false
    @State private var cpuSortColumnID = "utilization"
    @State private var cpuSortAscending = false
    @State private var longSliceSortColumnID = "duration"
    @State private var longSliceSortAscending = false

    private static let displayedStateRowLimit = 100
    private static let displayedSliceRowLimit = 100

    private var availableTabs: [AnalysisTab] {
        var tabs: [AnalysisTab] = [.slices, .topThreads, .threadStates, .cpu, .longSlices]
        if !annotations.isEmpty, controllerForAnnotations != nil {
            tabs.append(.annotations)
        }
        return tabs
    }

    var body: some View {
        VStack(spacing: 0) {
            rangeSummaryStrip
            Divider()

            if let analysis {
                analysisTabStrip(analysis)
                Divider()
                activeTableContent(analysis)
                footerNoticeStrip(analysis)
            } else if let error {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Range analysis could not finish", systemImage: "exclamationmark.triangle")
                        .font(WorkbenchFont.bodyMedium)
                        .foregroundStyle(.orange)
                    Text(error.reason)
                        .font(WorkbenchFont.secondary)
                    Text("Select another range to try again.")
                        .font(WorkbenchFont.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(WorkbenchMetrics.horizontalInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Analyzing range…")
                        .font(WorkbenchFont.secondary)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Range Header Strip

    private var rangeSummaryStrip: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                summaryMetric(label: String(localized: "Duration"), value: time(range.durationNs), emphasized: true)
                Divider().frame(height: 14)
                summaryMetric(label: String(localized: "Start"), value: time(range.startNs), emphasized: false)
                summaryMetric(label: String(localized: "End"), value: time(range.endNs), emphasized: false)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 3) {
                summaryMetric(label: String(localized: "Duration"), value: time(range.durationNs), emphasized: true)
                HStack(spacing: 10) {
                    summaryMetric(label: String(localized: "Start"), value: time(range.startNs), emphasized: false)
                    summaryMetric(label: String(localized: "End"), value: time(range.endNs), emphasized: false)
                }
            }
        }
        .padding(.horizontal, WorkbenchMetrics.horizontalInset)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func summaryMetric(label: String, value: String, emphasized: Bool) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(WorkbenchFont.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(emphasized ? WorkbenchFont.tabularBadge : WorkbenchFont.monospacedDense)
                .foregroundStyle(emphasized ? .primary : .secondary)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Compact Instruments Tab Strip

    private func analysisTabStrip(_ analysis: TraceRangeAnalysis) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(availableTabs) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        selectedTab = tab
                    } label: {
                        HStack(spacing: 4) {
                            Text(tabTitle(tab))
                                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            if let count = tabCount(tab, analysis: analysis) {
                                Text("\(count)")
                                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                                    .foregroundStyle(
                                        isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isSelected
                                ? Color.accentColor.opacity(0.14)
                                : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .foregroundStyle(isSelected ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    .arktraceAccessibleTarget()
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func tabTitle(_ tab: AnalysisTab) -> String {
        switch tab {
        case .slices: String(localized: "Slices")
        case .topThreads: String(localized: "Top Threads")
        case .threadStates: String(localized: "Thread States")
        case .cpu: String(localized: "CPU")
        case .longSlices: String(localized: "Long Slices")
        case .annotations: String(localized: "Annotations")
        }
    }

    private func tabCount(_ tab: AnalysisTab, analysis: TraceRangeAnalysis) -> Int? {
        switch tab {
        case .slices: analysis.sliceNameAggregates.count
        case .topThreads: analysis.topThreads.count
        case .threadStates: analysis.threadStateDistribution.count
        case .cpu: analysis.cpuUtilization.count
        case .longSlices: analysis.longSlices.count
        case .annotations: annotations.flags.count + annotations.marks.count
        }
    }

    // MARK: - Table Content

    @ViewBuilder
    private func activeTableContent(_ analysis: TraceRangeAnalysis) -> some View {
        switch selectedTab {
        case .slices:
            slicesTable(analysis)
        case .topThreads:
            topThreadsTable(analysis)
        case .threadStates:
            threadStatesTable(analysis)
        case .cpu:
            cpuUtilizationTable(analysis)
        case .longSlices:
            longSlicesTable(analysis)
        case .annotations:
            if let controller = controllerForAnnotations {
                ScrollView {
                    AnnotationInspectorView(controller: controller)
                        .padding(WorkbenchMetrics.horizontalInset)
                }
            }
        }
    }

    // 1. Slice Name Aggregates
    @ViewBuilder
    private func slicesTable(_ analysis: TraceRangeAnalysis) -> some View {
        if analysis.sliceNameAggregates.isEmpty {
            emptyTableMessage("No named slices in this range.")
        } else {
            let sorted = sortedSlices(analysis.sliceNameAggregates)
            let maxTotal = Double(max(1, sorted.map(\.totalDurationNs).max() ?? 1))
            let rows: [RangeAnalysisTableView.RowModel] = sorted.map { item in
                let fraction = Double(item.totalDurationNs) / maxTotal
                let totalStr = time(item.totalDurationNs)
                let avgStr = time(item.averageDurationNs)
                let countStr = String(item.occurrences)
                let keyID = "\(item.firstEventKey.table.rawValue):\(item.firstEventKey.rowID)"
                return RangeAnalysisTableView.RowModel(
                    id: keyID,
                    cells: [
                        "name": .text(item.name, bold: true),
                        "total": .metricBar(text: totalStr, fraction: fraction, tone: .accent),
                        "average": .text(avgStr, monospaced: true, color: .neutral),
                        "occurrences": .text(countStr, monospaced: true, color: .neutral),
                    ],
                    copyText: "\(item.name)\t\(totalStr)\t\(avgStr)\t\(countStr)",
                    accessibilityLabel: item.name,
                    accessibilityValue: "total \(totalStr), average \(avgStr), \(countStr) occurrences",
                    tooltip: "\(item.name) — \(totalStr) · avg \(avgStr) · ×\(countStr)"
                )
            }
            let byID = Dictionary(
                sorted.map { ("\($0.firstEventKey.table.rawValue):\($0.firstEventKey.rowID)", $0) },
                uniquingKeysWith: { first, _ in first }
            )
            RangeAnalysisTableView(
                tableIdentifier: "arktrace.inspector.range.slicesTable",
                columns: [
                    .init(
                        id: "name", title: String(localized: "Name"), width: dock == .bottom ? 260 : 130, minWidth: 90,
                        maxWidth: 520, alignment: .left, isSortable: true),
                    .init(
                        id: "total", title: String(localized: "Total"), width: 122, minWidth: 96, maxWidth: 200,
                        alignment: .right, isSortable: true),
                    .init(
                        id: "average", title: String(localized: "Avg"), width: 82, minWidth: 64, maxWidth: 150,
                        alignment: .right, isSortable: true),
                    .init(
                        id: "occurrences", title: String(localized: "Count"), width: 62, minWidth: 48, maxWidth: 110,
                        alignment: .right, isSortable: true),
                ],
                rows: rows,
                sortColumnID: sliceSortColumnID,
                sortAscending: sliceSortAscending,
                onSortChange: { col, asc in
                    sliceSortColumnID = col
                    sliceSortAscending = asc
                },
                onRowActivate: { rowID in
                    if let aggregate = byID[rowID] {
                        onRevealSlice(aggregate)
                    }
                }
            )
        }
    }

    private func sortedSlices(_ items: [TraceSliceNameAggregate]) -> [TraceSliceNameAggregate] {
        let sorted = items.sorted { lhs, rhs in
            let ascendingOrder: Bool
            switch sliceSortColumnID {
            case "name":
                ascendingOrder = lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case "average":
                ascendingOrder =
                    lhs.averageDurationNs != rhs.averageDurationNs
                    ? lhs.averageDurationNs < rhs.averageDurationNs
                    : lhs.name < rhs.name
            case "occurrences":
                ascendingOrder =
                    lhs.occurrences != rhs.occurrences
                    ? lhs.occurrences < rhs.occurrences
                    : lhs.name < rhs.name
            default:
                ascendingOrder =
                    lhs.totalDurationNs != rhs.totalDurationNs
                    ? lhs.totalDurationNs < rhs.totalDurationNs
                    : lhs.name < rhs.name
            }
            return sliceSortAscending ? ascendingOrder : !ascendingOrder
        }
        return Array(sorted.prefix(Self.displayedSliceRowLimit))
    }

    // 2. Top Threads
    @ViewBuilder
    private func topThreadsTable(_ analysis: TraceRangeAnalysis) -> some View {
        if analysis.topThreads.isEmpty {
            emptyTableMessage("No thread activity in this range.")
        } else {
            let sorted = analysis.topThreads.sorted { lhs, rhs in
                let asc: Bool
                switch threadSortColumnID {
                case "thread":
                    asc = topThreadTitle(lhs).localizedStandardCompare(topThreadTitle(rhs)) == .orderedAscending
                case "share":
                    asc = lhs.shareOfOneCPU < rhs.shareOfOneCPU
                default:
                    asc =
                        lhs.occupiedNs != rhs.occupiedNs
                        ? lhs.occupiedNs < rhs.occupiedNs
                        : lhs.threadKey.itid < rhs.threadKey.itid
                }
                return threadSortAscending ? asc : !asc
            }
            let maxOccupied = Double(max(1, sorted.map(\.occupiedNs).max() ?? 1))
            let rows: [RangeAnalysisTableView.RowModel] = sorted.map { item in
                let title = topThreadTitle(item)
                let durStr = time(item.occupiedNs)
                let shareStr = item.shareOfOneCPU.formatted(.percent.precision(.fractionLength(1)))
                let cpuStr = topThreadCPUSplit(item, separator: " · ")
                return RangeAnalysisTableView.RowModel(
                    id: "itid:\(item.threadKey.itid)",
                    cells: [
                        "thread": .text(title, bold: true),
                        "occupied": .metricBar(
                            text: durStr, fraction: Double(item.occupiedNs) / maxOccupied, tone: .ok),
                        "share": .text(shareStr, monospaced: true, color: .neutral),
                        "cpus": .text(cpuStr.isEmpty ? "—" : cpuStr, monospaced: true, color: .neutral),
                    ],
                    copyText: "\(title)\t\(durStr)\t\(shareStr)\t\(cpuStr)",
                    accessibilityLabel: title,
                    accessibilityValue: "\(durStr), \(shareStr)" + (cpuStr.isEmpty ? "" : ", \(cpuStr)"),
                    tooltip: cpuStr.isEmpty ? "\(title) — \(durStr) (\(shareStr))" : "\(title) — \(cpuStr)"
                )
            }
            RangeAnalysisTableView(
                tableIdentifier: "arktrace.inspector.range.topThreadsTable",
                columns: [
                    .init(
                        id: "thread", title: String(localized: "Thread"), width: dock == .bottom ? 200 : 120,
                        minWidth: 80, maxWidth: 360, alignment: .left, isSortable: true),
                    .init(
                        id: "occupied", title: String(localized: "Occupied"), width: 120, minWidth: 94, maxWidth: 190,
                        alignment: .right, isSortable: true),
                    .init(
                        id: "share", title: String(localized: "Share"), width: 64, minWidth: 52, maxWidth: 100,
                        alignment: .right, isSortable: true),
                    .init(
                        id: "cpus", title: String(localized: "CPU Breakdown"), width: dock == .bottom ? 240 : 130,
                        minWidth: 80, maxWidth: 480, alignment: .left, isSortable: false),
                ],
                rows: rows,
                sortColumnID: threadSortColumnID,
                sortAscending: threadSortAscending,
                onSortChange: { col, asc in
                    threadSortColumnID = col
                    threadSortAscending = asc
                },
                onRowActivate: nil
            )
        }
    }

    // 3. Thread State Distribution
    @ViewBuilder
    private func threadStatesTable(_ analysis: TraceRangeAnalysis) -> some View {
        if analysis.threadStateDistribution.isEmpty {
            emptyTableMessage("No thread state intervals in this range.")
        } else {
            let sorted = analysis.threadStateDistribution.sorted { lhs, rhs in
                let asc: Bool
                switch stateSortColumnID {
                case "thread":
                    asc = threadTitle(lhs) < threadTitle(rhs)
                case "state":
                    asc = lhs.rawState < rhs.rawState
                case "share":
                    asc = lhs.percentageOfRange < rhs.percentageOfRange
                case "intervals":
                    asc = lhs.intervalCount < rhs.intervalCount
                default:
                    if lhs.durationNs != rhs.durationNs {
                        asc = lhs.durationNs < rhs.durationNs
                    } else if lhs.threadKey.itid != rhs.threadKey.itid {
                        asc = lhs.threadKey.itid < rhs.threadKey.itid
                    } else {
                        asc = lhs.rawState < rhs.rawState
                    }
                }
                return stateSortAscending ? asc : !asc
            }
            let page = Array(sorted.prefix(Self.displayedStateRowLimit))
            let rows: [RangeAnalysisTableView.RowModel] = page.map { item in
                let thread = threadTitle(item)
                let durStr = time(item.durationNs)
                let pctStr = item.percentageOfRange.formatted(.percent.precision(.fractionLength(1)))
                let intervalsStr = String(item.intervalCount)
                let dotColor = stateColor(for: item.rawState)
                return RangeAnalysisTableView.RowModel(
                    id: "\(item.threadKey.itid)/\(item.rawState)",
                    cells: [
                        "thread": .text(thread, monospaced: true),
                        "state": .stateBadge(label: item.rawState, color: dotColor),
                        "duration": .metricBar(
                            text: durStr, fraction: item.percentageOfRange, tone: stateTone(for: item.rawState)),
                        "share": .text(pctStr, monospaced: true, color: .neutral),
                        "intervals": .text(intervalsStr, monospaced: true, color: .neutral),
                    ],
                    copyText: "\(thread)\t\(item.rawState)\t\(durStr)\t\(pctStr)\t\(intervalsStr)",
                    accessibilityLabel: "\(thread), state \(item.rawState)",
                    accessibilityValue: "\(durStr), \(pctStr) of range, \(intervalsStr) intervals",
                    tooltip: "\(thread) · \(item.rawState) — \(durStr) (\(pctStr), \(intervalsStr) intervals)"
                )
            }
            RangeAnalysisTableView(
                tableIdentifier: "arktrace.inspector.range.threadStatesTable",
                columns: [
                    .init(
                        id: "thread", title: String(localized: "Thread"), width: 96, minWidth: 70, maxWidth: 180,
                        alignment: .left, isSortable: true),
                    .init(
                        id: "state", title: String(localized: "State"), width: 104, minWidth: 74, maxWidth: 180,
                        alignment: .left, isSortable: true),
                    .init(
                        id: "duration", title: String(localized: "Duration"), width: 120, minWidth: 94, maxWidth: 190,
                        alignment: .right, isSortable: true),
                    .init(
                        id: "share", title: String(localized: "Share"), width: 64, minWidth: 50, maxWidth: 100,
                        alignment: .right, isSortable: true),
                    .init(
                        id: "intervals", title: String(localized: "Intervals"), width: 66, minWidth: 50, maxWidth: 110,
                        alignment: .right, isSortable: true),
                ],
                rows: rows,
                sortColumnID: stateSortColumnID,
                sortAscending: stateSortAscending,
                onSortChange: { col, asc in
                    stateSortColumnID = col
                    stateSortAscending = asc
                },
                onRowActivate: nil
            )
        }
    }

    // 4. CPU Utilization
    @ViewBuilder
    private func cpuUtilizationTable(_ analysis: TraceRangeAnalysis) -> some View {
        if analysis.cpuUtilization.isEmpty {
            emptyTableMessage("No CPU utilization data in this range.")
        } else {
            let sorted = analysis.cpuUtilization.sorted { lhs, rhs in
                let asc: Bool
                switch cpuSortColumnID {
                case "cpu":
                    asc = lhs.cpu < rhs.cpu
                case "slices":
                    asc = lhs.sliceCount < rhs.sliceCount
                default:
                    asc =
                        lhs.utilization != rhs.utilization
                        ? lhs.utilization < rhs.utilization
                        : lhs.cpu < rhs.cpu
                }
                return cpuSortAscending ? asc : !asc
            }
            let rows: [RangeAnalysisTableView.RowModel] = sorted.map { item in
                let cpuName = "CPU \(item.cpu)"
                let utilStr = item.utilization.formatted(.percent.precision(.fractionLength(1)))
                let slicesStr = String(item.sliceCount)
                let tone: WorkbenchTone = item.utilization >= 0.85 ? .warning : .ok
                return RangeAnalysisTableView.RowModel(
                    id: "cpu:\(item.cpu)",
                    cells: [
                        "cpu": .text(cpuName, bold: true, monospaced: true),
                        "utilization": .metricBar(text: utilStr, fraction: item.utilization, tone: tone),
                        "slices": .text(slicesStr, monospaced: true, color: .neutral),
                    ],
                    copyText: "\(cpuName)\t\(utilStr)\t\(slicesStr)",
                    accessibilityLabel: cpuName,
                    accessibilityValue: "\(utilStr), \(slicesStr) slices",
                    tooltip: "\(cpuName) — \(utilStr) · \(slicesStr) slices"
                )
            }
            RangeAnalysisTableView(
                tableIdentifier: "arktrace.inspector.range.cpuTable",
                columns: [
                    .init(
                        id: "cpu", title: "CPU", width: 84, minWidth: 64, maxWidth: 140, alignment: .left,
                        isSortable: true),
                    .init(
                        id: "utilization", title: String(localized: "Utilization"), width: 132, minWidth: 100,
                        maxWidth: 220, alignment: .right, isSortable: true),
                    .init(
                        id: "slices", title: String(localized: "Slices"), width: 80, minWidth: 60, maxWidth: 140,
                        alignment: .right, isSortable: true),
                ],
                rows: rows,
                sortColumnID: cpuSortColumnID,
                sortAscending: cpuSortAscending,
                onSortChange: { col, asc in
                    cpuSortColumnID = col
                    cpuSortAscending = asc
                },
                onRowActivate: nil
            )
        }
    }

    // 5. Long Slices
    @ViewBuilder
    private func longSlicesTable(_ analysis: TraceRangeAnalysis) -> some View {
        if analysis.longSlices.isEmpty {
            emptyTableMessage("No long slices in this range.")
        } else {
            let sorted = analysis.longSlices.sorted { lhs, rhs in
                let asc: Bool
                switch longSliceSortColumnID {
                case "name":
                    asc = lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                default:
                    asc = lhs.range.durationNs < rhs.range.durationNs
                }
                return longSliceSortAscending ? asc : !asc
            }
            let maxDur = Double(max(1, sorted.map(\.range.durationNs).max() ?? 1))
            let rows: [RangeAnalysisTableView.RowModel] = sorted.map { item in
                let durStr = time(item.range.durationNs)
                return RangeAnalysisTableView.RowModel(
                    id: "\(item.key.table.rawValue):\(item.key.rowID)",
                    cells: [
                        "name": .text(item.name, bold: true),
                        "duration": .metricBar(
                            text: durStr, fraction: Double(item.range.durationNs) / maxDur, tone: .accent),
                    ],
                    copyText: "\(item.name)\t\(durStr)",
                    accessibilityLabel: item.name,
                    accessibilityValue: durStr,
                    tooltip: "\(item.name) — \(durStr)"
                )
            }
            RangeAnalysisTableView(
                tableIdentifier: "arktrace.inspector.range.longSlicesTable",
                columns: [
                    .init(
                        id: "name", title: String(localized: "Name"), width: dock == .bottom ? 320 : 150, minWidth: 90,
                        maxWidth: 560, alignment: .left, isSortable: true),
                    .init(
                        id: "duration", title: String(localized: "Duration"), width: 132, minWidth: 100, maxWidth: 200,
                        alignment: .right, isSortable: true),
                ],
                rows: rows,
                sortColumnID: longSliceSortColumnID,
                sortAscending: longSliceSortAscending,
                onSortChange: { col, asc in
                    longSliceSortColumnID = col
                    longSliceSortAscending = asc
                },
                onRowActivate: nil
            )
        }
    }

    // MARK: - Footer Notices & Formatting Helpers

    @ViewBuilder
    private func footerNoticeStrip(_ analysis: TraceRangeAnalysis) -> some View {
        let notices = activeNotices(for: analysis)
        if !notices.isEmpty {
            Divider()
            HStack(spacing: 10) {
                ForEach(notices.enumerated(), id: \.offset) { _, notice in
                    Label(notice.text, systemImage: notice.symbol)
                        .font(WorkbenchFont.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, WorkbenchMetrics.horizontalInset)
            .padding(.vertical, 5)
            .background(Color(nsColor: .controlBackgroundColor))
        }
    }

    private func activeNotices(for analysis: TraceRangeAnalysis) -> [(text: String, symbol: String)] {
        var list: [(String, String)] = []
        switch selectedTab {
        case .slices:
            if analysis.sliceNameAggregates.count > Self.displayedSliceRowLimit {
                list.append(
                    (
                        "Showing \(Self.displayedSliceRowLimit) of \(analysis.sliceNameAggregates.count) slice names",
                        "info.circle"
                    ))
            }
            if analysis.sliceNameAggregatesTruncated {
                list.append(
                    (
                        String(localized: "Totals are a lower bound: slice page reached its budget"),
                        "exclamationmark.triangle"
                    ))
            }
        case .threadStates:
            if analysis.threadStateDistribution.count > Self.displayedStateRowLimit {
                list.append(
                    (
                        "Showing \(Self.displayedStateRowLimit) of \(analysis.threadStateDistribution.count) thread states",
                        "info.circle"
                    ))
            }
            if analysis.threadStateDistributionTruncated {
                list.append((String(localized: "Thread states reached their interval budget"), "ellipsis.circle"))
            }
        default:
            break
        }
        if analysis.truncated {
            list.append((String(localized: "Analysis is a bounded lower estimate"), "ellipsis.circle"))
        }
        return list
    }

    private func emptyTableMessage(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(WorkbenchFont.secondary)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor))
    }

    private func threadTitle(_ value: TraceThreadStateDistribution) -> String {
        value.tid.map { "TID \($0)" } ?? "itid \(value.threadKey.itid)"
    }

    private func topThreadTitle(_ value: TraceTopThread) -> String {
        value.name ?? value.tid.map { "TID \($0)" } ?? "itid \(value.threadKey.itid)"
    }

    private func topThreadCPUSplit(_ value: TraceTopThread, separator: String) -> String {
        value.cpuBreakdown
            .map { share in "CPU \(share.cpu) \(time(share.occupiedNs))" }
            .joined(separator: separator)
    }

    private func stateColor(for rawState: String) -> NSColor {
        let lower = rawState.lowercased()
        if lower.contains("running") || rawState == "Running" { return .systemGreen }
        if lower.contains("runnable") || rawState == "R" || rawState == "R+" { return .systemBlue }
        if lower.contains("uninterruptible") || rawState == "D" || rawState == "DK" { return .systemOrange }
        return .secondaryLabelColor
    }

    private func stateTone(for rawState: String) -> WorkbenchTone {
        let lower = rawState.lowercased()
        if lower.contains("running") || rawState == "Running" { return .ok }
        if lower.contains("runnable") || rawState == "R" || rawState == "R+" { return .accent }
        if lower.contains("uninterruptible") || rawState == "D" || rawState == "DK" { return .warning }
        return .neutral
    }
}
