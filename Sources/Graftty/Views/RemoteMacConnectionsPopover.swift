import AppKit
import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

struct RemoteMacConnectionsPopover: View {
    private typealias Connections = DownstreamHostConnections<RemoteMacIdentity>
    @ObservedObject var model: RemoteMacsModel
    private var downstream: Connections { model.downstreamConnections }
    let onAddRemoteMac: () -> Void
    var onUpdateHost: ((RemoteMac) -> Void)? = nil

    var cloudWorktree: WorktreeEntry? = nil
    var onCloud: ((CloudPresentation) -> Void)? = nil
    private var hosts: [Connections.Host] {
        model.savedRemoteMacs.map { mac in
            let identity = RemoteMacIdentity(mac)
            return .init(id: identity, label: mac.label, isConnected: model.connectionState(for: identity) == .connected)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Remote Hosts").font(.headline).padding(12)
            Divider()
            if model.savedRemoteMacs.isEmpty {
                Text("No remote hosts added yet.")
                    .foregroundStyle(.secondary).padding(16)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.savedRemoteMacs) { mac in
                            machineRow(mac)
                        }
                        if !downstream.routes.isEmpty {
                            Divider()
                            Text("Through another host")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                            ForEach(downstream.routes) { route in
                                downstreamRow(route)
                            }
                        }
                    }.padding(.vertical, 4)
                }.frame(height: min(CGFloat(model.savedRemoteMacs.count + downstream.routes.count) * 64 + (downstream.routes.isEmpty ? 8 : 48), 420))
            }
            Divider()
            if let onCloud {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Cloud Agents").font(.subheadline).foregroundStyle(.secondary)
                    CloudConnectionRows(worktree: cloudWorktree, present: onCloud)
                }.padding(12)
                Divider()
            }
            Button(action: onAddRemoteMac) {
                Label("Add Remote Host…", systemImage: "plus")
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).padding(12)
        }.frame(width: 340)
        .alert("Couldn't connect host", isPresented: Binding(
            get: { downstream.error != nil },
            set: { if !$0 { downstream.error = nil } }
        )) {
            Button("OK", role: .cancel) { downstream.error = nil }
        } message: { Text(downstream.error ?? "") }
        .task(id: hosts) {
            while !Task.isCancelled {
                await downstream.refresh(hosts: hosts, send: send)
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func send(_ identity: RemoteMacIdentity, _ request: WorktreeManagementRequest) async throws -> WorktreeManagementResponse {
        guard let mac = model.savedRemoteMacs.first(where: { RemoteMacIdentity($0) == identity }) else {
            throw RemoteMacsModel.ProjectControlError.unavailable
        }
        if case .connectRemoteMac = request {
            _ = try await model.connectFromUserSelection(to: mac)
        } else if model.connectionState(for: identity) != .connected {
            throw RemoteMacsModel.ProjectControlError.unavailable
        }
        return try await model.sendWorktreeManagement(identity: identity, request: request)
    }

    private func downstreamRow(_ route: Connections.Route) -> some View {
        let state = route.target.state
        return HStack(spacing: 10) {
            Image(systemName: RemoteDeviceKind.hostSymbol(route.target.kind)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(route.target.label).lineLimit(1)
                Text([route.target.kind?.displayLabel, "via \(route.host.label)",
                      route.host.isConnected ? state.statusText : "Host not connected"].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if downstream.connecting.contains(route.id) || (route.host.isConnected && state == .connecting) {
                ProgressView().controlSize(.small)
            } else if state == .needsPairing {
                Text("Pair on \(route.host.label)").font(.caption).foregroundStyle(.secondary)
            } else if !route.host.isConnected || state != .connected {
                Button(state == .failed ? "Retry" : "Connect") {
                    Task {
                        await downstream.connect(route, send: send)
                        await downstream.refresh(hosts: hosts, send: send)
                    }
                }
                .controlSize(.small)
                .accessibilityLabel("Connect to \(route.label)")
            }
        }
        .padding(.horizontal, 12).frame(height: 64)
        .contextMenu {
            Button("Rename Remote Host…") {
                DisplayNamePrompt.present(title: "Rename Remote Host", name: route.target.label, in: SheetAlert.readyHostWindow()) { name in
                    let response = try await send(route.host.id, .renameRemoteMac(
                        deviceID: route.target.deviceID, fingerprint: route.target.fingerprint, name: name))
                    try model.expectOK(response)
                    await downstream.refresh(hosts: hosts, send: send)
                }
            }
            .disabled(!route.host.isConnected)
        }
    }

    private func machineRow(_ mac: RemoteMac) -> some View {
        let identity = RemoteMacIdentity(mac)
        let state = model.connectionState(for: identity)
        let kind = model.pairedKind(for: mac)
        let feedFailure = model.paneFeedFailure(for: identity)
        return HStack(spacing: 10) {
            Image(systemName: RemoteDeviceKind.hostSymbol(kind)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(mac.label).lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(feedFailure == nil ? state.statusColor : .orange).frame(width: 6, height: 6)
                    Text([kind?.displayLabel, feedFailure == nil ? state.statusText : "Worktree feed unavailable"].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
                if state == .connected, let activity = model.compute.status(for: .init(deviceID: mac.id, fingerprint: mac.fingerprint)) {
                    Text(activity).font(.caption).foregroundStyle(.secondary)
                }
                if state == .connected, let notice = model.classicalKeyExchangeNotice(for: identity) {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if let onUpdateHost, model.maintenanceHost(for: mac) != nil {
                Button("Update Runner…") { onUpdateHost(mac) }
                    .controlSize(.small)
                    .accessibilityIdentifier("updateHost-\(mac.id.value)")
            }
            if state == .connecting {
                ProgressView().controlSize(.small)
            } else if let title = state.connectionActionTitle {
                Button(title) {
                    if state == .needsPairing { onAddRemoteMac() }
                    else {
                        Task {
                            do { try await model.connectHost(mac) }
                            catch { downstream.error = error.localizedDescription }
                        }
                    }
                }.controlSize(.small)
            }
        }
        .padding(.horizontal, 12).frame(height: 64)
        .help(feedFailure ?? mac.lastKnownBaseURL?.host ?? mac.label)
        .contextMenu {
            Button("Rename Remote Host…") {
                DisplayNamePrompt.present(title: "Rename Remote Host", name: mac.label, in: SheetAlert.readyHostWindow()) { name in
                    try await model.renameSavedRemote(identity: identity, name: name)
                }
            }
        }
    }
}

extension RemoteMacConnectionState {
    var statusText: String {
        switch self {
        case .offline: "Offline"
        case .discovered: "Available"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .failed: "Connection failed"
        case .needsPairing: "Pairing required"
        }
    }

    var connectionActionTitle: String? {
        switch self {
        case .offline, .discovered: "Connect"
        case .failed: "Retry"
        case .needsPairing: "Pair…"
        case .connecting, .connected: nil
        }
    }

    var statusColor: Color {
        switch self {
        case .connected: .green
        case .connecting, .discovered: .accentColor
        case .failed, .needsPairing: .orange
        case .offline: .secondary
        }
    }
}
