import GrafttyHostAgent
import GrafttyKit
import SwiftUI

/// The "Devices" tab of the Settings window: both halves of pairing (let a
/// device connect here, connect this Mac elsewhere) above the two lists of
/// trusted peers.
///
/// @spec REMOTE-33.54
/// When Settings is opened with no main window, the application shall load saved hosts so the Devices pane lists them.
struct DevicesSettingsPane: View {
    let trustedPeerStore: TrustedPeerStore
    let sshConnectionRegistry: SSHConnectionRegistry
    let makeInvite: () throws -> String?
    @ObservedObject var idleSleepController: IdleSleepController
    let remoteMacsModel: RemoteMacsModel
    let localRepos: () -> [RepoEntry]
    @ObservedObject var pairingRequests: PairingRequestQueue
    @ObservedObject var pairingVisibility: PairingVisibility
    /// Whether Devices is the selected Settings tab.
    let isSelected: Bool

    @StateObject private var hostSheets: RemoteHostSheetController
    @State private var copiedLabel = CopiedLabel()
    @State private var inviteError: String?

    init(trustedPeerStore: TrustedPeerStore, sshConnectionRegistry: SSHConnectionRegistry,
         makeInvite: @escaping () throws -> String?,
         idleSleepController: IdleSleepController, remoteMacsModel: RemoteMacsModel,
         localRepos: @escaping () -> [RepoEntry],
         pairingRequests: PairingRequestQueue, pairingVisibility: PairingVisibility, isSelected: Bool) {
        self.isSelected = isSelected
        self.pairingRequests = pairingRequests
        self.pairingVisibility = pairingVisibility
        self.trustedPeerStore = trustedPeerStore
        self.sshConnectionRegistry = sshConnectionRegistry
        self.makeInvite = makeInvite
        self.idleSleepController = idleSleepController
        self.remoteMacsModel = remoteMacsModel
        self.localRepos = localRepos
        _hostSheets = StateObject(wrappedValue: RemoteHostSheetController(model: remoteMacsModel))
    }

    enum InviteCopyResult: Equatable { case copied(String), notReady, failed(String) }

    /// Whether the Copy Invite button reads "Copied". Each copy starts its own
    /// interval, so an earlier copy's timer cannot end a later copy's label early.
    struct CopiedLabel: Equatable {
        static let duration: Duration = .seconds(3)

        private(set) var isShown = false
        private var latestCopy = 0

        /// Shows the label and returns the copy its timer passes to `expire`.
        mutating func show() -> Int {
            latestCopy += 1
            isShown = true
            return latestCopy
        }

        /// Hides the label when `copy`'s interval ends, unless a later copy restarted it.
        mutating func expire(_ copy: Int) {
            if copy == latestCopy { isShown = false }
        }
    }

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

    /// The first row of Pair: whether a new device can be accepted right now.
    struct AcceptanceStatus: Equatable {
        let text: String
        let canResume: Bool

        static func make(isVisible: Bool, isPausedForIdle: Bool) -> AcceptanceStatus {
            if isPausedForIdle { return .init(text: "Paused after 10 minutes", canResume: true) }
            return .init(text: isVisible ? "Devices can be accepted while this pane is open"
                                         : "Not accepting new devices right now", canResume: false)
        }
    }

    var body: some View {
        Form {
            Section {
                acceptanceStatusRow
                LabeledContent {
                    Button(copiedLabel.isShown ? "Copied" : "Copy Invite") { copyInviteTapped() }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let a device connect to this Mac")
                        Text("Copy a one-time invite and paste it on the other device, then accept it here. Works from any network.")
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
                trailingRows: AnyView(keepAwakeRows),
                reloadToken: pairingRequests.enrolledCount
            )

            SavedHostsSection(model: remoteMacsModel, hostSheets: hostSheets)
        }
        .formStyle(.grouped)
        .frame(minWidth: 420, minHeight: 440)
        .remoteHostSheets(hostSheets, model: remoteMacsModel, localRepos: localRepos)
        .background(PairingVisibilityObserver(visibility: pairingVisibility, isSelected: isSelected))
        // Answered only with the sheet's buttons; Escape is Decline.
        .sheet(item: Binding(get: { pairingRequests.current }, set: { _ in })) { request in
            PairingRequestSheet(request: request,
                                canAccept: { pairingRequests.canAccept(request.id) },
                                onShown: { pairingRequests.noteShown(request.id) },
                                onAccept: { pairingRequests.accept(request.id) },
                                onDecline: { pairingRequests.decline(request.id) })
        }
        // The main window loads saved hosts at launch; this keeps the list
        // populated when Settings is the only window that has appeared.
        .task { await remoteMacsModel.loadSavedRemotes() }
    }

    @ViewBuilder private var acceptanceStatusRow: some View {
        let status = AcceptanceStatus.make(isVisible: pairingVisibility.isVisible,
                                           isPausedForIdle: pairingVisibility.isPausedForIdle)
        HStack(spacing: 6) {
            Circle().fill(pairingVisibility.isVisible ? Color.green : Color.secondary).frame(width: 6, height: 6)
            Text(status.text).font(.callout).foregroundStyle(.secondary)
            Spacer()
            if status.canResume { Button("Resume") { pairingVisibility.resume() }.controlSize(.small) }
        }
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
            let copy = copiedLabel.show()
            Task { @MainActor in
                try? await Task.sleep(for: CopiedLabel.duration)
                copiedLabel.expire(copy)
            }
        case .notReady:
            inviteError = Self.notReadyMessage
        case .failed(let message):
            inviteError = message
        }
    }
}
