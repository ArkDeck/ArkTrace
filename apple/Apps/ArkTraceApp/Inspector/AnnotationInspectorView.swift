import ArkTraceAppSupport
import ArkTraceRendering
import SwiftUI

/// Compact editable list of user-placed Flags and Marks with color cycling,
/// quick inline renaming, deletion, and single-click timeline jump.
struct AnnotationInspectorView: View {
    var controller: TraceDocumentController

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchMetrics.contentGap) {
            WorkbenchSectionHeader("Annotations", symbol: "flag") {
                WorkbenchPillBadge(
                    text: "\(controller.annotations.flags.count + controller.annotations.marks.count)"
                )
            }

            Text("Saved with this trace — they return when you reopen it.")
                .font(WorkbenchFont.caption)
                .foregroundStyle(.secondary)

            if controller.annotations.flags.isEmpty {
                Text("Click the time ruler to place a flag.")
                    .font(WorkbenchFont.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Flags")
                    .font(WorkbenchFont.sectionHeader)
                    .foregroundStyle(.secondary)
                VStack(spacing: 3) {
                    ForEach(controller.annotations.orderedFlags) { flag in
                        AnnotationRow(
                            label: flag.label,
                            detail: time(flag.timestampNs),
                            badge: nil,
                            colorIndex: flag.colorIndex,
                            onJump: { controller.revealTimeRange(flag.pointRange) },
                            onRename: { controller.updateFlag(id: flag.id, label: $0) },
                            onCycleColor: {
                                controller.updateFlag(
                                    id: flag.id,
                                    colorIndex: TimelineAnnotationColor.nextIndex(after: flag.colorIndex)
                                )
                            },
                            onDelete: { controller.removeFlag(id: flag.id) }
                        )
                    }
                }
            }

            if !controller.annotations.marks.isEmpty {
                Text("Marks")
                    .font(WorkbenchFont.sectionHeader)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                VStack(spacing: 3) {
                    ForEach(controller.annotations.orderedMarks) { mark in
                        AnnotationRow(
                            label: mark.label,
                            detail: "\(time(mark.range.startNs)) – \(time(mark.range.endNs))",
                            badge: mark.isPersistent ? nil : String(localized: "Temporary"),
                            colorIndex: mark.colorIndex,
                            onJump: { controller.revealTimeRange(mark.range) },
                            onRename: { controller.updateMark(id: mark.id, label: $0) },
                            onCycleColor: {
                                controller.updateMark(
                                    id: mark.id,
                                    colorIndex: TimelineAnnotationColor.nextIndex(after: mark.colorIndex)
                                )
                            },
                            onDelete: { controller.removeMark(id: mark.id) }
                        )
                    }
                }
            }
        }
    }
}
