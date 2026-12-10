import ArkTraceAppSupport
import ArkTraceRendering
import SwiftUI

/// Observation boundary: cache inventory only. Inventory refreshes re-evaluate
/// this Settings pane and never touch the main viewer window.
struct TraceCacheSettingsView: View {
    var controller: TraceDocumentController

    var body: some View {
        Form {
            Section("Content-addressed Cache") {
                LabeledContent("Size") {
                    Text(verbatim: controller.cacheInventory.map { bytes($0.totalByteCount) } ?? "—")
                        .font(WorkbenchFont.tabularBody)
                }
                LabeledContent("Entries") {
                    Text(verbatim: controller.cacheInventory.map { String($0.entryCount) } ?? "—")
                        .font(WorkbenchFont.tabularBody)
                }
                LabeledContent("In use") {
                    Text(verbatim: controller.cacheInventory.map { String($0.activeEntryCount) } ?? "—")
                        .font(WorkbenchFont.tabularBody)
                }
                HStack(spacing: 8) {
                    Button("Refresh") {
                        Task { await controller.refreshCacheInventory() }
                    }
                    .arktraceAccessibleTarget()
                    Button("Purge Unused Entries", role: .destructive) {
                        Task { await controller.purgeUnusedCache() }
                    }
                    .arktraceAccessibleTarget()
                    Spacer()
                }
            }
            Text("ArkTrace only purges inactive derived databases. Original trace files are never cache targets.")
                .font(WorkbenchFont.caption)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .task { await controller.refreshCacheInventory() }
    }
}
