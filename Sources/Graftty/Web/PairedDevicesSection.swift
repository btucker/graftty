import SwiftUI
import GrafttyKit
import GrafttyHostAgent
import GrafttyProtocol

/// Weak holder so section state never keeps the Settings window alive.
final class WeakWindow {
    weak var window: NSWindow?
}

/// Reports the `NSWindow` its zero-size background view lives in.
struct HostWindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = ReaderView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ReaderView: NSView {
        var onWindow: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Deferred: this can run inside a SwiftUI update pass.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onWindow?(self.window)
            }
        }
    }
}

// MARK: - PairedDevicesSection

/// "Can connect to this Mac" settings section: the devices that hold trust in
/// this Mac.
///
/// @spec REMOTE-33.53
/// When the Settings window becomes key, the application shall reload the list of devices that can connect to this Mac.
struct PairedDevicesSection: View {
    let trustedPeerStore: TrustedPeerStore
    /// Same instance `WebRTCHostAgent` registers its live SSH connection
    /// into (REMOTE-3.1). `remove(_:)` revokes here right after a
    /// successful `trustedPeerStore.remove` so the peer's live session
    /// drops immediately instead of surviving until its next userauth
    /// attempt fails.
    let sshConnectionRegistry: SSHConnectionRegistry
    /// Changes when a device was just accepted, so the list reloads.
    var reloadToken: Int = 0

    @State private var peers: [TrustedPeer] = []
    @State private var listError: String?
    /// The window hosting this section; only its becoming key refreshes peers.
    @State private var hostWindow = WeakWindow()
    /// Peer whose detail popover is currently open.
    @State private var inspectedPeerID: RemoteDeviceID?
    @State private var approvalPeer: TrustedPeer?
    @State private var showingApproval = false
    @State private var approvalAddress = ""
    @State private var approvalPort = ""

    /// Guards against a double-tap on a single row's Remove button firing
    /// two overlapping `performRemove` calls: `remove(_:)` spawns a `Task`
    /// with an `await revoke` suspension, and `TrustedPeerStore.remove` is
    /// not idempotent (a second call for the same id throws `.notFound`),
    /// which without this guard surfaces as a false "Could not remove"
    /// error flash on the second tap.
    @State private var removingPeerIDs: Set<RemoteDeviceID> = []

