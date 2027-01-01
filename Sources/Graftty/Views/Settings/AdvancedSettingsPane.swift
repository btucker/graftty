import SwiftUI

/// The "Advanced" tab of the Settings window: Web Access and maintenance.
struct AdvancedSettingsPane: View {
    @EnvironmentObject private var webController: WebServerController
    let onRestartZMX: () -> Void

    var body: some View {
        Form {
            WebAccessSection()

            Section("Maintenance") {
                LabeledContent {
                    Button("Restart ZMX…", action: onRestartZMX)
                } label: {
                    Text("Terminal session daemon")
                    Text("Ends all running terminal sessions. Use this if panes become unresponsive or you want fresh zmx daemons.")
                }
            }
        }
        .formStyle(.grouped)
        .background(BrowserApprovalSheet(controller: webController))
        .settingsPaneSizing()
    }
}
