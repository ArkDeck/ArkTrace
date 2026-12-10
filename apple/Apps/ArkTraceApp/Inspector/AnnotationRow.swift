import AppKit
import ArkTraceRendering
import SwiftUI

struct AnnotationRow: View {
    let label: String
    let detail: String
    var badge: String? = nil
    let colorIndex: Int
    let onJump: () -> Void
    let onRename: (String) -> Void
    let onCycleColor: () -> Void
    let onDelete: () -> Void

    @State private var draft = ""
    @State private var isEditing = false
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onCycleColor) {
                Circle()
                    .fill(Color(nsColor: NSColor(cgColor: colorCG) ?? .labelColor))
                    .frame(width: 10, height: 10)
            }
            .buttonStyle(.borderless)
            .help("Change Colour")
            .accessibilityLabel("Change colour of \(label)")
            .arktraceAccessibleTarget()

            if isEditing {
                TextField("Name", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .font(WorkbenchFont.body)
                    .onSubmit {
                        onRename(draft)
                        isEditing = false
                    }
                    .onExitCommand { isEditing = false }
            } else {
                Button(action: onJump) {
                    HStack(spacing: 5) {
                        Text(verbatim: label)
                            .font(WorkbenchFont.bodyMedium)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if let badge {
                            WorkbenchPillBadge(text: badge, tone: .neutral)
                        }
                        Spacer(minLength: 4)
                        Text(verbatim: detail)
                            .font(WorkbenchFont.monospacedDense)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Reveal on Timeline")
                .accessibilityLabel(label)
                .accessibilityValue(detail)
                .accessibilityHint("Jumps to this annotation on the timeline")
                .arktraceAccessibleTarget()
            }

            Button {
                draft = label
                isEditing.toggle()
            } label: {
                Image(systemName: isEditing ? "checkmark" : "pencil")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Rename")
            .accessibilityLabel("Rename \(label)")
            .arktraceAccessibleTarget()

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Delete")
            .accessibilityLabel("Delete \(label)")
            .arktraceAccessibleTarget()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            isHovered
                ? Color(nsColor: .quaternaryLabelColor).opacity(0.28)
                : Color(nsColor: .controlBackgroundColor).opacity(0.5),
            in: RoundedRectangle(cornerRadius: 5)
        )
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .contain)
    }

    private var colorCG: CGColor {
        TimelineAnnotationColor.cgColor(at: colorIndex)
    }
}
