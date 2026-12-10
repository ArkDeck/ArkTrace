import AppKit
import ArkTraceAppSupport
import Foundation

/// Observation boundary: VoiceOver announcements only. Reads strictly
/// `controller.accessibilityAnnouncement`, so announcement churn never touches
/// the window shell, sidebar, timeline, or Inspector.
@MainActor
final class TraceAnnouncementBridge {
    private let controller: TraceDocumentController
    private var observation: MainActorObservation?
    private var lastPostedRevision: UInt64?

    init(controller: TraceDocumentController) {
        self.controller = controller
        self.observation = MainActorObservation { [weak self] in
            guard let self else { return }
            guard let announcement = self.controller.accessibilityAnnouncement,
                announcement.revision != self.lastPostedRevision
            else { return }
            self.lastPostedRevision = announcement.revision
            self.postAccessibilityAnnouncement(announcement)
        }
    }

    deinit {
        observation?.cancel()
    }

    /// AppSupport hands over a typed message and, for the counted messages,
    /// one numeric argument. Resolving here keeps the string catalog in the
    /// app bundle instead of giving a library target a resource bundle.
    private func localizedAnnouncement(
        _ announcement: TraceAccessibilityAnnouncement
    ) -> String {
        String(localized: announcement.kind.localizedResource)
    }

    private func postAccessibilityAnnouncement(
        _ announcement: TraceAccessibilityAnnouncement
    ) {
        guard let application = NSApp else { return }
        // AppKit owns the application and receives this announcement on the
        // main actor; no unretained accessibility object escapes this call.
        unsafe NSAccessibility.post(
            element: application,
            notification: .announcementRequested,
            userInfo: [
                .announcement: localizedAnnouncement(announcement),
                .priority: NSNumber(
                    value: announcement.priority == .urgent ? 90 : 50
                ),
            ]
        )
    }
}
