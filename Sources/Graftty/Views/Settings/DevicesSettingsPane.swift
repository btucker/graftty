import GrafttyHostAgent
import GrafttyKit
import GrafttyPush
import GrafttyRemoteClient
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
    @ObservedObject var nearbyGate: NearbyPairingGate
    @ObservedObject var nearbyListener: NearbyPairingListener
    /// Whether Devices is the selected Settings tab.
    let isSelected: Bool
    @StateObject private var nearbyBrowser = NearbyHostBrowser()

    @StateObject private var hostSheets: RemoteHostSheetController
    @State private var copiedLabel = CopiedLabel()
    @State private var inviteError: String?

    init(trustedPeerStore: TrustedPeerStore, sshConnectionRegistry: SSHConnectionRegistry,
         makeInvite: @escaping () throws -> String?,
         idleSleepController: IdleSleepController, remoteMacsModel: RemoteMacsModel,
         localRepos: @escaping () -> [RepoEntry],
         pairingRequests: PairingRequestQueue, pairingVisibility: PairingVisibility,
         nearbyGate: NearbyPairingGate, nearbyListener: NearbyPairingListener, isSelected: Bool) {
        self.isSelected = isSelected
        self.nearbyGate = nearbyGate
        self.nearbyListener = nearbyListener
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
        enum Action: Equatable { case none, makeVisible, openLocalNetworkSettings }

        static let inviteStillWorks = "A pasted invite can still be accepted here."

        let text: String
        var detail: String?
        var action = Action.none
        /// This Mac can be found and asked right now.
        var isOn = false

        static func make(isVisible: Bool, isPausedForIdle: Bool, nearby: NearbyPairingGate.State,
                         localNetworkDenied: Bool) -> AcceptanceStatus {
            if isPausedForIdle {
                return .init(text: "Not visible to nearby devices",
                             detail: "Paused after 10 minutes without use. Invites wait too.", action: .makeVisible)
            }
            guard isVisible else { return .init(text: "Not accepting new devices right now") }
            if nearby == .turnedOff {
                return .init(text: "Nearby pairing turned off after three requests that were not accepted",
                             detail: inviteStillWorks, action: .makeVisible)
            }
            if localNetworkDenied {
                return .init(text: "Nearby pairing needs Local Network access", detail: inviteStillWorks,
                             action: .openLocalNetworkSettings)
            }
            guard nearby == .visible else { return .init(text: "Starting…") }
            return .init(text: "Visible to nearby devices while this pane is open", isOn: true)
        }
    }

    static let localNetworkSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")

    var body: some View {
        @Bindable var approvals = remoteMacsModel.socketApprovals
        Form {
            Section {
                acceptanceStatusRow
                LabeledContent {
                    Button {
                        copyInviteTapped()
                    } label: {
                        Label(
                            copiedLabel.isShown ? "Copied" : "Copy Invite",
                            systemImage: copiedLabel.isShown ? "checkmark" : "doc.on.doc"
                        )
                        .contentTransition(.symbolEffect(.replace))
                    }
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
                    Text("Connect this Mac to another host")
                    Text("Paste an invite from another Mac or a Linux runner.")
                }
            } header: {
                Text("Pair")
            }

            NearbyHostsSection(browser: nearbyBrowser, model: remoteMacsModel,
                               ownDeviceID: try? AppServices.localRemoteDeviceID().value)

            PairedDevicesSection(
                trustedPeerStore: trustedPeerStore,
                sshConnectionRegistry: sshConnectionRegistry,
                reloadToken: pairingRequests.enrolledCount
            )

            PushSettingsView(service: MacPushNotifications.service)

            Section("Availability") {
                Toggle(isOn: Binding(
                    get: { idleSleepController.isEnabled },
                    set: { idleSleepController.setEnabled($0) }
                )) {
                    Text("Keep Mac awake while Graftty is running")
                    Text("Keeps this Mac available for remote connections, including on battery. The display can still turn off; closing the lid or choosing Sleep still puts the Mac to sleep.")
                }
                if let error = idleSleepController.errorMessage {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }

            Section("Approvals") {
                Toggle(isOn: $approvals.rememberByDefault) {
                    Text("Remember approvals by default")
                    Text("Preselect “Remember until Graftty quits” for verified worktrees. You can change this for each request.")
                }
                LabeledContent {
                    Button("Forget All Approvals") { approvals.forgetAll() }
                        .disabled(approvals.grants.isEmpty && approvals.requests.isEmpty)
                } label: {
                    Text("Remembered until Graftty quits")
                    Text("Compute Expansion stays allowed until you revoke it for each host below.")
                }
            }

            SavedHostsSection(model: remoteMacsModel, hostSheets: hostSheets)
        }
        .formStyle(.grouped)
        .settingsPaneSizing()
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
        // This Mac looks for others only while it can itself be found: one rule, stated in the status row.
        .onChange(of: pairingVisibility.isVisible, initial: true) { _, visible in
            if visible { nearbyBrowser.start() } else { nearbyBrowser.stop() }
        }
        .onDisappear { nearbyBrowser.stop() }
    }

    @ViewBuilder private var acceptanceStatusRow: some View {
        let status = AcceptanceStatus.make(
            isVisible: pairingVisibility.isVisible, isPausedForIdle: pairingVisibility.isPausedForIdle,
            // The gate allows it, but nothing can find this Mac until the listener is up.
            nearby: nearbyGate.state == .visible && nearbyListener.port == nil ? .starting : nearbyGate.state,
            localNetworkDenied: nearbyListener.localNetworkDenied || nearbyBrowser.state == .denied)
        let dotColor: Color = if status.isOn {
            .green
        } else if status.action != .none {
            .orange
        } else {
            .secondary
        }
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(status.text)
                    .font(.callout)
                    .foregroundStyle(status.isOn || status.action != .none ? .primary : .secondary)
                if let detail = status.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            switch status.action {
            case .none: EmptyView()
            case .makeVisible: Button("Make Visible") { nearbyGate.makeVisible() }.controlSize(.small)
            case .openLocalNetworkSettings:
                Button("Open Settings…") {
                    if let url = Self.localNetworkSettingsURL { NSWorkspace.shared.open(url) }
                }.controlSize(.small)
            }
        }
        .padding(.vertical, 1)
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
