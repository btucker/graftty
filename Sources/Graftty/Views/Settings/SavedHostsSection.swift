import AppKit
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

    static func kind(pairedKind: RemoteDeviceKind?) -> HostKind {
        pairedKind == .linux ? .linuxRunner : .mac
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
                VStack(alignment: .leading, spacing: 2) {
                    Text("No remote hosts added yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("Paste an invite or add a Linux runner to connect.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            } else {
                // Two records can share a device ID, so key rows on the full identity.
                ForEach(model.savedRemoteMacs.map { (RemoteMacIdentity($0), $0) }, id: \.0) { row in
                    hostRow(row.1)
                    let peer = RemoteMacConnectionSummary.ID(deviceID: row.1.id, fingerprint: row.1.fingerprint)
                    let permissions = model.compute.permissions
                    if permissions.enabled(peer) {
                        LabeledContent {
                            Button("Revoke") { permissions.revoke(peer) }
                        } label: {
                            Text("Compute Expansion · \(row.1.label)")
                            Text("Automatic when this Mac is busy. Revoking stops new transfers. Work already sent can finish.")
                        }
                    } else if permissions.blocked(peer) {
                        LabeledContent("Compute Expansion · \(row.1.label)") {
                            Button("Allow Requests") { permissions.forget(peer) }
                        }
                    }
                }
            }
            ForEach(removalErrors.entries) { entry in
                Text(entry.message).foregroundStyle(.red).font(.caption)
            }
            LabeledContent {
                Button("Add Remote Runner…") { hostSheets.presentLinuxHostSetup() }
            } label: {
                Text("Linux runner")
                Text("Set up a headless Linux host over SSH.")
            }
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
        Self.kind(pairedKind: model.pairedKind(for: remote))
    }

    private func hostRow(_ remote: RemoteMac) -> some View {
        let identity = RemoteMacIdentity(remote)
        let state = model.connectionState(for: identity)
        let feedFailure = model.paneFeedFailure(for: identity)
        let isRemoving = removingHostIDs.contains(identity)
        let pairedKind = model.pairedKind(for: remote)
        let canMaintain = model.maintenanceHost(for: remote) != nil
        return HStack(alignment: .center, spacing: 10) {
            SettingsIconBadge(deviceKind: pairedKind)

            VStack(alignment: .leading, spacing: 2) {
                Text(remote.label)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text(pairedKind?.displayLabel ?? "Host")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SettingsStatusIndicator(
                        color: feedFailure == nil ? state.statusColor : .orange,
                        text: feedFailure == nil ? state.statusText : "Worktree feed unavailable"
                    )
                }
                if pairedKind == .linux, state == .connected {
                    ContainerUpdateControls { request in
                        try await model.sendWorktreeManagement(identity: identity, request: request)
                    }
                    .id(identity)
                    .disabled(isRemoving)
                }
            }
            Spacer(minLength: 8)
            if canMaintain {
                Button("Update Runner…") { hostSheets.presentMaintenance(for: remote) }
                    .controlSize(.small)
                    .accessibilityIdentifier("updateHost-\(remote.id.value)")
            }
            Button("Rename…") { rename(remote) }
                .controlSize(.small)
                .disabled(isRemoving)
            Button("Remove") { pendingRemoval = remote }
                .controlSize(.small)
                .disabled(isRemoving)
        }
        .padding(.vertical, 3)
        .help(feedFailure ?? remote.lastKnownBaseURL?.host ?? remote.label)
        .contextMenu {
            Button("Rename…") { rename(remote) }.disabled(isRemoving)
            if canMaintain {
                Button("Update Runner…") { hostSheets.presentMaintenance(for: remote) }
            }
            Button("Remove…", role: .destructive) { pendingRemoval = remote }
                .disabled(isRemoving)
        }
    }

    private func rename(_ remote: RemoteMac) {
        DisplayNamePrompt.present(title: "Rename Remote Host", name: remote.label, in: NSApp.keyWindow) { name in
            try await model.renameSavedRemote(identity: RemoteMacIdentity(remote), name: name)
        }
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

/// Older runners omit the capability from their existing presentation reply.
private struct ContainerUpdateControls: View {
    let send: @MainActor (WorktreeManagementRequest) async throws -> WorktreeManagementResponse
    @State private var status: RunnerUpdateStatus?
    @State private var sending = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let status {
                HStack {
                    Toggle("Automatically update runner", isOn: Binding(
                        get: { status.automatic },
                        set: { submit(.automatic($0)) }
                    ))
                    .toggleStyle(.checkbox)
                    Button("Update Now") { submit(.checkNow) }
                        .buttonStyle(.borderless)
                        .disabled(status.phase == .checking || status.phase == .waiting)
                }
                .controlSize(.small)
                .disabled(sending)
                Text("v\(status.version) · \(failure ?? message(status.phase))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: status?.phase) {
            if status == nil { await perform(.hostPresentation) }
            while let status, !Task.isCancelled {
                let pending = status.phase == .checking || status.phase == .waiting
                do { try await Task.sleep(for: .seconds(pending ? 4 : 60)) } catch { return }
                if !sending { await perform(.hostPresentation) }
            }
        }
        .help("Check for stable Graftty updates and, on supported images, native Claude Code updates. Checks wait for all panes to close.")
    }

    private func message(_ phase: RunnerUpdateStatus.Phase) -> String {
        switch phase {
        case .idle: "Updates install when all panes are closed."
        case .checking: "Checking for updates…"
        case .waiting: "Waiting for all panes to close."
        case .current: "Up to date."
        case .failed: "Update failed. Check the container logs."
        case .updated: "Update installed."
        }
    }

    private func submit(_ action: RunnerUpdateAction) {
        Task { await perform(.runnerUpdate(action)) }
    }

    private func perform(_ request: WorktreeManagementRequest) async {
        guard !sending else { return }
        sending = true
        defer { sending = false }
        do {
            switch try await send(request) {
            case .hostPresentation(let presentation):
                status = presentation.runnerUpdate
                failure = nil
            case .error(_, let message, _, _): failure = message
            default: failure = "Unexpected runner reply."
            }
        } catch {
            failure = "Could not reach the runner. Reconnect and retry."
        }
    }
}
