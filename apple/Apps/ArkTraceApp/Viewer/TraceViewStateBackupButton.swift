import AppKit
import ArkTraceAppSupport
import ArkTraceRendering
import SwiftUI

/// Review sheet for creating a local rollback backup of saved flags, persistent
/// marks, and favorites. Presented from `MainWindowController`'s native backup
/// toolbar control (`TraceBackupToolbarControl`).
struct TraceViewStateBackupReview: View {
    var controller: TraceDocumentController
    let sessionID: UInt64
    let onDismiss: @MainActor () -> Void
    @FocusState private var createFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "square.and.arrow.up.on.square")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Saved State Backup")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }

            Text(
                "Create a separate copy of saved flags, persistent marks, and favorites. Backups stay available after the trace cache is cleared."
            )
            .font(WorkbenchFont.secondary)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            if sessionID == controller.annotationSessionID {
                if controller.isBackingUpViewState {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Backing Up Saved State…")
                            .font(WorkbenchFont.body)
                    }
                } else if let error = controller.viewStateBackupError {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Saved State Backup Could Not Be Created", systemImage: "exclamationmark.triangle")
                            .font(WorkbenchFont.bodyMedium)
                            .foregroundStyle(.orange)
                        Text(error.reason)
                            .font(WorkbenchFont.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if let report = controller.viewStateBackup {
                    VStack(alignment: .leading, spacing: 8) {
                        statusText(report.status)
                            .font(WorkbenchFont.bodyMedium)
                            .fixedSize(horizontal: false, vertical: true)
                        if let receipt = report.receipt {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Flags: \(receipt.flagCount) · Persistent marks: \(receipt.persistentMarkCount)")
                                    .font(WorkbenchFont.tabularSecondary)
                                    .foregroundStyle(.secondary)
                                if let count = receipt.favoriteTrackCount {
                                    Text("Saved favorites: \(count)")
                                        .font(WorkbenchFont.tabularSecondary)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let directory = report.directory {
                                Button("Show Backup in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([directory])
                                }
                                .arktraceAccessibleTarget()
                                .focusable()
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    Spacer()
                    if controller.isBackingUpViewState {
                        Button("Cancel Backup") {
                            controller.cancelViewStateBackup(sessionID: sessionID)
                        }
                        .arktraceAccessibleTarget()
                        .focusable()
                    } else {
                        Button("Create Backup") {
                            controller.backupViewState(sessionID: sessionID)
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .arktraceAccessibleTarget()
                        .focusable()
                        .focused($createFocused)
                    }
                    Button("Done", action: onDismiss)
                        .keyboardShortcut(.cancelAction)
                        .arktraceAccessibleTarget()
                        .focusable()
                }
                .padding(.top, 4)
            } else {
                Text("This document has been closed or replaced.")
                    .font(WorkbenchFont.body)
                HStack {
                    Spacer()
                    Button("Done", action: onDismiss)
                        .keyboardShortcut(.cancelAction)
                        .arktraceAccessibleTarget()
                }
            }
        }
        .padding(20)
        .frame(minWidth: 400, idealWidth: 460)
        .onAppear { createFocused = true }
    }

    private func statusText(_ status: TraceViewStateBackupPresentation.Status) -> Text {
        switch status {
        case .backedUp, .alreadyBackedUp: Text("Saved State Backup Is Ready")
        case .missing: Text("No saved state to back up. Add a flag, persistent mark, or favorite first.")
        case .preserved: Text("The saved state could not be read. Its original file was kept. No backup was created.")
        case .notConfigured, .sessionScoped: Text("Saved state backups are unavailable for this document.")
        }
    }
}
