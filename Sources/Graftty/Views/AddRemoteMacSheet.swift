import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

struct AddRemoteMacSheet: View {
    @ObservedObject var model: RemoteMacsModel
    let installLinux: () -> Void
    let onDismiss: () -> Void

    @FocusState private var inviteFieldFocused: Bool
    @State private var inviteText = ""
    @State private var isRedeemingInvite = false
    @State private var inviteError: String?
    @State private var waiting: InviteApprovalWaiting?
    @State private var redemption: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "network")
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                Text("Add Remote Host")
                    .font(.headline)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Invite")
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
                Text("Copy a one-time invite from Settings → Devices on another Mac, or from a Linux runner.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let waiting {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(waiting.title).font(.callout)
                        Text(waiting.instruction).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(waiting.codeDisplay)
                            .font(.system(size: 24, weight: .semibold, design: .monospaced))
                    }
                }
                if let inviteError {
                    Text(inviteError)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Button("Install on Linux via SSH…", action: installLinux)
                    .disabled(isRedeemingInvite)
                Spacer()
                Button("Cancel", role: .cancel) {
                    onDismiss()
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
        // Closing the sheet stops asking the host; a later Accept there must not pair this Mac.
        .onDisappear { redemption?.cancel() }
    }

    private func redeemInvite() {
        // Return reaches both the field's onSubmit and the default button;
        // an invite is single-use, so redeem it once.
        guard !isRedeemingInvite else { return }
        let text = inviteText
        inviteError = nil
        isRedeemingInvite = true
        redemption = Task { @MainActor in
            defer { isRedeemingInvite = false; waiting = nil }
            do {
                await model.loadSavedRemotes()
                let pins = PinnedHostStore(directory: PinnedHostStore.defaultDirectory)
                let saved = try await RunnerInviteRedemption(client: TailcatInviteClient(pinnedHostStore: pins)).redeem(
                    inviteText: text,
                    clientKey: try ClientIdentityStore(directory: ClientIdentityStore.defaultDirectory)
                        .loadOrGenerateAndPersist(),
                    clientDeviceID: try AppServices.localRemoteDeviceID(),
                    clientDisplayName: AppServices.localHostDisplayName(),
                    model: model,
                    onAwaitingApproval: { hostName, code in
                        Task { @MainActor in
                            // A late callback must not reappear after the attempt ended.
                            if isRedeemingInvite { waiting = InviteApprovalWaiting(hostName: hostName, code: code) }
                        }
                    }
                )
                Task { _ = try? await model.connect(to: saved) }
                onDismiss()
            } catch is CancellationError {
            } catch {
                inviteError = LinuxHostSetupError.message(for: error)
            }
        }
    }
}
