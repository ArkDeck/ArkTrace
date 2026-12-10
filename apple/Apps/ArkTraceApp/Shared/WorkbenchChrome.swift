import AppKit
import ArkTraceRendering
import SwiftUI

/// Shared desktop visual vocabulary for ArkTrace's native AppKit + SwiftUI
/// workbench: dense Instruments/Xcode spacing, tabular numerals, semantic Aqua
/// / Dark Aqua surfaces, and accessible interactive controls.
enum WorkbenchMetrics {
    static let panelHeaderHeight: CGFloat = 30
    static let controlStripHeight: CGFloat = 32
    static let tableRowHeight: CGFloat = 24
    static let sectionGap: CGFloat = 12
    static let contentGap: CGFloat = 8
    static let rowGap: CGFloat = 4
    static let horizontalInset: CGFloat = 12
    static let verticalInset: CGFloat = 10
    static let cornerRadius: CGFloat = 6
    static let pillCornerRadius: CGFloat = 5
}

enum WorkbenchFont {
    static let panelTitle = Font.system(size: 11.5, weight: .semibold)
    static let sectionHeader = Font.system(size: 11, weight: .semibold)
    static let body = Font.system(size: 12.5, weight: .regular)
    static let bodyMedium = Font.system(size: 12.5, weight: .medium)
    static let secondary = Font.system(size: 11.5, weight: .regular)
    static let caption = Font.system(size: 11, weight: .regular)
    static let monospacedValue = Font.system(size: 11.5, weight: .regular, design: .monospaced)
    static let monospacedDense = Font.system(size: 10.5, weight: .regular, design: .monospaced)
    static let tabularBody = Font.system(size: 12, weight: .regular).monospacedDigit()
    static let tabularSecondary = Font.system(size: 11, weight: .regular).monospacedDigit()
    static let tabularBadge = Font.system(size: 10.5, weight: .semibold).monospacedDigit()
}

enum WorkbenchTone: Sendable {
    case neutral
    case ok
    case warning
    case danger
    case accent

    var color: Color {
        switch self {
        case .neutral: .secondary
        case .ok: .green
        case .warning: .orange
        case .danger: .red
        case .accent: .accentColor
        }
    }

    var nsColor: NSColor {
        switch self {
        case .neutral: .secondaryLabelColor
        case .ok: .systemGreen
        case .warning: .systemOrange
        case .danger: .systemRed
        case .accent: .controlAccentColor
        }
    }
}

/// Compact pill badge pairing shape/border with text and optional symbol so
/// status is never carried by color alone (AT-APP-011).
struct WorkbenchPillBadge: View {
    let text: String
    var symbol: String?
    var tone: WorkbenchTone = .neutral

    var body: some View {
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(WorkbenchFont.tabularBadge)
        }
        .foregroundStyle(tone == .neutral ? AnyShapeStyle(.secondary) : AnyShapeStyle(tone.color))
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(
            tone == .neutral
                ? Color(nsColor: .quaternaryLabelColor).opacity(0.32)
                : tone.color.opacity(0.11),
            in: Capsule()
        )
        .overlay {
            Capsule()
                .stroke(
                    tone == .neutral
                        ? Color(nsColor: .separatorColor)
                        : tone.color.opacity(0.36),
                    lineWidth: 1
                )
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// Crisp section header with optional trailing accessory and 1px hairline rule.
struct WorkbenchSectionHeader<Accessory: View>: View {
    let title: LocalizedStringKey
    var symbol: String?
    @ViewBuilder let accessory: Accessory

    init(
        _ title: LocalizedStringKey,
        symbol: String? = nil,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.title = title
        self.symbol = symbol
        self.accessory = accessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(WorkbenchFont.sectionHeader)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                accessory
            }
            Divider()
        }
    }
}

extension WorkbenchSectionHeader where Accessory == EmptyView {
    init(_ title: LocalizedStringKey, symbol: String? = nil) {
        self.init(title, symbol: symbol) { EmptyView() }
    }
}

