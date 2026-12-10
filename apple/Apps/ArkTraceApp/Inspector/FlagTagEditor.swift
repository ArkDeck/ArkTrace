import ArkTraceRendering
import SwiftUI

/// Compact flag tag editor hosted inside a native `NSPopover` anchored directly
/// to the flag pennant rectangle on `TimelineNSView`.
///
/// Commits on Return and on popover dismissal rather than per keystroke so the
/// trace's view-state sidecar is written once per edit.
struct FlagTagEditor: View {
    let flag: TimelineFlag
    let rename: @MainActor (String) -> Void
    let cycleColor: @MainActor () -> Void
    let remove: @MainActor () -> Void
    let dismiss: @MainActor () -> Void

    @State private var text: String
    @State private var colorIndex: Int
    @State private var didRemove = false
    @FocusState private var fieldIsFocused: Bool

    init(
        flag: TimelineFlag,
        rename: @escaping @MainActor (String) -> Void,
        cycleColor: @escaping @MainActor () -> Void,
        remove: @escaping @MainActor () -> Void,
        dismiss: @escaping @MainActor () -> Void
    ) {
        self.flag = flag
        self.rename = rename
        self.cycleColor = cycleColor
        self.remove = remove
        self.dismiss = dismiss
        _text = State(initialValue: flag.label)
        _colorIndex = State(initialValue: flag.colorIndex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "flag.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color(cgColor: TimelineAnnotationColor.cgColor(at: colorIndex)))
                    .accessibilityHidden(true)
                Text("Flag")
                    .font(WorkbenchFont.panelTitle)
                Spacer()
                Text(time(flag.timestampNs))
                    .font(WorkbenchFont.monospacedDense)
                    .foregroundStyle(.secondary)
            }

            TextField("Tag", text: $text)
                .textFieldStyle(.roundedBorder)
                .font(WorkbenchFont.body)
                .frame(width: 240)
                .focused($fieldIsFocused)
                .onSubmit(submit)

            HStack(spacing: 8) {
                Button {
                    colorIndex = TimelineAnnotationColor.nextIndex(after: colorIndex)
                    cycleColor()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color(cgColor: TimelineAnnotationColor.cgColor(at: colorIndex)))
                            .frame(width: 10, height: 10)
                        Text("Color")
                            .font(WorkbenchFont.secondary)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Change Colour")
                .accessibilityLabel("Change Colour")
                .arktraceAccessibleTarget()

                Spacer()

                Button("Remove", role: .destructive) {
                    didRemove = true
                    remove()
                }
                .controlSize(.small)
                .arktraceAccessibleTarget()
            }
        }
        .padding(12)
        .onExitCommand(perform: dismiss)
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            fieldIsFocused = true
        }
        .onDisappear {
            guard !didRemove else { return }
            rename(text)
        }
    }

    private func submit() {
        rename(text)
        dismiss()
    }
}
