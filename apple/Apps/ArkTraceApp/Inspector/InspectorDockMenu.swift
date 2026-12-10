import ArkTraceAppSupport
import ArkTraceRendering
import SwiftUI

/// Compact dock switcher in the Inspector header strip: lets the user move
/// between trailing side-column and bottom Instruments drawer arrangements.
struct InspectorDockMenu: View {
    @Binding var dock: TraceInspectorDock

    private static let title = String(
        localized: "Dock Inspector",
        comment: "Menu that chooses which edge the Inspector is docked to."
    )

    var body: some View {
        Menu {
            Picker(selection: $dock) {
                Label("Dock to Right", systemImage: TraceInspectorDock.trailing.symbolName)
                    .tag(TraceInspectorDock.trailing)
                Label("Dock to Bottom", systemImage: TraceInspectorDock.bottom.symbolName)
                    .tag(TraceInspectorDock.bottom)
            } label: {
                Text(Self.title)
            }
            .pickerStyle(.inline)
        } label: {
            Label(Self.title, systemImage: dock.symbolName)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .labelStyle(.iconOnly)
        .help(Self.title)
        .accessibilityLabel(Self.title)
        .frame(width: 28, height: 24)
        .arktraceAccessibleTarget()
    }
}
