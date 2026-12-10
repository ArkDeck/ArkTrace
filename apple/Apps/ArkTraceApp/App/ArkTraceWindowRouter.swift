import AppKit
import Foundation

/// Central native AppKit window router for ArkTrace.
///
/// Mirrors ArkDeck's router pattern so toolbar actions, menu commands, empty
/// states, status capsule menus, and error recovery banners open auxiliary
/// windows or file panels through one single owner.
@MainActor
final class ArkTraceWindowRouter {
    static let shared = ArkTraceWindowRouter()

    var onShowMainWindow: (() -> Void)?
    var onOpenCapture: (() -> Void)?
    var onOpenSettings: ((SettingsPane) -> Void)?
    var onOpenShortcuts: (() -> Void)?
    var onPresentOpenPanel: (() -> Void)?

    func showMainWindow() {
        onShowMainWindow?()
    }

    func openCapture() {
        onOpenCapture?()
    }

    func openSettings(pane: SettingsPane = .cache) {
        onOpenSettings?(pane)
    }

    func openShortcuts() {
        onOpenShortcuts?()
    }

    func presentOpenPanel() {
        onPresentOpenPanel?()
    }
}
