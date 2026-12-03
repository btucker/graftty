import AppKit
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import SwiftUI

/// The "Nearby" section of the Devices pane: Macs on this network whose own
/// Devices pane is open, each with Connect.
///
/// @spec REMOTE-35.22
/// When this Mac leaves the Devices pane or closes the Settings window while it is asking a nearby host to pair, the application shall stop asking.
struct NearbyHostsSection: View {
    @ObservedObject var browser: NearbyHostBrowser
    @ObservedObject var model: RemoteMacsModel
    /// This Mac's own device ID, so it never lists itself.
    let ownDeviceID: String?

    @State private var waiting: InviteApprovalWaiting?
    @State private var connectingID: String?
    @State private var connectingName = ""
    @State private var errorMessage: String?
    @State private var attempt: Task<Void, Never>?
    @State private var confirmation: NearbyCodeConfirmation?
    @State private var confirmed = false

    var body: some View {
        Section {
            if let connectingID {
                waitingRow(hostID: connectingID)
            }
            let rows = NearbyHostRows.rows(found: browser.hosts, savedDeviceIDs: Set(model.savedRemoteMacs.map(\.id.value)),
                                           ownDeviceID: ownDeviceID)
            ForEach(rows) { row in
                LabeledContent {
                    if row.isAdded {
                        Text(NearbyHostRows.alreadyAdded).foregroundStyle(.secondary)
                    } else {
                        Button(NearbyHostRows.connect) { connect(to: row.host) }.disabled(connectingID != nil)
                    }
                } label: {
                    Label(row.host.displayName, systemImage: "desktopcomputer")
                }
            }
            if rows.isEmpty, connectingID == nil { emptyState }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        } header: {
            // On the one header view, so it is heard once and not once per row.
            Text("Nearby").onHostWindowClose { attempt?.cancel() }
        }
        // Leaving the pane stops asking; a later Accept there must not pair this Mac.
        // Closing the window leaves it too, though the pane stays mounted behind it.
        .onDisappear { attempt?.cancel() }
    }

    @ViewBuilder private var emptyState: some View {
        switch browser.state {
        case .denied:
            Text("Graftty needs Local Network access to find hosts nearby.").font(.callout).foregroundStyle(.secondary)
        case .failed(let message):
            Text("Could not look for hosts on this network: \(message)").font(.callout).foregroundStyle(.secondary)
        case .stopped:
            Text("Not looking while this Mac is not visible.").font(.callout).foregroundStyle(.secondary)
        case .looking:
            VStack(alignment: .leading, spacing: 2) {
                Text(NearbyHostRows.lookingTitle).font(.callout).foregroundStyle(.secondary)
                Text(NearbyHostRows.lookingHint).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func waitingRow(hostID: String) -> some View {
        HStack(alignment: .top) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 4) {
                if let waiting {
                    Text(confirmed ? waiting.title : NearbyHostRows.confirmTitle(hostName: waiting.hostName))
                    Text(confirmed ? waiting.instruction : NearbyHostRows.confirmInstruction(hostName: waiting.hostName))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(waiting.codeDisplay).font(.system(size: 22, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    if !confirmed {
                        Button(NearbyHostRows.codesMatch) {
                            confirmed = true
                            confirmation?.resolve(true)
                        }.controlSize(.small)
                    }
                } else {
                    Text("Asking \(connectingName)…")
                }
            }
            Spacer()
            Button("Cancel") { attempt?.cancel() }.controlSize(.small)
        }
    }

    private func connect(to host: NearbyHost) {
        guard connectingID == nil else { return }
        connectingID = host.id
        connectingName = host.displayName
        errorMessage = nil
        let confirmation = NearbyCodeConfirmation()
        self.confirmation = confirmation
        confirmed = false
        attempt = Task { @MainActor in
            defer { connectingID = nil; waiting = nil; self.confirmation = nil }
            do {
                await model.loadSavedRemotes()
                let pins = PinnedHostStore(directory: PinnedHostStore.defaultDirectory)
                let paired = try await NearbyPairingFlow(inviteClient: TailcatInviteClient(pinnedHostStore: pins)).pair(
                    with: host,
                    clientKey: try ClientIdentityStore(directory: ClientIdentityStore.defaultDirectory).loadOrGenerateAndPersist(),
                    deviceID: try AppServices.localRemoteDeviceID(), displayName: AppServices.localHostDisplayName(), kind: .mac,
                    onCode: { code in
                        Task { @MainActor in
                            // A late callback must not reappear after the attempt ended.
                            if connectingID == host.id { waiting = InviteApprovalWaiting(hostName: host.displayName, code: code) }
                        }
                    },
                    confirm: { await confirmation.value() })
                try Task.checkCancellation()
                let saved = try RunnerInviteRedemption(client: TailcatInviteClient(pinnedHostStore: pins)).save(
                    identity: paired.invite.identity, endpoint: paired.invite.endpoint, hostKind: .mac, model: model)
                Task { _ = try? await model.connect(to: saved) }
            } catch is CancellationError {
            } catch {
                errorMessage = LinuxHostSetupError.message(for: error)
            }
        }
    }
}

extension View {
    /// Runs `action` when the window this view is in closes. Settings keeps a
    /// pane mounted behind its closed window, so `onDisappear` never reports that.
    func onHostWindowClose(perform action: @escaping () -> Void) -> some View {
        modifier(HostWindowCloseModifier(action: action))
    }
}

private struct HostWindowCloseModifier: ViewModifier {
    let action: () -> Void
    @State private var hostWindow = WeakWindow()

    func body(content: Content) -> some View {
        content
            .background(HostWindowReader { hostWindow.window = $0 })
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
                if let window = hostWindow.window, (note.object as? NSWindow) === window { action() }
            }
    }
}
