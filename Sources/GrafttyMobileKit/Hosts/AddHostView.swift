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
    @State private var redemption: Task<Void, Never>?
    @Environment(\.scenePhase) private var scenePhase

    public let onSave: (Host) throws -> Void

    public init(onSave: @escaping (Host) throws -> Void) {
        self.onSave = onSave
    }

    public var body: some View {
        NavigationStack {
            List {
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
                    Text("Copy a one-time invite from Graftty Settings → Devices on a Mac, or from a Linux runner. A Mac asks you to accept this device in that same pane.")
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
            .onDisappear { stopRedeeming() }
            .onChange(of: scenePhase) { _, phase in if phase == .background { stopRedeeming() } }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .overlay {
                if let waiting {
                    VStack(spacing: 8) {
                        ProgressView(waiting.title)
                        Text(waiting.instruction).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Text(waiting.codeDisplay)
                            .font(.system(size: 30, weight: .semibold, design: .monospaced))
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
