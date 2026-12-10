import ArkTraceAppSupport
import ArkTraceRendering
import SwiftUI

/// Observation boundary: error presentation only. Error state changes
/// re-evaluate this floating banner and nothing else.
struct TraceErrorBannerOverlay: View {
    var controller: TraceDocumentController
    let openPanel: @MainActor () -> Void
    let openCacheSettings: @MainActor () -> Void
    let onDismissMoveFocus: @MainActor () -> Void

    @State private var showDiagnostics = false

    var body: some View {
        if let error = controller.errorPresentation {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(error.titleKey.localizedResource)
                        .font(WorkbenchFont.bodyMedium)
                    Spacer(minLength: 8)
                    Button(action: dismissError) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                    .arktraceAccessibleTarget()
                }

                Text(error.reason)
                    .font(WorkbenchFont.secondary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                DisclosureGroup("Diagnostics", isExpanded: $showDiagnostics) {
                    Text(error.diagnostic)
                        .font(WorkbenchFont.monospacedDense)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 2)
                }
                .font(WorkbenchFont.caption)
                .arktraceAccessibleTarget()

                HStack(spacing: 8) {
                    switch error.recoveryAction {
                    case .retry:
                        Button("Retry") { controller.reload() }
                            .controlSize(.small)
                            .arktraceAccessibleTarget()
                    case .chooseAnotherFile:
                        Button("Choose Another File…", action: openPanel)
                            .controlSize(.small)
                            .arktraceAccessibleTarget()
                    case .openCacheSettings:
                        Button("Cache Settings…", action: openCacheSettings)
                            .controlSize(.small)
                            .arktraceAccessibleTarget()
                    case .dismiss:
                        Button("Dismiss", action: dismissError)
                            .controlSize(.small)
                            .arktraceAccessibleTarget()
                    }
                    Spacer()
                }
            }
            .padding(12)
            .frame(maxWidth: 440, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
            .padding(12)
        }
    }

    private func dismissError() {
        controller.dismissError()
        onDismissMoveFocus()
    }
}
