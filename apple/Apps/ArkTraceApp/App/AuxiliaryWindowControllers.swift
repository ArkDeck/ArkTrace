import AppKit
import ArkTraceAppSupport
import ArkTraceCapture
import Observation
import SwiftUI

// MARK: - Capture Utility Window

/// Dedicated utility window controller for OpenHarmony device capture (`⌘N`).
/// Prevents accidental closure while an active recording/transfer is running
/// so the cancel control is never stranded.
@MainActor
final class CaptureWindowController: NSWindowController, NSWindowDelegate {
    private let capture: TraceCaptureController
    private let bootstrap: NativeAppBootstrap

    init(capture: TraceCaptureController, bootstrap: NativeAppBootstrap) {
        self.capture = capture
        self.bootstrap = bootstrap

        let hosting = NSHostingController(
            rootView: CaptureWindowRootView(capture: capture, bootstrap: bootstrap)
        )
        hosting.sizingOptions = []

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Capture Trace")
        window.minSize = NSSize(width: 500, height: 520)
        window.isReleasedWhenClosed = false
        window.contentViewController = hosting

        super.init(window: window)
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("ArkTraceCaptureWindow")
    }

    required init?(coder: NSCoder) { nil }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        !capture.phase.isCapturing
    }
}

private struct CaptureWindowRootView: View {
    var capture: TraceCaptureController
    var bootstrap: NativeAppBootstrap

    var body: some View {
        if let controller = bootstrap.controller, bootstrap.phase == .ready {
            TraceCaptureWindow(capture: capture, documentController: controller)
        } else {
            NativeAppStartupView(bootstrap: bootstrap)
        }
    }
}

// MARK: - Native Preference Settings Window

enum SettingsPane: String, CaseIterable {
    case cache
    case licenses

    var toolbarItemIdentifier: NSToolbarItem.Identifier {
        NSToolbarItem.Identifier("arktrace.settings.\(rawValue)")
    }

    var localizedTitle: String {
        switch self {
        case .cache: String(localized: "Cache")
        case .licenses: String(localized: "Licenses")
        }
    }

    var systemImageName: String {
        switch self {
        case .cache: "internaldrive"
        case .licenses: "doc.text"
        }
    }
}

@MainActor
@Observable
final class SettingsPaneSelection {
    var current: SettingsPane = .cache
}

/// Native macOS `.preference` Settings window controller (`⌘,`) backed by an
/// `NSToolbar` for Cache and Licenses while keeping lazy per-tab `.task` loading.
@MainActor
final class SettingsWindowController: NSWindowController, NSToolbarDelegate {
    private let selection = SettingsPaneSelection()
    private let toolbarIdentifier = NSToolbar.Identifier("ArkTraceSettingsToolbar")

    init(bootstrap: NativeAppBootstrap) {
        let hosting = NSHostingController(
            rootView: SettingsWindowHostView(bootstrap: bootstrap, paneSelection: selection)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = SettingsPane.cache.localizedTitle
        window.toolbarStyle = .preference
        window.minSize = NSSize(width: 560, height: 420)
        window.isReleasedWhenClosed = false
        window.contentViewController = hosting

        super.init(window: window)

        let toolbar = NSToolbar(identifier: toolbarIdentifier)
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.selectedItemIdentifier = SettingsPane.cache.toolbarItemIdentifier
        window.toolbar = toolbar
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func selectPane(_ pane: SettingsPane) {
        selection.current = pane
        window?.title = pane.localizedTitle
        window?.toolbar?.selectedItemIdentifier = pane.toolbarItemIdentifier
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsPane.allCases.map(\.toolbarItemIdentifier)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard
            let pane = SettingsPane.allCases.first(where: {
                $0.toolbarItemIdentifier == itemIdentifier
            })
        else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        let title = pane.localizedTitle
        item.label = title
        item.paletteLabel = title
        item.image = NSImage(systemSymbolName: pane.systemImageName, accessibilityDescription: title)
        item.target = self
        item.action = #selector(selectPaneFromToolbar(_:))
        item.tag = SettingsPane.allCases.firstIndex(of: pane) ?? 0
        return item
    }

    @objc private func selectPaneFromToolbar(_ sender: NSToolbarItem) {
        let panes = SettingsPane.allCases
        guard sender.tag >= 0, sender.tag < panes.count else { return }
        selectPane(panes[sender.tag])
    }
}

private struct SettingsWindowHostView: View {
    var bootstrap: NativeAppBootstrap
    var paneSelection: SettingsPaneSelection

    var body: some View {
        if let controller = bootstrap.controller, bootstrap.phase == .ready {
            SettingsRootView(controller: controller, paneSelection: paneSelection)
        } else {
            NativeAppStartupView(bootstrap: bootstrap)
        }
    }
}

// MARK: - Keyboard Shortcuts Reference Window

@MainActor
final class ShortcutsWindowController: NSWindowController {
    init() {
        let hosting = NSHostingController(rootView: ShortcutHelpView())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Keyboard Shortcuts")
        window.minSize = NSSize(width: 440, height: 420)
        window.isReleasedWhenClosed = false
        window.contentViewController = hosting

        super.init(window: window)
        window.center()
    }

    required init?(coder: NSCoder) { nil }
}
