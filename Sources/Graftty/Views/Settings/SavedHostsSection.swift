import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import SwiftUI

/// "This Mac connects to": the saved remote hosts, each with Update Runner…
/// (Linux runners with saved setup details) and Remove.
///
/// @spec REMOTE-33.55
/// The Devices pane shall show each saved host's connection status without a Connect or Retry control, and shall offer Update Runner only while that runner can be maintained.
struct SavedHostsSection: View {
    enum HostKind: Equatable { case mac, linuxRunner }

    @ObservedObject var model: RemoteMacsModel
    @ObservedObject var hostSheets: RemoteHostSheetController

    @State private var pendingRemoval: RemoteMac?
    @State private var removingHostIDs: Set<RemoteMacIdentity> = []
    @State private var removalErrors = RemovalErrors()

    /// Failed-removal messages keyed by host, so one host's retry or success
    /// never hides another host's failure.
    struct RemovalErrors: Equatable {
        private var byHost: [RemoteMacIdentity: String] = [:]
        private var order: [RemoteMacIdentity] = []

        struct Entry: Identifiable, Equatable {
            let id: RemoteMacIdentity
            let message: String
        }

        /// One entry per failing host, keyed by host so identical text from
        /// two hosts stays two rows.
        var entries: [Entry] { order.compactMap { host in byHost[host].map { Entry(id: host, message: $0) } } }

        mutating func fail(_ host: RemoteMacIdentity, _ message: String) {
            if byHost[host] == nil { order.append(host) }
            byHost[host] = message
        }

        /// Clears only `host`'s message (when its removal is retried or succeeds).
        mutating func retry(_ host: RemoteMacIdentity) {
            byHost[host] = nil
            order.removeAll { $0 == host }
        }
    }

    static func kind(of remote: RemoteMac, trustedLinuxHosts: [RemoteDeviceID: PinnedHost]) -> HostKind {
        trustedLinuxHosts[remote.id]?.kind == .linux ? .linuxRunner : .mac
    }

    static func removalConfirmation(label: String, kind: HostKind) -> (title: String, message: String) {
        let message = switch kind {
        case .mac:
            "Its terminals close on this Mac. \(label) still trusts this Mac until you remove this Mac under Settings → Devices there."
        case .linuxRunner:
            "Its terminals close on this Mac. The runner keeps this Mac's key, and the saved setup details behind Update Runner… are forgotten. Adding the runner again with an invite does not bring Update Runner… back."
        }
        return ("Remove \(label)?", message)
    }

    var body: some View {
        Section {
            if model.savedRemoteMacs.isEmpty {
                Text("No remote hosts added yet.")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            } else {
                // Two records can share a device ID, so key rows on the full identity.
                ForEach(model.savedRemoteMacs.map { (RemoteMacIdentity($0), $0) }, id: \.0) { row in
                    hostRow(row.1)
                }
            }
            ForEach(removalErrors.entries) { entry in
                Text(entry.message).foregroundStyle(.red).font(.caption)
            }
            Button("Add Remote Runner…") { hostSheets.presentLinuxHostSetup() }
        } header: {
            // The dialog hangs on the single header view: a Section-level
            // modifier can be applied once per row.
            Text("This Mac connects to")
                .confirmationDialog(
                    pendingRemoval.map { Self.removalConfirmation(label: $0.label, kind: kind(of: $0)).title } ?? "",
                    isPresented: Binding(
                        get: { pendingRemoval != nil },
                        set: { if !$0 { pendingRemoval = nil } }
                    ),
                    titleVisibility: .visible,
                    presenting: pendingRemoval
                ) { remote in
                    Button("Remove", role: .destructive) { remove(remote) }
                } message: { remote in
                    Text(Self.removalConfirmation(label: remote.label, kind: kind(of: remote)).message)
                }
        }
    }

    private func kind(of remote: RemoteMac) -> HostKind {
        Self.kind(of: remote, trustedLinuxHosts: model.trustedLinuxHosts)
    }

    private func hostRow(_ remote: RemoteMac) -> some View {
        let identity = RemoteMacIdentity(remote)
        let state = model.connectionState(for: identity)
        let feedFailure = model.paneFeedFailure(for: identity)
        let isRemoving = removingHostIDs.contains(identity)
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(remote.label).lineLimit(1)
                HStack(spacing: 5) {
                    Text(kind(of: remote) == .mac ? "Mac · " : "Linux runner · ")
                        .font(.caption).foregroundStyle(.secondary)
                    Circle().fill(feedFailure == nil ? state.statusColor : .orange).frame(width: 6, height: 6)
                    Text(feedFailure == nil ? state.statusText : "Worktree feed unavailable")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if model.maintenanceHost(for: remote) != nil {
                Button("Update Runner…") { hostSheets.presentMaintenance(for: remote) }
                    .controlSize(.small)
                    .accessibilityIdentifier("updateHost-\(remote.id.value)")
            }
            Button("Remove") { pendingRemoval = remote }
                .buttonStyle(.borderless)
                .disabled(isRemoving)
        }
        .padding(.vertical, 2)
        .help(feedFailure ?? remote.lastKnownBaseURL?.host ?? remote.label)
    }

    private func remove(_ remote: RemoteMac) {
        let identity = RemoteMacIdentity(remote)
        guard removingHostIDs.insert(identity).inserted else { return }
        removalErrors.retry(identity)
        Task { @MainActor in
            do {
                try await model.removeSavedHost(remote)
            } catch {
                removalErrors.fail(identity, "Could not remove \(remote.label): \(error.localizedDescription)")
            }
            removingHostIDs.remove(identity)
        }
    }
}
