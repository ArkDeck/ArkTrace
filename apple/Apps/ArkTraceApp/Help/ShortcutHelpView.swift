import ArkTraceAppSupport
import SwiftUI

/// In-app shortcut reference rendered directly from ``TraceShortcutCatalog`` —
/// the single source of truth shared with `README.md` and `README.zh-CN.md`.
/// Uses native keycap styling without duplicating any shortcut rows.
struct ShortcutHelpView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(TraceShortcutCatalog.sections) { section in
                    VStack(alignment: .leading, spacing: 6) {
                        WorkbenchSectionHeader(LocalizedStringKey(section.title))
                        VStack(spacing: 2) {
                            ForEach(section.shortcuts.enumerated(), id: \.element.id) { index, shortcut in
                                HStack(alignment: .center, spacing: 12) {
                                    Text(LocalizedStringKey(shortcut.action))
                                        .font(WorkbenchFont.body)
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 12)
                                    WorkbenchKeyCapSequenceView(keysText: shortcut.keys)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    index.isMultiple(of: 2)
                                        ? Color(nsColor: .controlBackgroundColor).opacity(0.65)
                                        : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel(shortcut.action)
                                .accessibilityValue(shortcut.keys)
                            }
                        }
                    }
                }

                Label(
                    "Timeline shortcuts act on the focused timeline, so typing in the search field stays typing.",
                    systemImage: "keyboard"
                )
                .font(WorkbenchFont.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
