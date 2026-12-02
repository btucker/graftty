import GrafttyHostAgent
import GrafttyKit
import SwiftUI

/// The "Devices" tab of the Settings window. Interim content: paired devices
/// plus the Keep Mac awake control that previously lived in General.
struct DevicesSettingsPane: View {
    let trustedPeerStore: TrustedPeerStore
    let sshConnectionRegistry: SSHConnectionRegistry
    var makeTailcatInvite: (() throws -> String?)? = nil
    @ObservedObject var idleSleepController: IdleSleepController

    var body: some View {
        Form {
            PairedDevicesSection(
                trustedPeerStore: trustedPeerStore,
                sshConnectionRegistry: sshConnectionRegistry,
                makeTailcatInvite: makeTailcatInvite
            )

            Section {
                Toggle("Keep Mac awake while Graftty is running", isOn: Binding(
                    get: { idleSleepController.isEnabled },
                    set: { idleSleepController.setEnabled($0) }
                ))
                Text("Keeps this Mac available for remote connections, including on battery. The display can still turn off. Closing the lid or choosing Sleep can still put the Mac to sleep.")
                    .font(.caption).foregroundStyle(.secondary)
                if let error = idleSleepController.errorMessage {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 420, minHeight: 440)
    }
}
