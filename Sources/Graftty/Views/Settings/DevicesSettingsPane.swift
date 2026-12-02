import GrafttyHostAgent
import GrafttyKit
import SwiftUI

/// The "Devices" tab of the Settings window: both halves of pairing (let a
/// device connect here, connect this Mac elsewhere) above the two lists of
/// trusted peers.
///
/// @spec REMOTE-33.52
/// While an invite was just copied, the Devices pane shall show Copied on the Copy Invite button for 3 seconds.
// (A plain comment line ends one spec block for scripts/generate-specs.py.)
/// @spec REMOTE-33.54
/// When Settings is opened with no main window, the application shall load saved hosts so the Devices pane lists them.
struct DevicesSettingsPane: View {
    let trustedPeerStore: TrustedPeerStore
    let sshConnectionRegistry: SSHConnectionRegistry
    let makeInvite: () throws -> String?
    @ObservedObject var idleSleepController: IdleSleepController
    let remoteMacsModel: RemoteMacsModel
    let localRepos: () -> [RepoEntry]

    @StateObject private var hostSheets: RemoteHostSheetController
    @State private var copiedInvite = false
    @State private var inviteError: String?

    init(trustedPeerStore: TrustedPeerStore, sshConnectionRegistry: SSHConnectionRegistry,
         makeInvite: @escaping () throws -> String?,
         idleSleepController: IdleSleepController, remoteMacsModel: RemoteMacsModel,
         localRepos: @escaping () -> [RepoEntry]) {
        self.trustedPeerStore = trustedPeerStore
        self.sshConnectionRegistry = sshConnectionRegistry
        self.makeInvite = makeInvite
        self.idleSleepController = idleSleepController
        self.remoteMacsModel = remoteMacsModel
        self.localRepos = localRepos
        _hostSheets = StateObject(wrappedValue: RemoteHostSheetController(model: remoteMacsModel))
    }

    enum InviteCopyResult: Equatable { case copied(String), notReady, failed(String) }

    static let notReadyMessage = "Graftty is still getting ready to pair. Try again in a moment."

    /// Copies the invite with `copy` only when one was made.
    static func copyInvite(_ make: () throws -> String?,
                           copy: (String) -> Void = Pasteboard.copy) -> InviteCopyResult {
        do {
            guard let invite = try make() else { return .notReady }
            copy(invite)
            return .copied(invite)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    Button(copiedInvite ? "Copied" : "Copy Invite") { copyInviteTapped() }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let a device connect to this Mac")
                        Text("Copy a one-time invite and paste it on the other device. Works from any network.")
                            .font(.caption).foregroundStyle(.secondary)
                        if let inviteError {
                            Text(inviteError).font(.caption).foregroundStyle(.red)
                        }
                    }
                }
                LabeledContent {
                    Button("Paste Invite…") { hostSheets.presentAddRemoteMac() }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Connect this Mac to another host")
                        Text("Paste an invite from another Mac or a Linux runner.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Pair")
            }

            PairedDevicesSection(
                trustedPeerStore: trustedPeerStore,
                sshConnectionRegistry: sshConnectionRegistry,
                trailingRows: AnyView(keepAwakeRows)
            )

            SavedHostsSection(model: remoteMacsModel, hostSheets: hostSheets)
        }
        .formStyle(.grouped)
        .frame(minWidth: 420, minHeight: 440)
        .remoteHostSheets(hostSheets, model: remoteMacsModel, localRepos: localRepos)
        // The main window loads saved hosts at launch; this keeps the list
        // populated when Settings is the only window that has appeared.
        .task { await remoteMacsModel.loadSavedRemotes() }
    }

    /// The last rows of "Can connect to this Mac".
    @ViewBuilder private var keepAwakeRows: some View {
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

    private func copyInviteTapped() {
        switch Self.copyInvite(makeInvite) {
        case .copied:
            inviteError = nil
            copiedInvite = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                copiedInvite = false
            }
        case .notReady:
            inviteError = Self.notReadyMessage
        case .failed(let message):
            inviteError = message
        }
    }
}