/// Compact Xcode-style key/value grid with copy-on-click / right-click copy and
/// subtle inline copied confirmation.
struct WorkbenchPropertyGrid<Content: View>: View {
    @ViewBuilder let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 5) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WorkbenchCopyablePropertyRow: View {
    let label: String
    let value: String
    var copyValue: String? = nil
    var monospaced: Bool = true
    var accessibilityValueOverride: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    private var payloadToCopy: String { copyValue ?? value }

    var body: some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(label)
                .font(WorkbenchFont.secondary)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
                .lineLimit(1)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: value)
                    .font(monospaced ? WorkbenchFont.monospacedValue : WorkbenchFont.tabularBody)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: copyToPasteboard) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.tertiary))
                }
                .buttonStyle(.plain)
                .opacity(copied || isHovered ? 1 : 0.01)
                .help(copied ? "Copied" : "Copy \(label)")
                .accessibilityLabel(copied ? "Copied \(label)" : "Copy \(label)")
                .arktraceAccessibleTarget()
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                isHovered
                    ? Color(nsColor: .quaternaryLabelColor).opacity(0.28)
                    : Color.clear,
                in: RoundedRectangle(cornerRadius: 4)
            )
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .onTapGesture(count: 1, perform: copyToPasteboard)
            .contextMenu {
                Button("Copy Value", action: copyToPasteboard)
                Button("Copy Field") {
                    copyString("\(label): \(payloadToCopy)")
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(label)
            .accessibilityValue(accessibilityValueOverride ?? value)
            .accessibilityHint("Double-click or press to copy value")
        }
        .onDisappear { resetTask?.cancel() }
    }

    private func copyToPasteboard() {
        copyString(payloadToCopy)
    }

    private func copyString(_ string: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
        resetTask?.cancel()
        if reduceMotion {
            copied = true
        } else {
            withAnimation(.easeOut(duration: 0.14)) { copied = true }
        }
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1_100))
            guard !Task.isCancelled else { return }
            if reduceMotion {
                copied = false
            } else {
                withAnimation(.easeOut(duration: 0.18)) { copied = false }
            }
        }
    }
}

/// Renders a shortcut key string (already stripped of markup by
/// `TraceShortcut.keys`) as crisp macOS keycap badges while preserving separators.
struct WorkbenchKeyCapSequenceView: View {
    let keysText: String

    private enum Token: Identifiable {
        case cap(Int, String)
        case separator(Int, String)

        var id: Int {
            switch self {
            case .cap(let i, _), .separator(let i, _): i
            }
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(tokens) { token in
                switch token {
                case .cap(_, let label):
                    Text(verbatim: label)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Color(nsColor: .controlBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                        }
                        .shadow(color: .black.opacity(0.06), radius: 0.5, y: 0.5)
                case .separator(_, let symbol):
                    Text(verbatim: symbol)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .fixedSize()
    }

    private var tokens: [Token] {
        // Multi-word gesture descriptions (e.g. "Click the time ruler", "Drag")
        // read better as one subtle capsule than split by spaces.
        let hasKeyJoiners = keysText.contains("+") || keysText.contains("/")
            || keysText.contains("·") || keysText.contains(",")
        if !hasKeyJoiners, keysText.contains(" ") {
            return [.cap(0, keysText)]
        }

        var result: [Token] = []
        var buffer = ""
        var index = 0

        func flushBuffer() {
            let trimmed = buffer.trimmingCharacters(in: .whitespaces)
            buffer = ""
            guard !trimmed.isEmpty else { return }
            result.append(.cap(index, trimmed))
            index += 1
        }

        for char in keysText {
            if char == "+" || char == "/" || char == "·" || char == "," {
                // Keep literal `+` or `,` shortcuts (e.g. `+ / -` or `, / .`) as keycaps
                // when the buffer is empty!
                let trimmed = buffer.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    buffer.append(char)
                } else {
                    flushBuffer()
                    result.append(.separator(index, String(char)))
                    index += 1
                }
            } else {
                buffer.append(char)
            }
        }
        flushBuffer()
        return result
    }
}
