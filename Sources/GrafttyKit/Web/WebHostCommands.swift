import Foundation
import GrafttyProtocol
import NIOCore
import NIOWebSocket

extension WorktreeManagementRequest {
    /// Whether a browser may send this command. A browser acts as the signed-in
    /// person viewing worktrees on this Mac. It has no paired-device identity,
    /// so commands that manage devices, move files between hosts, or
    /// administer the host stay with paired devices. Exhaustive so that each
    /// new command needs a decision.
    var isAvailableToBrowsers: Bool {
        switch self {
        case .agentModels, .agentCompletions, .worktreeAgentCompletions, .agentConversation, .addAgent,
             .hostPresentation, .listRepositories, .create, .pullDefaultBranch, .open, .rename, .delete, .deletionPreview,
             .acknowledge, .acknowledgeOccurrence, .explainRequest, .answerRequest, .terminalText, .worktreeDetail,
             .moveProject, .moveWorktree, .setWorktreeOrder, .setPinnedRank, .setWorktreeQueue, .setWorktreePinned,
             .setWorktreeAutoTrack,
             .setProjectRank, .projectIcon, .worktreeIcon:
            true
        case .compute, .hostFile, .hostApproval, .agentSkills, .placement, .openResource, .watchAccess, .tailcatEndpoint, .wakeOnLAN,
             .runnerUpdate, .projectSetup, .setupProject, .listRemoteMacConnections, .connectRemoteMac,
             .renameRemoteMac, .renameByAddress:
            false
        }
    }
}

extension WebServer {
    /// The largest request body a route takes, so that a client cannot pin
    /// server memory. Only a new worktree's first message carries attachments,
    /// which arrive as Base64.
    static func maxBodyBytes(path: String?) -> Int {
        let base = 64 * 1024
        return path == "/worktrees" ? base + (WorktreeAgentConfiguration.maximumPromptImageBytes + 2) / 3 * 4 : base
    }

    enum WebSocketTarget: Equatable, Sendable {
        case terminal(String)
        case chat
        case presence
    }

    /// What a WebSocket request asks for; nil for anything the server does not serve.
    static func webSocketTarget(in uri: String) -> WebSocketTarget? {
        if uri == "/ws/presence" { return .presence }
        return uri == "/ws/chat" ? .chat : webSocketSession(in: uri).map(WebSocketTarget.terminal)
    }
}

/// Carries whole messages as WebSocket text frames, so a handler written for
/// a paired device's byte channel can serve a browser unchanged.
final class WebSocketTextCodec: ChannelDuplexHandler, Sendable {
    typealias InboundIn = WebSocketFrame
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = WebSocketFrame

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text:
            context.fireChannelRead(wrapInboundOut(frame.unmaskedData))
        case .ping:
            context.writeAndFlush(wrapOutboundOut(.init(fin: true, opcode: .pong, data: frame.unmaskedData)), promise: nil)
        case .connectionClose:
            context.close(promise: nil)
        default:
            break
        }
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(wrapOutboundOut(.init(fin: true, opcode: .text, data: unwrapOutboundIn(data))), promise: promise)
    }
}
