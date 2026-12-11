import AppKit
import ArkTraceCore
import ArkTraceRendering
import SwiftUI

struct TraceLicensesView: View {
    @State private var productLicense: String?
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Open Source Licenses")
                    .font(.headline)
                Spacer()
                WorkbenchPillBadge(
                    text: String(localized: "14 reviewed components"),
                    symbol: "checkmark.shield",
                    tone: .ok
                )
            }

            Text("ArkTrace includes a pinned TraceStreamer build and its reviewed source closure.")
                .font(WorkbenchFont.secondary)
                .foregroundStyle(.secondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("ArkTrace — MIT License")
                        .font(WorkbenchFont.bodyMedium)
                    Text(productLicense ?? "Loading license…")
                    Divider()
                    Text("Third-Party Notices")
                        .font(WorkbenchFont.bodyMedium)
                    Text(notice ?? "Loading notices…")
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .font(WorkbenchFont.monospacedDense)
            }
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: WorkbenchMetrics.cornerRadius)
            )
            .overlay {
                RoundedRectangle(cornerRadius: WorkbenchMetrics.cornerRadius)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
            }
            .accessibilityLabel(Text(.arkTraceAndThirdPartyLicenseNotices))

            HStack {
                Button("Show License Files in Finder") {
                    guard
                        let url = Bundle.main.resourceURL?
                            .appending(path: "Licenses", directoryHint: .isDirectory)
                    else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .arktraceAccessibleTarget()
                Spacer()
            }
        }
        .padding(16)
        .task {
            guard productLicense == nil else { return }
            async let license = Self.loadTextResource(
                named: "LICENSE", extension: nil, maximumBytes: 32 * 1_024
            )
            async let notices = Self.loadTextResource(
                named: "THIRD_PARTY_NOTICES", extension: "md", maximumBytes: 128 * 1_024
            )
            productLicense = await license
            notice = await notices
        }
    }

    private nonisolated static func loadTextResource(
        named name: String,
        extension fileExtension: String?,
        maximumBytes: Int
    ) async -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: fileExtension),
            let data = try? ArkTraceBoundedRegularFile.read(
                at: url, maximumByteCount: maximumBytes
            ),
            let text = String(data: data, encoding: .utf8)
        else {
            return "License resources are unavailable in this build."
        }
        return text
    }
}
