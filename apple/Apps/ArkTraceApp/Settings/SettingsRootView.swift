import ArkTraceAppSupport
import SwiftUI

/// Settings window root view driven by `SettingsWindowController`'s native
/// `.preference` `NSToolbar`. Each pane defers its own async data load to a
/// `.task`, so opening Settings never touches the main trace viewer window.
struct SettingsRootView: View {
    var controller: TraceDocumentController
    var paneSelection: SettingsPaneSelection

    var body: some View {
        Group {
            switch paneSelection.current {
            case .cache:
                TraceCacheSettingsView(controller: controller)
            case .licenses:
                TraceLicensesView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
