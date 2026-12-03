#if canImport(UIKit)
import GrafttyProtocol
import GrafttyRemoteClient
import SwiftUI
import UIKit

/// Tailcat invite host onboarding for both Macs and Linux runners.
public struct AddHostView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var inviteText = ""
    @State private var isRedeemingInvite = false
    @State private var errorMessage: String?
    @State private var waiting: InviteApprovalWaiting?
    /// Set while a nearby attempt waits for the person here to confirm the code.
    @State private var nearbyConfirmation: NearbyCodeConfirmation?
    @State private var redemption: Task<Void, Never>?
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var nearby = NearbyHostBrowser()

    public let onSave: (Host) throws -> Void
    /// Device IDs of hosts already saved here, shown as already added.
    public let savedDeviceIDs: Set<String>

    public init(savedDeviceIDs: Set<String> = [], onSave: @escaping (Host) throws -> Void) {
        self.savedDeviceIDs = savedDeviceIDs
        self.onSave = onSave
    }

    public var body: some View {
        NavigationStack {
            List {
                nearbySection

                Section {
                    TextField("graftty-invite-1:…", text: $inviteText)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .disabled(isRedeemingInvite)
                    Button("Connect with Invite") {
                        redeemInvite()
                    }
                    .disabled(isRedeemingInvite || !HostInvite.looksLikeInvite(inviteText))
                } header: {
                    Text("Invite")
                } footer: {
                    Text("Works from any network. Copy a one-time invite from Graftty Settings → Devices on a Mac, or from a Linux runner. A Mac asks you to accept this device in that same pane.")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Pair a Host")
            // Leaving this screen or the app stops asking the host; a later
            // Accept there must not pair a device nobody is watching.
            .onAppear { nearby.start() }
            .onDisappear { stopRedeeming(); nearby.stop() }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background: stopRedeeming(); nearby.stop()
                case .active: nearby.start()
                default: break
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .overlay {
                if let waiting {
                    VStack(spacing: 8) {
                        if nearbyConfirmation == nil {
                            ProgressView(waiting.title)
                        } else {
                            Text(NearbyHostRows.confirmTitle(hostName: waiting.hostName)).font(.headline)
                        }
                        Text(nearbyConfirmation == nil ? waiting.instruction
                             : NearbyHostRows.confirmInstruction(hostName: waiting.hostName))
                            .font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Text(waiting.codeDisplay)
                            .font(.system(size: 30, weight: .semibold, design: .monospaced))
                        if let confirmation = nearbyConfirmation {
                            Button(NearbyHostRows.codesMatch) {
                                nearbyConfirmation = nil
                                confirmation.resolve(true)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding()
                    .background(.regularMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding()
                } else if isRedeemingInvite {
                    ProgressView("Connecting…")
                        .padding()
                        .background(.regularMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    @ViewBuilder private var nearbySection: some View {
        Section {
            let rows = NearbyHostRows.rows(found: nearby.hosts, savedDeviceIDs: savedDeviceIDs, ownDeviceID: nil)
            ForEach(rows) { row in
                HStack {
                    Label(row.host.displayName, systemImage: "desktopcomputer")
                    Spacer()
                    if row.isAdded {
                        Text(NearbyHostRows.alreadyAdded).foregroundStyle(.secondary)
                    } else {
                        Button(NearbyHostRows.connect) { connectNearby(row.host) }
                            .buttonStyle(.borderless)
                            .disabled(isRedeemingInvite)
                    }
                }
            }
            if rows.isEmpty {
                switch nearby.state {
                case .denied:
                    Text("Graftty needs Local Network access to find hosts nearby.")
                    if let settings = URL(string: UIApplication.openSettingsURLString) {
                        Link("Open Settings", destination: settings)
                    }
                case .failed(let message):
                    Text("Could not look for hosts on this network: \(message)").foregroundStyle(.secondary)
                case .looking, .stopped:
                    VStack(alignment: .leading, spacing: 4) {
                        Text(NearbyHostRows.lookingTitle)
                        Text(NearbyHostRows.lookingHint).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Nearby")
        }
    }

    /// Asks a Mac found on this network. A person accepts on that Mac; no invite is typed.
    private func connectNearby(_ found: NearbyHost) {
        guard !isRedeemingInvite else { return }
        errorMessage = nil
        isRedeemingInvite = true
        // Walking to the Mac to accept takes longer than the screen stays on.
        UIApplication.shared.isIdleTimerDisabled = true
        let deviceName = UIDevice.current.name
        let deviceKind: RemoteDeviceKind = UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone
        let confirmation = NearbyCodeConfirmation()
        nearbyConfirmation = confirmation
        redemption = Task {
            defer {
                isRedeemingInvite = false
                waiting = nil
                nearbyConfirmation = nil
                UIApplication.shared.isIdleTimerDisabled = false
            }
            do {
                let stores = ClientRemoteStores(directory: ClientIdentityStore.defaultDirectory)
                let paired = try await NearbyPairingFlow(inviteClient: TailcatInviteClient(pinnedHostStore: stores.pinnedHostStore)).pair(
                    with: found,
                    clientKey: try stores.identityStore.loadOrGenerateAndPersist(),
                    deviceID: try stores.deviceIDStore.loadOrGenerateAndPersist(),
                    displayName: deviceName, kind: deviceKind,
                    onCode: { code in
                        Task { @MainActor in
                            if isRedeemingInvite { waiting = InviteApprovalWaiting(hostName: found.displayName, code: code) }
                        }
                    },
                    confirm: { await confirmation.value() })
                let pinned = paired.pinned
                try Task.checkCancellation()
                try onSave(Host(label: pinned.displayName, baseURL: pinned.routes.first?.baseURL ?? pinned.pairingURL,
                                routes: pinned.routes, remoteDeviceID: pinned.id))
                dismiss()
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func stopRedeeming() {
        redemption?.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func redeemInvite() {
        let trimmed = inviteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HostInvite.looksLikeInvite(trimmed), let invite = try? HostInvite(parsing: trimmed) else {
            errorMessage = RunnerInviteError.malformed.localizedDescription
            return
        }
        errorMessage = nil
        isRedeemingInvite = true
        // Walking to the Mac to accept takes longer than the screen stays on.
        UIApplication.shared.isIdleTimerDisabled = true
        let deviceName = UIDevice.current.name
        let deviceKind: RemoteDeviceKind = UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone
        redemption = Task {
            defer {
                isRedeemingInvite = false
                waiting = nil
                UIApplication.shared.isIdleTimerDisabled = false
            }
            do {
                let stores = ClientRemoteStores(directory: ClientIdentityStore.defaultDirectory)
                let clientKey = try stores.identityStore.loadOrGenerateAndPersist()
                let clientDeviceID = try stores.deviceIDStore.loadOrGenerateAndPersist()
                let client = TailcatInviteClient(pinnedHostStore: stores.pinnedHostStore)
                let hostName = invite.identity.displayName
                let pinned = try await client.redeem(
                    invite: invite,
                    clientKey: clientKey,
                    clientDeviceID: clientDeviceID,
                    clientDisplayName: deviceName,
                    clientDeviceKind: deviceKind,
                    onAwaitingApproval: { code in
                        Task { @MainActor in
                            if isRedeemingInvite { waiting = InviteApprovalWaiting(hostName: hostName, code: code) }
                        }
                    }
                )
                let host = Host(
                    label: pinned.displayName,
                    baseURL: pinned.routes.first?.baseURL ?? pinned.pairingURL,
                    routes: pinned.routes,
                    remoteDeviceID: pinned.id
                )
                try Task.checkCancellation()
                try onSave(host)
                dismiss()
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
#endif
