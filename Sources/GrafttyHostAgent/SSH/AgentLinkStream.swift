import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyTunnel
import NIOConcurrencyHelpers
import NIOCore
import NIOSSH

public typealias AgentLinkRows = @MainActor @Sendable (AgentLinkRoute.Target) -> [WorktreePanes]
public typealias AgentLinkRelay = @Sendable (AgentLinkRoute, RemoteIdentityFingerprint) async throws -> Channel

/// One activation per nested SSH transport. This grant can only narrow the
/// existing browser policy. An unrelated approval on the same device (including
/// a sign-in callback) cannot be used on this stream.
final class AgentLinkScope: Sendable {
    let origin: AgentLinkRoute.Origin
    private let rows: AgentLinkRows
    private let claimed = NIOLockedValueBox(false)
    private struct Grant: Sendable {
        let listener: BrowserDestination
        let request: WorktreeManagementRequest
    }
    private let grant = NIOLockedValueBox<Grant?>(nil)
    private let current: @Sendable () -> Bool

    init(origin: AgentLinkRoute.Origin, rows: @escaping AgentLinkRows, current: @escaping @Sendable () -> Bool) {
        self.origin = origin
        self.rows = rows
        self.current = current
    }

    /// A different pane can take over a port while the original agent remains
    /// live. Re-run discovery under the viewer's policy without renewing consent.
    func permits(host: String, port: Int, peer: TrustedPeer, mutator: WorktreeManagementChannelHandler.Mutator) async -> Bool {
        guard let grant = grant.withLockedValue({ $0 }), grant.listener.host == host,
              Int(grant.listener.port) == port, current(),
              let live = origin.target.resolve(in: await rows(origin.target)),
              case .openResource(let path, .port(_, _, let session)) = grant.request,
              path == live.path, session == live.session else { return false }
        let context = BrowserTunnelApprovalStore.PortRequestContext(deviceID: peer.id, capability: peer.capabilities.portTunnel)
        let response = await PairedHostRequest.$identity.withValue(.init(deviceID: peer.id, fingerprint: peer.fingerprint)) {
            await BrowserTunnelApprovalStore.$portRequest.withValue(context) { await mutator(grant.request) }
        }
        guard case .openResource(.url(let url)) = response, BrowserDestination(url: url) == grant.listener,
              let after = origin.target.resolve(in: await rows(origin.target)), after == live else { return false }
        return current()
    }

    func manage(_ request: WorktreeManagementRequest, peer: TrustedPeer, box: AuthenticatedPeerBox,
                store: TrustedPeerStore, mutator: @escaping WorktreeManagementChannelHandler.Mutator) async -> WorktreeManagementResponse {
        let denied = WorktreeManagementResponse.error(code: "agent-link-unavailable", message: AgentLink.Failure.unavailable.message,
                                                     forceAllowed: false, shortStatus: nil)
        if case .openResource(_, .keepPort(let port, let host)) = request {
            guard await permits(host: host, port: Int(port), peer: peer, mutator: mutator) else { return denied }
            return await PairedHostRequest.$identity.withValue(.init(deviceID: peer.id, fingerprint: peer.fingerprint)) {
                await box.manage(request, using: mutator, isCurrent: { [self] in
                    current() && SSHUserAuthDelegate.hasCurrentAuthorization($0, in: store)
                })
            }
        }
        guard case .openResource(let encoded, .port(let port, let host?, let pane?)) = request,
              WorktreeAuthenticationURL.isLoopbackHost(host), port > 0,
              AgentLinkRoute.decode(AgentLinkRoute.Target.self, from: encoded) == origin.target,
              pane == origin.target.paneID, peer.fingerprint == origin.viewer,
              claimed.withLockedValue({ used in defer { used = true }; return !used }),
              let live = origin.target.resolve(in: await rows(origin.target)), current(), !Task.isCancelled else { return denied }
        let identity = RemoteMacConnectionSummary.ID(deviceID: peer.id, fingerprint: peer.fingerprint)
        let local = WorktreeManagementRequest.openResource(worktreeID: live.path,
            request: .port(port, host: host, session: live.session))
        let response = await PairedHostRequest.$identity.withValue(identity) {
            await box.manage(local, using: { [self] request in
                let response = await mutator(request)
                guard case .openResource(.url) = response,
                      let after = origin.target.resolve(in: await rows(origin.target)),
                      after == live, !Task.isCancelled else { return denied }
                return response
            }, isCurrent: { [self] in current() && SSHUserAuthDelegate.hasCurrentAuthorization($0, in: store) })
        }
        guard case .openResource(.agentPort(let url)) = response,
              let listener = BrowserDestination(url: url), current() else { return denied }
        grant.withLockedValue { $0 = Grant(listener: listener, request: local) }
        return response
    }
}

/// A matched pair of SSH session channels. Only data crosses the boundary.
/// Read another window only after the previous writes have drained.
final class AgentLinkPump: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    private let destination: Channel
    private var pending = 0

    init(to destination: Channel) { self.destination = destination }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let bytes = unwrapInboundIn(data)
        let source = context.channel
        guard case .channel = bytes.type, case .byteBuffer(let buffer) = bytes.data else {
            source.close(promise: nil)
            return
        }
        pending += buffer.readableBytes
        guard pending <= 2 * (1 << 24) else { source.close(promise: nil); return }
        destination.writeAndFlush(bytes).hop(to: source.eventLoop).whenComplete { result in
            self.pending -= buffer.readableBytes
            if case .failure = result { source.close(promise: nil) }
            else if self.pending == 0 { source.read() }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }

    static func bridge(_ upstream: Channel, to downstream: Channel) async throws {
        upstream.closeFuture.whenComplete { _ in downstream.close(promise: nil) }
        downstream.closeFuture.whenComplete { _ in upstream.close(promise: nil) }
        try await upstream.setOption(ChannelOptions.autoRead, value: false).get()
        try await upstream.pipeline.addHandler(AgentLinkPump(to: downstream))
        try await downstream.pipeline.addHandler(AgentLinkPump(to: upstream))
        try await upstream.triggerUserOutboundEvent(ChannelSuccessEvent())
        upstream.read()
        downstream.read()
    }
}
