import AppKit
import ArkTraceAppSupport
import ArkTraceCapture
import Foundation

@main
enum ArkTraceAppEntry {
    static func main() {
        let app = NSApplication.shared
        let delegate = ArkTraceApplicationDelegate()
        app.delegate = delegate
        app.run()
    }
}

@MainActor
final class ArkTraceApplicationDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let bootstrap = NativeAppBootstrap()
    private let captureController = TraceCaptureController()

    private var mainWindowController: MainWindowController?
    private var captureWindowController: CaptureWindowController?
    private var settingsWindowController: SettingsWindowController?
    private var shortcutsWindowController: ShortcutsWindowController?
    private var terminationTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        ArkTraceWindowRouter.shared.onShowMainWindow = { [weak self] in
            self?.showMainWindow(nil)
        }
        ArkTraceWindowRouter.shared.onOpenCapture = { [weak self] in
            self?.openCaptureWindow(nil)
        }
        ArkTraceWindowRouter.shared.onOpenSettings = { [weak self] pane in
            self?.openSettings(pane: pane)
        }
        ArkTraceWindowRouter.shared.onOpenShortcuts = { [weak self] in
            self?.openKeyboardShortcuts(nil)
        }
        ArkTraceWindowRouter.shared.onPresentOpenPanel = { [weak self] in
            self?.presentOpenPanel(nil)
        }

        NSApp.mainMenu = ArkTraceMainMenuBuilder.build(delegate: self)

        let windowController = MainWindowController(bootstrap: bootstrap)
        self.mainWindowController = windowController
        windowController.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)

        bootstrap.start()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let first = urls.first(where: \.isFileURL) else { return }
        bootstrap.open(first)
        showMainWindow(nil)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        bootstrap.controller?.refreshRecentDocuments()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow(nil)
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard terminationTask == nil else { return .terminateLater }
        terminationTask = Task { [self] in
            defer { terminationTask = nil }
            do {
                try await bootstrap.stop()
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }

    // MARK: - Menu & Router Actions

    @objc func showMainWindow(_ sender: Any?) {
        if mainWindowController == nil {
            mainWindowController = MainWindowController(bootstrap: bootstrap)
        }
        mainWindowController?.showWindow(nil)
        mainWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openCaptureWindow(_ sender: Any?) {
        if captureWindowController == nil {
            captureWindowController = CaptureWindowController(
                capture: captureController,
                bootstrap: bootstrap
            )
        }
        captureWindowController?.showWindow(nil)
        captureWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openSettingsMenu(_ sender: Any?) {
        openSettings(pane: .cache)
    }

    func openSettings(pane: SettingsPane) {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(bootstrap: bootstrap)
        }
        settingsWindowController?.selectPane(pane)
        settingsWindowController?.showWindow(nil)
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openKeyboardShortcuts(_ sender: Any?) {
        if shortcutsWindowController == nil {
            shortcutsWindowController = ShortcutsWindowController()
        }
        shortcutsWindowController?.showWindow(nil)
        shortcutsWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func presentOpenPanel(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Open Trace")
        panel.prompt = String(localized: "Open")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // SPEC 2.3: the extension is only a picker/Finder hint; the parser and
        // schema validation decide whether a file is actually supported.
        panel.allowedContentTypes = ArkTraceAppDistribution.supportedTraceContentTypes
        panel.treatsFilePackagesAsDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            bootstrap.open(url)
            showMainWindow(nil)
        }
    }

    @objc func reloadCurrentTrace(_ sender: Any?) {
        bootstrap.controller?.reload()
    }

    @objc func filterProcesses(_ sender: Any?) {
        showMainWindow(nil)
        bootstrap.controller?.focusProcessFilter()
    }

    @objc func searchTrace(_ sender: Any?) {
        showMainWindow(nil)
        bootstrap.controller?.focusTraceSearch()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(reloadCurrentTrace(_:)):
            return bootstrap.phase == .ready && bootstrap.controller?.sourceURL != nil
        case #selector(filterProcesses(_:)):
            return bootstrap.phase == .ready && bootstrap.controller?.trackGroups.isEmpty == false
        case #selector(searchTrace(_:)):
            return bootstrap.phase == .ready && bootstrap.controller?.metadata != nil
        default:
            return true
        }
    }
}

// MARK: - Main Menu Construction

@MainActor
enum ArkTraceMainMenuBuilder {
    static func build(delegate: ArkTraceApplicationDelegate) -> NSMenu {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "ArkTrace")
        appMenu.addItem(
            withTitle: String(localized: "About ArkTrace"),
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(
            title: String(localized: "Settings…"),
            action: #selector(ArkTraceApplicationDelegate.openSettingsMenu(_:)),
            keyEquivalent: ","
        )
        settingsItem.target = delegate
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: String(localized: "Hide ArkTrace"),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthers = NSMenuItem(
            title: String(localized: "Hide Others"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(
            withTitle: String(localized: "Show All"),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: String(localized: "Quit ArkTrace"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: String(localized: "File"))
        let captureItem = NSMenuItem(
            title: String(localized: "Capture Trace…"),
            action: #selector(ArkTraceApplicationDelegate.openCaptureWindow(_:)),
            keyEquivalent: "n"
        )
        captureItem.keyEquivalentModifierMask = [.command]
        captureItem.target = delegate
        fileMenu.addItem(captureItem)

        let openItem = NSMenuItem(
            title: String(localized: "Open Trace…"),
            action: #selector(ArkTraceApplicationDelegate.presentOpenPanel(_:)),
            keyEquivalent: "o"
        )
        openItem.keyEquivalentModifierMask = [.command]
        openItem.target = delegate
        fileMenu.addItem(openItem)

        let reloadItem = NSMenuItem(
            title: String(localized: "Reload"),
            action: #selector(ArkTraceApplicationDelegate.reloadCurrentTrace(_:)),
            keyEquivalent: "r"
        )
        reloadItem.keyEquivalentModifierMask = [.command]
        reloadItem.target = delegate
        fileMenu.addItem(reloadItem)

        fileMenu.addItem(.separator())
        fileMenu.addItem(
            withTitle: String(localized: "Close Window"),
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit menu — preserves standard text editing plus unambiguous dual Find:
        // ⌘F focuses the sidebar process filter; ⇧⌘F focuses the toolbar trace search.
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: String(localized: "Edit"))
        editMenu.addItem(
            withTitle: String(localized: "Undo"),
            action: Selector(("undo:")),
            keyEquivalent: "z"
        )
        editMenu.addItem(
            withTitle: String(localized: "Redo"),
            action: Selector(("redo:")),
            keyEquivalent: "Z"
        )
        editMenu.addItem(.separator())
        editMenu.addItem(
            withTitle: String(localized: "Cut"),
            action: #selector(NSText.cut(_:)),
            keyEquivalent: "x"
        )
        editMenu.addItem(
            withTitle: String(localized: "Copy"),
            action: #selector(NSText.copy(_:)),
            keyEquivalent: "c"
        )
        editMenu.addItem(
            withTitle: String(localized: "Paste"),
            action: #selector(NSText.paste(_:)),
            keyEquivalent: "v"
        )
        editMenu.addItem(
            withTitle: String(localized: "Select All"),
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )
        editMenu.addItem(.separator())

        let filterProcessesItem = NSMenuItem(
            title: String(localized: "Filter Processes"),
            action: #selector(ArkTraceApplicationDelegate.filterProcesses(_:)),
            keyEquivalent: "f"
        )
        filterProcessesItem.keyEquivalentModifierMask = [.command]
        filterProcessesItem.target = delegate
        editMenu.addItem(filterProcessesItem)

        let searchTraceItem = NSMenuItem(
            title: String(localized: "Search Trace"),
            action: #selector(ArkTraceApplicationDelegate.searchTrace(_:)),
            keyEquivalent: "F"
        )
        searchTraceItem.keyEquivalentModifierMask = [.command, .shift]
        searchTraceItem.target = delegate
        editMenu.addItem(searchTraceItem)

        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // View menu — native Xcode/Instruments pane toggles & dock choices.
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: String(localized: "View"))

        let toggleSidebarItem = NSMenuItem(
            title: String(localized: "Hide Sidebar"),
            action: #selector(MainWindowController.toggleSidebarPane(_:)),
            keyEquivalent: "0"
        )
        toggleSidebarItem.keyEquivalentModifierMask = [.command]
        viewMenu.addItem(toggleSidebarItem)

        let toggleInspectorItem = NSMenuItem(
            title: String(localized: "Hide Inspector", comment: "Button that collapses the Inspector pane."),
            action: #selector(MainWindowController.toggleInspectorPane(_:)),
            keyEquivalent: "0"
        )
        toggleInspectorItem.keyEquivalentModifierMask = [.command, .option]
        viewMenu.addItem(toggleInspectorItem)

        viewMenu.addItem(.separator())
        viewMenu.addItem(
            withTitle: String(localized: "Dock to Right", comment: "Menu item that docks the Inspector beside the timeline."),
            action: #selector(MainWindowController.dockInspectorToRight(_:)),
            keyEquivalent: ""
        )
        viewMenu.addItem(
            withTitle: String(localized: "Dock to Bottom", comment: "Menu item that docks the Inspector under the timeline."),
            action: #selector(MainWindowController.dockInspectorToBottom(_:)),
            keyEquivalent: ""
        )

        viewMenu.addItem(.separator())
        viewMenu.addItem(
            withTitle: String(localized: "Zoom Selection"),
            action: #selector(MainWindowController.zoomToSelectionAction(_:)),
            keyEquivalent: ""
        )
        viewMenu.addItem(
            withTitle: String(localized: "Zoom In"),
            action: #selector(MainWindowController.zoomInAction(_:)),
            keyEquivalent: "="
        )
        viewMenu.addItem(
            withTitle: String(localized: "Zoom Out"),
            action: #selector(MainWindowController.zoomOutAction(_:)),
            keyEquivalent: "-"
        )
        viewMenu.addItem(
            withTitle: String(localized: "Reset Zoom"),
            action: #selector(MainWindowController.resetZoomAction(_:)),
            keyEquivalent: ""
        )

        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // Window menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: String(localized: "Window"))
        windowMenu.addItem(
            withTitle: String(localized: "Minimize"),
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: String(localized: "Zoom"),
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        NSApp.windowsMenu = windowMenu

        // Help menu — shortcut reference lives here rather than behind `/`.
        let helpMenuItem = NSMenuItem()
        let helpMenu = NSMenu(title: String(localized: "Help"))
        let shortcutsItem = NSMenuItem(
            title: String(localized: "Keyboard Shortcuts"),
            action: #selector(ArkTraceApplicationDelegate.openKeyboardShortcuts(_:)),
            keyEquivalent: ""
        )
        shortcutsItem.target = delegate
        helpMenu.addItem(shortcutsItem)
        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)
        NSApp.helpMenu = helpMenu

        return mainMenu
    }
}
