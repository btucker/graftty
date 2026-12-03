import SwiftUI

/// The "Advanced" tab of the Settings window: Web Access and maintenance.
struct AdvancedSettingsPane: View {
    let onRestartZMX: () -> Void

    var body: some View {
        Form {
            WebAccessSection()

            Section("Maintenance") {
                HStack {
                    Button("Restart ZMX…", action: onRestartZMX)
                    Spacer()
                }

                Text("Ends all running terminal sessions. Use this if panes become unresponsive or you want fresh zmx daemons.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 420, minHeight: 440)
    }
}