    var body: some View {
        Section {
            errorText(listError)
            if peers.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("No paired devices yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("Copy an invite above or pair from a nearby device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            } else {
                ForEach(peers) { peer in
                    peerRow(peer)
                }
            }
        } header: {
            // The lifecycle hooks live on the single header view so the
            // refresh runs once, not once per row of the section.
            HStack(alignment: .firstTextBaseline) {
                Text("Can connect to this Mac")
                Spacer()
                if !peers.isEmpty {
                    Text("Port forwarding")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 32)
                }
            }
            .background(HostWindowReader { hostWindow.window = $0 })
            .onAppear { refreshPeers() }
            .onChange(of: reloadToken) { _, _ in refreshPeers() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                if let window = hostWindow.window, (note.object as? NSWindow) === window { refreshPeers() }
            }
        }
        .alert("Approve a port endpoint", isPresented: $showingApproval, presenting: approvalPeer) { peer in
            TextField("Numeric IP address", text: $approvalAddress)
            TextField("TCP port", text: $approvalPort)
            Button("Approve for 15 minutes") { approveEndpoint(for: peer) }
            Button("Cancel", role: .cancel) {}
        } message: { peer in
            Text("Allow \(peer.displayName) to connect to this exact address and port through this Mac.")
        }
    }

    /// Shared rendering for the section's inline error rows (coordinator
    /// failures, peer-list load/remove failures). `nil` renders nothing.
    @ViewBuilder private func errorText(_ message: String?) -> some View {
        if let message {
            Text(message).foregroundStyle(.red).font(.caption)
        }
    }

    private func portBinding(for peer: TrustedPeer) -> Binding<PairedDeviceCapabilities.PortTunnel> {
        Binding(
            get: { peer.capabilities.portTunnel },
            set: { updatePortPermission(peer, permission: $0) }
        )
    }

    @ViewBuilder private func peerRow(_ peer: TrustedPeer) -> some View {
        let isBusy = removingPeerIDs.contains(peer.id)
        let pairedRelative = Self.relativeFormatter.localizedString(for: peer.pairedAt, relativeTo: Date())
        HStack(alignment: .center, spacing: 10) {
            SettingsIconBadge(deviceKind: peer.kind)

            VStack(alignment: .leading, spacing: 2) {
                Text(peer.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Text(peer.kind.displayLabel)
                    Text("·")
                    Text("Paired \(pairedRelative)")
                    Text("·")
                    Text(SettingsFingerprintFormat.short(peer.fingerprint))
                        .font(.system(.caption, design: .monospaced))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Picker("Port forwarding", selection: portBinding(for: peer)) {
                Text("Ask through host").tag(PairedDeviceCapabilities.PortTunnel.askEachTime)
                Text("Allow localhost").tag(PairedDeviceCapabilities.PortTunnel.allowedLoopback)
                Text("Disabled").tag(PairedDeviceCapabilities.PortTunnel.disabled)
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 146)
            .disabled(isBusy)
            .help("Changing port forwarding disconnects the device. Reconnect to use the new setting.")

            Button {
                inspectedPeerID = peer.id
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Device details and removal")
            .accessibilityLabel("Details for \(peer.displayName)")
            .disabled(isBusy)
            .popover(
                isPresented: Binding(
                    get: { inspectedPeerID == peer.id },
                    set: { if !$0 && inspectedPeerID == peer.id { inspectedPeerID = nil } }
                ),
                arrowEdge: .trailing
            ) {
                PairedDeviceDetailPopover(
                    peer: peer,
                    portSelection: portBinding(for: peer),
                    isBusy: isBusy,
                    relativePairedDate: pairedRelative,
                    onApprovePort: { beginEndpointApproval(for: peer) },
                    onRemove: {
                        inspectedPeerID = nil
                        remove(peer)
                    }
                )
            }
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button("Device Details…") { inspectedPeerID = peer.id }
                .disabled(isBusy)
            Button("Copy Fingerprint") { Pasteboard.copy(peer.fingerprint.display) }
            Menu("Port Forwarding") {
                portMenuButton(peer, title: "Ask through host", permission: .askEachTime)
                portMenuButton(peer, title: "Allow localhost", permission: .allowedLoopback)
                portMenuButton(peer, title: "Disabled", permission: .disabled)
                if peer.capabilities.portTunnel == .askEachTime {
                    Button("Approve a port endpoint…") { beginEndpointApproval(for: peer) }
                }
            }
            .disabled(isBusy)
            Divider()
            Button("Remove Device", role: .destructive) { remove(peer) }
                .disabled(isBusy)
        }
    }

    @ViewBuilder
    private func portMenuButton(
        _ peer: TrustedPeer,
        title: String,
        permission: PairedDeviceCapabilities.PortTunnel
    ) -> some View {
        Button {
            if peer.capabilities.portTunnel != permission {
                updatePortPermission(peer, permission: permission)
            }
        } label: {
            if peer.capabilities.portTunnel == permission {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    // MARK: - Actions

    private func beginEndpointApproval(for peer: TrustedPeer) {
        inspectedPeerID = nil
        approvalPeer = peer
        approvalAddress = ""
        approvalPort = ""
        showingApproval = true
    }

    private func approveEndpoint(for peer: TrustedPeer) {
        let approvals = BrowserTunnelApprovalStore.shared
        let revision = approvals.revision(for: peer.id)
        let address = approvalAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(approvalPort.trimmingCharacters(in: .whitespacesAndNewlines)),
              let endpoint = BrowserDestination(host: address, port: Int(port)),
              !endpoint.usesLocalhostName, endpoint.numericHost != nil, !endpoint.isBlocked else {
            listError = "Enter a permitted numeric IP address and a TCP port between 1 and 65535."
            return
        }
        guard let current = try? trustedPeerStore.get(id: peer.id), current.fingerprint == peer.fingerprint,
              current.capabilities.portTunnel == .askEachTime,
              approvals.approve(deviceID: peer.id, host: endpoint.host, port: port, until: .now.addingTimeInterval(900),
                                requiredRevision: revision, hostConfirmed: true) else {
            listError = "This device’s port forwarding permission changed."
            return
        }
        listError = nil
    }

    private func updatePortPermission(_ peer: TrustedPeer, permission: PairedDeviceCapabilities.PortTunnel) {
        guard !removingPeerIDs.contains(peer.id) else { return }
        removingPeerIDs.insert(peer.id)
        Task {
            if let error = await Self.performPortPermissionUpdate(peerID: peer.id, permission: permission,
                store: trustedPeerStore, revoke: { await sshConnectionRegistry.revoke(deviceID: $0) }) {
                listError = "Could not change port forwarding: \(error.localizedDescription)"
            } else { refreshPeers() }
            removingPeerIDs.remove(peer.id)
        }
    }

    static func performPortPermissionUpdate(peerID: RemoteDeviceID,
        permission: PairedDeviceCapabilities.PortTunnel, store: TrustedPeerStore,
        revoke: (RemoteDeviceID) async -> Void) async -> Swift.Error? {
        do {
            guard var current = try store.get(id: peerID) else { throw TrustedPeerStore.Error.notFound }
            current.capabilities.portTunnel = permission
            try store.update(current)
        } catch { return error }
        await revoke(peerID)
        return nil
    }

    private func remove(_ peer: TrustedPeer) {
        guard !removingPeerIDs.contains(peer.id) else { return }
        removingPeerIDs.insert(peer.id)
        Task {
            let error = await Self.performRemove(
                peerID: peer.id,
                store: trustedPeerStore,
                revoke: { await sshConnectionRegistry.revoke(deviceID: $0) }
            )
            if let error {
                listError = "Could not remove device: \(error)"
            } else {
                // Drop the removed peer locally first: `refreshPeers()`
                // re-reads `trustedPeerStore.list()` below, but if that
                // read throws (corrupt/racing file), its `catch` only sets
                // `listError` and leaves `peers` untouched — without this,
                // the just-removed-and-revoked device would keep rendering
                // as live. Removing it here means the UI reflects the
                // successful removal regardless of whether the reload
                // succeeds; `refreshPeers()` then reconciles the rest of
                // the list on success.
                peers.removeAll { $0.id == peer.id }
                refreshPeers()
            }
            removingPeerIDs.remove(peer.id)
        }
    }

    /// Extracted from `remove(_:)` for testability (SwiftUI view actions
    /// aren't directly unit-testable). Removes `peerID` from `store`
    /// first; `revoke` only runs on a SUCCESSFUL removal — a peer that
    /// fails to leave the trust store is still considered paired, so its
    /// live connection must not be killed. Returns the store error (if
    /// any) rather than throwing so the caller can render it inline.
    static func performRemove(
        peerID: RemoteDeviceID,
        store: TrustedPeerStore,
        revoke: (RemoteDeviceID) async -> Void
    ) async -> Swift.Error? {
        do {
            try store.remove(id: peerID)
        } catch {
            return error
        }
        await revoke(peerID)
        return nil
    }

    private func refreshPeers() {
        do {
            peers = try trustedPeerStore.list()
            listError = nil
        } catch {
            listError = "Could not load paired devices: \(error)"
        }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()
}

// MARK: - PairedDeviceDetailPopover

/// Inspector popover for a paired device: full SHA-256 fingerprint with copy,
/// port forwarding control with explanation, and destructive removal.
private struct PairedDeviceDetailPopover: View {
    let peer: TrustedPeer
    let portSelection: Binding<PairedDeviceCapabilities.PortTunnel>
    let isBusy: Bool
    let relativePairedDate: String
    let onApprovePort: () -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                SettingsIconBadge(deviceKind: peer.kind, tint: .accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.displayName)
                        .font(.headline)
                        .lineLimit(2)
                    Text("\(peer.kind.displayLabel) · Paired \(relativePairedDate)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(peer.pairedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("Port forwarding") {
                    Picker("Port forwarding", selection: portSelection) {
                        Text("Ask through host").tag(PairedDeviceCapabilities.PortTunnel.askEachTime)
                        Text("Allow localhost").tag(PairedDeviceCapabilities.PortTunnel.allowedLoopback)
                        Text("Disabled").tag(PairedDeviceCapabilities.PortTunnel.disabled)
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(isBusy)
                }
                if peer.capabilities.portTunnel == .askEachTime {
                    Button("Approve a port endpoint…", action: onApprovePort)
                        .disabled(isBusy)
                }
                Text("Changing this permission disconnects the device. Reconnect to use the new setting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Key fingerprint")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    SettingsCopyButton(
                        value: peer.fingerprint.display,
                        helpText: "Copy fingerprint",
                        accessibilityText: "Copy fingerprint"
                    )
                }
                SettingsCodeWell(padding: 8) {
                    Text(SettingsFingerprintFormat.multiline(peer.fingerprint))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Divider()

            HStack(alignment: .center, spacing: 12) {
                Text("Disconnects immediately. The device must pair again to reconnect.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Remove", role: .destructive, action: onRemove)
                    .disabled(isBusy)
            }
        }
        .padding(16)
        .frame(width: 340)
    }
}
