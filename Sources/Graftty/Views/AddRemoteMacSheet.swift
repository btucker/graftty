import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

struct AddRemoteMacSheet: View {
    @ObservedObject var model: RemoteMacsModel
    let onCancel: () -> Void
    let onPaired: () -> Void

    @FocusState private var inviteFieldFocused: Bool
    @State private var inviteText = ""
    @State private var isRedeemingInvite = false
    @State private var inviteError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "laptopcomputer.and.arrow.down")
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                Text("Add Remote Host")
                    .font(.headline)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Tailcat Invite")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                TextField("graftty-invite-1:…", text: $inviteText)
                    .textFieldStyle(.roundedBorder)
                    .focused($inviteFieldFocused)
                    .disabled(isRedeemingInvite)
                    .onSubmit {
                        if HostInvite.looksLikeInvite(inviteText) && !isRedeemingInvite {
                            redeemInvite()
                        }
                    }
                Text("Copy a one-time Tailcat invite from Graftty Settings on another Mac or from a Linux runner.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let inviteError {
                    Text(inviteError)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    redeemInvite()
                } label: {
                    if isRedeemingInvite {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Add", systemImage: "link")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isRedeemingInvite || !HostInvite.looksLikeInvite(inviteText))
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            inviteFieldFocused = true
        }
    }

    private func redeemInvite() {
        // Return reaches both the field's onSubmit and the default button;
        // an invite is single-use, so redeem it once.
        guard !isRedeemingInvite else { return }
        let text = inviteText
        inviteError = nil
        isRedeemingInvite = true
        Task { @MainActor in
            defer { isRedeemingInvite = false }
            do {
                await model.loadSavedRemotes()
                let pins = PinnedHostStore(directory: PinnedHostStore.defaultDirectory)
                let saved = try await RunnerInviteRedemption(pinnedHostStore: pins).redeem(
                    inviteText: text,
                    client: TailcatInviteClient(pinnedHostStore: pins),
                    clientKey: try ClientIdentityStore(directory: ClientIdentityStore.defaultDirectory)
                        .loadOrGenerateAndPersist(),
                    clientDeviceID: try AppServices.localRemoteDeviceID(),
                    clientDisplayName: AppServices.localHostDisplayName(),
                    model: model
                )
                Task { _ = try? await model.connect(to: saved) }
                onPaired()
            } catch {
                inviteError = LinuxHostSetupError.message(for: error)
            }
        }
    }
}
