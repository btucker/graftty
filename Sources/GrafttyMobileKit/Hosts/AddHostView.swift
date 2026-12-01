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
                    Button("Connect with Tailcat Invite") {
                        redeemInvite()
                    }
                    .disabled(isRedeemingInvite || !HostInvite.looksLikeInvite(inviteText))
                } header: {
                    Text("Tailcat Invite")
                } footer: {
                    Text("Copy a one-time Tailcat invite from Graftty Settings on a Mac or from a Linux runner to connect directly over Tailcat.")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Pair a Host")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .overlay {
                if isRedeemingInvite {
                    ProgressView("Connecting over Tailcat…")
                        .padding()
                        .background(.regularMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    private func redeemInvite() {
        let trimmed = inviteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HostInvite.looksLikeInvite(trimmed) else {
            errorMessage = RunnerInviteError.malformed.localizedDescription
            return
        }
        errorMessage = nil
        isRedeemingInvite = true
        let deviceName = UIDevice.current.name
        let deviceKind: RemoteDeviceKind = UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone
        Task {
            defer { isRedeemingInvite = false }
            do {
                let stores = ClientRemoteStores(directory: ClientIdentityStore.defaultDirectory)
                let clientKey = try stores.identityStore.loadOrGenerateAndPersist()
                let clientDeviceID = try stores.deviceIDStore.loadOrGenerateAndPersist()
                let client = TailcatInviteClient(pinnedHostStore: stores.pinnedHostStore)
                let pinned = try await client.redeem(
                    inviteText: trimmed,
                    clientKey: clientKey,
                    clientDeviceID: clientDeviceID,
                    clientDisplayName: deviceName,
                    clientDeviceKind: deviceKind
                )
                let host = Host(
                    label: pinned.displayName,
                    baseURL: pinned.routes.first?.baseURL ?? pinned.pairingURL,
                    routes: pinned.routes,
                    remoteDeviceID: pinned.id
                )
                try onSave(host)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
#endif
