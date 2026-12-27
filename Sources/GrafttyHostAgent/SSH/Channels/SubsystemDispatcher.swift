import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyTunnel
import NIOCore
import NIOSSH

/// Server-side channel-open dispatcher. Installs into every inbound
/// `.session` child channel and routes it to either R4's
/// `TerminalSessionHandler` or one of R5's custom-subsystem handlers
/// based on the first `SSHChannelRequestEvent` that arrives.
///
/// Why this exists: swift-nio-ssh's `SSHChannelType` enum has no
/// custom-channel-type case. Custom channel purposes (panes-state,
/// pane-control) ride on `.session` channels and are distinguished by
/// the SSH-level `subsystem` channel-request per RFC 4254 §6.5 —
/// exactly how SFTP works.
///
/// On the first observed request event:
///   - `env` / `pty-req` / `shell`  → R4 terminal-session path: install
///     `TerminalSessionHandler` and forward the observed event so the
///     handler can process it normally.
///   - a subsystem in `framedSubsystems` (panes-state, pane-control,
///     worktree-management, Chrome tabs, team) → install
///     `LengthPrefixedFraming` with that subsystem's frame bound + its
///     handler and ack, or refuse when its factory declines the connection.
///   - Unknown subsystem → fail (if `wantReply`) and close the channel.
///
/// After dispatch the dispatcher removes itself from the pipeline.
public final class SubsystemDispatcher: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    public typealias InboundIn = SSHChannelData
    public typealias OutboundOut = SSHChannelData

    private let streamFactory: @Sendable (String, DisplayGrid?) async throws -> TerminalByteStream
    private let validateWarmTarget: WarmSessionTargetValidator?
    private let pagedFactory: PagedTerminalStreamFactory?
    private let panesStateSubscribe: PanesStateChannelHandler.Subscribe
    private let panesStateV2Subscribe: PanesStateChannelHandler.Subscribe
    private let panesStateV2CompressedSubscribe: PanesStateChannelHandler.Subscribe
    private let panesStateV3Subscribe: PanesStateChannelHandler.V3Subscribe?
    private let chromeTabMutator: ChromeTabChannelHandler.Mutator?
    private let chromeTabOnDisconnect: ChromeTabChannelHandler.OnDisconnect
    private let chromeTabRegisterFrameSink: ChromeTabChannelHandler.RegisterFrameSink?
    private let agentChatOpener: AgentChatChannelHandler.Opener?
    private let paneControlMutator: PaneControlChannelHandler.Mutator
    private let worktreeManagementMutator: WorktreeManagementChannelHandler.Mutator
    /// REMOTE-9: display-ownership plumbing threaded through to
    /// `TerminalSessionHandler` for the terminal-session path only —
    /// panes-state/pane-control subsystem channels don't participate in
    /// display ownership.
    private let ownershipStore: SessionDisplayOwnershipStore
    private let ownershipBroadcaster: DisplayOwnershipBroadcaster
    /// Resolves the authenticated peer's device identity. A closure
    /// (rather than a plain value) because `SubsystemDispatcher` is
    /// constructed inside `WebRTCHostAgent`'s `inboundChildChannelInitializer`
    /// closure, which fires once per child channel — reading through a
    /// shared box at that point always sees the value userauth set before
    /// NIOSSH allowed any channel to open.
    private let deviceIDProvider: @Sendable () -> RemoteDeviceID?
    private let terminalControlAllowed: @Sendable () -> Bool
    private let replicationAllowed: @Sendable () -> Bool
    private let worktreeManagementAllowed: @Sendable () -> Bool
    /// Authenticated transport kind. The control envelope's kind remains
    /// caller-controlled and must not decide ownership eligibility.
    private let displayKindProvider: @Sendable () -> DisplayClientKind
    private let mcpControlHandler: TeamChannelHandler.Handler?
    private let mcpControlOnConnect: TeamChannelHandler.OnConnect
    private let mcpControlOnDisconnect: TeamChannelHandler.OnDisconnect
    private let gitControlHandler: TeamChannelHandler.Handler?
    private let gitControlOnConnect: TeamChannelHandler.OnConnect
    private let gitControlOnDisconnect: TeamChannelHandler.OnDisconnect
    private let teamHandler: TeamChannelHandler.Handler?
    private let teamOnConnect: TeamChannelHandler.OnConnect
    private let teamOnDisconnect: TeamChannelHandler.OnDisconnect
    private let teamAllowed: @Sendable () -> Bool
    private let onTerminalActivity: (@Sendable (TerminalSessionActivity) -> Void)?
    private var dispatched = false
    var agentLinkOnly = false
    var openAgentStream: (@Sendable (String, Channel) throws -> Void)?

    public init(
        streamFactory: @escaping @Sendable (String, DisplayGrid?) async throws -> TerminalByteStream,
        pagedFactory: PagedTerminalStreamFactory? = nil,
        validateWarmTarget: WarmSessionTargetValidator? = nil,
        panesStateSubscribe: @escaping PanesStateChannelHandler.Subscribe,
        panesStateV2Subscribe: PanesStateChannelHandler.Subscribe? = nil,
        panesStateV2CompressedSubscribe: PanesStateChannelHandler.Subscribe? = nil,
        panesStateV3Subscribe: PanesStateChannelHandler.V3Subscribe? = nil,
        paneControlMutator: @escaping PaneControlChannelHandler.Mutator,
        worktreeManagementMutator: WorktreeManagementChannelHandler.Mutator? = nil,
        chromeTabMutator: ChromeTabChannelHandler.Mutator? = nil,
        chromeTabOnDisconnect: @escaping ChromeTabChannelHandler.OnDisconnect = { _ in },
        chromeTabRegisterFrameSink: ChromeTabChannelHandler.RegisterFrameSink? = nil,
        agentChatOpener: AgentChatChannelHandler.Opener? = nil,
        ownershipStore: SessionDisplayOwnershipStore,
        ownershipBroadcaster: DisplayOwnershipBroadcaster,
        deviceIDProvider: @escaping @Sendable () -> RemoteDeviceID?,
        worktreeManagementAllowed: @escaping @Sendable () -> Bool = { true },
        terminalControlAllowed: @escaping @Sendable () -> Bool = { true },
        replicationAllowed: @escaping @Sendable () -> Bool = { false },
        displayKindProvider: @escaping @Sendable () -> DisplayClientKind = { .ios },
        mcpControlHandler: TeamChannelHandler.Handler? = nil,
        mcpControlOnConnect: @escaping TeamChannelHandler.OnConnect = { _, _ in },
        mcpControlOnDisconnect: @escaping TeamChannelHandler.OnDisconnect = { _, _ in },
        gitControlHandler: TeamChannelHandler.Handler? = nil,
        gitControlOnConnect: @escaping TeamChannelHandler.OnConnect = { _, _ in },
        gitControlOnDisconnect: @escaping TeamChannelHandler.OnDisconnect = { _, _ in },
        teamHandler: TeamChannelHandler.Handler? = nil,
        teamOnConnect: @escaping TeamChannelHandler.OnConnect = { _, _ in },
        teamOnDisconnect: @escaping TeamChannelHandler.OnDisconnect = { _, _ in },
        teamAllowed: @escaping @Sendable () -> Bool = { false },
        onTerminalActivity: (@Sendable (TerminalSessionActivity) -> Void)? = nil
    ) {
        self.mcpControlHandler = mcpControlHandler
        self.mcpControlOnConnect = mcpControlOnConnect
        self.mcpControlOnDisconnect = mcpControlOnDisconnect
        self.gitControlHandler = gitControlHandler
        self.gitControlOnConnect = gitControlOnConnect
        self.gitControlOnDisconnect = gitControlOnDisconnect
        self.teamHandler = teamHandler
        self.teamOnConnect = teamOnConnect
        self.teamOnDisconnect = teamOnDisconnect
        self.teamAllowed = teamAllowed
        self.streamFactory = streamFactory
        self.pagedFactory = pagedFactory
        self.validateWarmTarget = validateWarmTarget
        self.panesStateSubscribe = panesStateSubscribe
        self.panesStateV2Subscribe = panesStateV2Subscribe ?? panesStateSubscribe
        self.panesStateV2CompressedSubscribe = panesStateV2CompressedSubscribe ?? panesStateV2Subscribe ?? panesStateSubscribe
        self.panesStateV3Subscribe = panesStateV3Subscribe
        self.chromeTabMutator = chromeTabMutator
        self.chromeTabOnDisconnect = chromeTabOnDisconnect
        self.chromeTabRegisterFrameSink = chromeTabRegisterFrameSink
        self.agentChatOpener = agentChatOpener
        self.paneControlMutator = paneControlMutator
        self.worktreeManagementMutator = worktreeManagementMutator ?? { _ in
            .error(
                code: "unavailable",
                message: "worktree management is unavailable",
                forceAllowed: false,
                shortStatus: nil
            )
        }
        self.ownershipStore = ownershipStore
        self.ownershipBroadcaster = ownershipBroadcaster
        self.deviceIDProvider = deviceIDProvider
        self.worktreeManagementAllowed = worktreeManagementAllowed
        self.terminalControlAllowed = terminalControlAllowed
        self.replicationAllowed = replicationAllowed
        self.displayKindProvider = displayKindProvider
        self.onTerminalActivity = onTerminalActivity
    }

    public func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard !dispatched else {
            context.fireUserInboundEventTriggered(event)
            return
        }

        if agentLinkOnly {
            guard let request = event as? SSHChannelRequestEvent.SubsystemRequest,
                  request.subsystem == SSHChannelTypeNames.worktreeManagementV2 ||
                  request.subsystem == SSHChannelTypeNames.worktreeManagement else {
                context.close(promise: nil)
                return
            }
        }
        switch event {
        case let subsystem as SSHChannelRequestEvent.SubsystemRequest:
            handleSubsystem(subsystem, context: context)
            return

        case is SSHChannelRequestEvent.EnvironmentRequest,
             is SSHChannelRequestEvent.PseudoTerminalRequest,
             is SSHChannelRequestEvent.ShellRequest:
            guard terminalControlAllowed() else { context.close(promise: nil); return }
            // Terminal session — R4's path. Install TerminalSessionHandler
            // after self, refire the event so the new handler can process
            // it (dispatched=true blocks recursion through self), then
            // remove self. Refire-before-remove keeps the event delivery
            // path simple: a mid-removal context behaves unevenly for
            // event firing in some NIO versions; doing it before
            // `removeHandler` avoids that whole class of subtlety.
            dispatched = true
            do {
                // Fall back to a freshly generated device ID rather than
                // crashing if identity is somehow unresolved at
                // channel-open — SSH protocol makes this unreachable
                // (auth completes before any channel can open), but
                // `deviceIDProvider` is `RemoteDeviceID?` for testability
                // and this keeps a resolution gap from taking down the
                // channel entirely.
                let deviceID = deviceIDProvider() ?? RemoteDeviceID.generate()
                try context.pipeline.syncOperations.addHandler(
                    TerminalSessionHandler(
                        streamFactory: streamFactory,
                        ownershipStore: ownershipStore,
                        ownershipBroadcaster: ownershipBroadcaster,
                        deviceID: deviceID,
                        defaultKind: displayKindProvider(),
                        canPark: terminalControlAllowed,
                        canListOffers: worktreeManagementAllowed,
                        onTerminalActivity: onTerminalActivity
                    ),
                    position: .after(self)
                )
                context.fireUserInboundEventTriggered(event)
                context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
            } catch {
                context.close(promise: nil)
            }
            return

        default:
            // Unrelated user event — forward through; do not dispatch yet.
            context.fireUserInboundEventTriggered(event)
            return
        }
    }

    private func handleSubsystem(
        _ request: SSHChannelRequestEvent.SubsystemRequest,
        context: ChannelHandlerContext
    ) {
        // Replication-only workers cannot inspect or control their parent's
        // terminals, worktrees, browsers, team, or terminal-history channels.
        guard terminalControlAllowed()
            || request.subsystem == SSHChannelTypeNames.gitControl
            || request.subsystem == SSHChannelTypeNames.gitControlV2 else {
            refuse(request, context: context)
            return
        }
        if request.subsystem.hasPrefix(AgentLinkRoute.relayPrefix) || request.subsystem.hasPrefix(AgentLinkRoute.originPrefix) {
            guard request.wantReply, worktreeManagementAllowed(), let openAgentStream else {
                refuse(request, context: context)
                return
            }
            dispatched = true
            do {
                try openAgentStream(request.subsystem, context.channel)
                context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
            } catch { refuse(request, context: context) }
            return
        }
        if let spec = Self.framedSubsystems[request.subsystem] {
            dispatched = true
            guard let handler = spec.makeHandler(self) else {
                refuse(request, context: context)
                return
            }
            installSubsystem(
                handler: handler,
                maximumBufferSize: spec.maximumBufferSize,
                compressed: spec.compressed,
                maxDecompressedBytes: spec.maxDecompressedBytes,
                request: request,
                context: context
            )
            return
        }
        switch request.subsystem {
        case SSHChannelTypeNames.terminalPaged,
             SSHChannelTypeNames.terminalPagedV2,
             SSHChannelTypeNames.terminalPagedV3:
            guard let pagedFactory else {
                refuse(request, context: context)
                return
            }
            dispatched = true
            do {
                let compressedOutput = request.subsystem != SSHChannelTypeNames.terminalPaged
                let singleRTTAttach = request.subsystem == SSHChannelTypeNames.terminalPagedV3
                try context.pipeline.syncOperations.addHandler(TerminalSessionHandler(
                    streamFactory: streamFactory, pagedFactory: pagedFactory, validateWarmTarget: validateWarmTarget,
                    ownershipStore: ownershipStore, ownershipBroadcaster: ownershipBroadcaster,
                    deviceID: deviceIDProvider() ?? RemoteDeviceID.generate(), defaultKind: displayKindProvider(),
                    compressedOutput: compressedOutput,
                    singleRTTAttach: singleRTTAttach, canPark: terminalControlAllowed,
                    canListOffers: worktreeManagementAllowed,
                    onTerminalActivity: onTerminalActivity
                ), position: .after(self))
                if request.wantReply { context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
                context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
            } catch {
                context.close(promise: nil)
            }

        default:
            // Unknown subsystem — refuse cleanly.
            refuse(request, context: context)
        }
    }

    /// A length-prefixed subsystem: its frame-decoder bound and a factory
    /// that returns `nil` to refuse the subsystem on this connection.
    private struct SubsystemSpec: Sendable {
        var maximumBufferSize: Int
        var compressed: Bool = false
        var maxDecompressedBytes: Int = WireCompression.defaultMaximumOutputBytes
        let makeHandler: @Sendable (SubsystemDispatcher) -> (any ChannelHandler)?
    }

    private static let framedSubsystems: [String: SubsystemSpec] = [
        SSHChannelTypeNames.mcpControl: SubsystemSpec(maximumBufferSize: TeamRPCSession.maximumEnvelopeBytes) { dispatcher in
            guard dispatcher.terminalControlAllowed(), dispatcher.worktreeManagementAllowed(),
                  let deviceID = dispatcher.deviceIDProvider(), let handler = dispatcher.mcpControlHandler else { return nil }
            return TeamChannelHandler(deviceID: deviceID, handler: handler,
                onConnect: dispatcher.mcpControlOnConnect, onDisconnect: dispatcher.mcpControlOnDisconnect)
        },
        SSHChannelTypeNames.mcpControlV2: SubsystemSpec(
            maximumBufferSize: TeamRPCSession.maximumEnvelopeBytes + 16,
            compressed: true,
            maxDecompressedBytes: TeamRPCSession.maximumEnvelopeBytes
        ) { dispatcher in
            guard dispatcher.terminalControlAllowed(), dispatcher.worktreeManagementAllowed(),
                  let deviceID = dispatcher.deviceIDProvider(), let handler = dispatcher.mcpControlHandler else { return nil }
            return TeamChannelHandler(deviceID: deviceID, handler: handler,
                onConnect: dispatcher.mcpControlOnConnect, onDisconnect: dispatcher.mcpControlOnDisconnect,
                binaryEncoding: true)
        },
        SSHChannelTypeNames.gitControl: SubsystemSpec(maximumBufferSize: TeamRPCSession.maximumEnvelopeBytes) { dispatcher in
            guard dispatcher.replicationAllowed(),
                  let deviceID = dispatcher.deviceIDProvider(), let handler = dispatcher.gitControlHandler else { return nil }
            return TeamChannelHandler(deviceID: deviceID, handler: handler,
                onConnect: dispatcher.gitControlOnConnect, onDisconnect: dispatcher.gitControlOnDisconnect)
        },
        SSHChannelTypeNames.gitControlV2: SubsystemSpec(
            maximumBufferSize: TeamRPCSession.maximumEnvelopeBytes + 16,
            compressed: true,
            maxDecompressedBytes: TeamRPCSession.maximumEnvelopeBytes
        ) { dispatcher in
            guard dispatcher.replicationAllowed(),
                  let deviceID = dispatcher.deviceIDProvider(), let handler = dispatcher.gitControlHandler else { return nil }
            return TeamChannelHandler(deviceID: deviceID, handler: handler,
                onConnect: dispatcher.gitControlOnConnect, onDisconnect: dispatcher.gitControlOnDisconnect,
                binaryEncoding: true)
        },
        SSHChannelTypeNames.chromeTabs: SubsystemSpec(
            maximumBufferSize: ChromeTabRequest.maximumRequestBytes + 4
        ) { dispatcher in
            guard dispatcher.worktreeManagementAllowed(),
                  let deviceID = dispatcher.deviceIDProvider(),
                  let mutator = dispatcher.chromeTabMutator else { return nil }
            return ChromeTabChannelHandler(
                deviceID: deviceID, mutator: mutator, onDisconnect: dispatcher.chromeTabOnDisconnect
            )
        },
        SSHChannelTypeNames.chromeTabsV2: SubsystemSpec(
            maximumBufferSize: ChromeTabRequest.maximumRequestBytes + 16,
            compressed: true,
            maxDecompressedBytes: ChromeTabRequest.maximumRequestBytes
        ) { dispatcher in
            guard dispatcher.worktreeManagementAllowed(),
                  let deviceID = dispatcher.deviceIDProvider(),
                  let mutator = dispatcher.chromeTabMutator else { return nil }
            return ChromeTabChannelHandler(
                deviceID: deviceID, mutator: mutator, onDisconnect: dispatcher.chromeTabOnDisconnect,
                binaryResponses: true
            )
        },
        SSHChannelTypeNames.chromeTabsV3: SubsystemSpec(
            maximumBufferSize: ChromeTabRequest.maximumRequestBytes + 16,
            compressed: true,
            maxDecompressedBytes: ChromeTabRequest.maximumRequestBytes
        ) { dispatcher in
            guard dispatcher.worktreeManagementAllowed(),
                  let deviceID = dispatcher.deviceIDProvider(),
                  let mutator = dispatcher.chromeTabMutator,
                  let registerFrameSink = dispatcher.chromeTabRegisterFrameSink else { return nil }
            return ChromeTabChannelHandler(
                deviceID: deviceID, mutator: mutator, onDisconnect: dispatcher.chromeTabOnDisconnect,
                binaryResponses: true,
                serverPush: true,
                registerFrameSink: registerFrameSink
            )
        },
        SSHChannelTypeNames.agentChat: SubsystemSpec(
            maximumBufferSize: AgentChatClientMessage.maximumEncodedBytes + 4
        ) { dispatcher in
            // Sending is gated per action by display ownership on the host.
            guard dispatcher.terminalControlAllowed(),
                  let deviceID = dispatcher.deviceIDProvider(),
                  let opener = dispatcher.agentChatOpener else { return nil }
            return AgentChatChannelHandler(deviceID: deviceID, opener: opener)
        },
        SSHChannelTypeNames.agentChatV2: SubsystemSpec(
            maximumBufferSize: AgentChatClientMessage.maximumEncodedBytes + 16,
            compressed: true,
            maxDecompressedBytes: AgentChatClientMessage.maximumEncodedBytes
        ) { dispatcher in
            guard dispatcher.terminalControlAllowed(),
                  let deviceID = dispatcher.deviceIDProvider(),
                  let opener = dispatcher.agentChatOpener else { return nil }
            return AgentChatChannelHandler(deviceID: deviceID, opener: opener)
        },
        SSHChannelTypeNames.team: SubsystemSpec(
            maximumBufferSize: TeamRPCSession.maximumEnvelopeBytes
        ) { dispatcher in
            guard dispatcher.teamAllowed(), dispatcher.worktreeManagementAllowed(),
                  let deviceID = dispatcher.deviceIDProvider(),
                  let handler = dispatcher.teamHandler else { return nil }
            return TeamChannelHandler(
                deviceID: deviceID, handler: handler,
                onConnect: dispatcher.teamOnConnect, onDisconnect: dispatcher.teamOnDisconnect
            )
        },
        SSHChannelTypeNames.teamV2: SubsystemSpec(
            maximumBufferSize: TeamRPCSession.maximumEnvelopeBytes + 16,
            compressed: true,
            maxDecompressedBytes: TeamRPCSession.maximumEnvelopeBytes
        ) { dispatcher in
            guard dispatcher.teamAllowed(), dispatcher.worktreeManagementAllowed(),
                  let deviceID = dispatcher.deviceIDProvider(),
                  let handler = dispatcher.teamHandler else { return nil }
            return TeamChannelHandler(
                deviceID: deviceID, handler: handler,
                onConnect: dispatcher.teamOnConnect, onDisconnect: dispatcher.teamOnDisconnect,
                binaryEncoding: true
            )
        },
        SSHChannelTypeNames.panesState: SubsystemSpec(maximumBufferSize: 256 + 4) { dispatcher in
            PanesStateChannelHandler(subscribe: dispatcher.panesStateSubscribe)
        },
        SSHChannelTypeNames.panesStateV2: SubsystemSpec(maximumBufferSize: 256 + 4) { dispatcher in
            PanesStateChannelHandler(subscribe: dispatcher.panesStateV2Subscribe)
        },
        SSHChannelTypeNames.panesStateV2Compressed: SubsystemSpec(
            maximumBufferSize: 512,
            compressed: true,
            maxDecompressedBytes: 256
        ) { dispatcher in
            PanesStateChannelHandler(
                subscribe: dispatcher.panesStateV2CompressedSubscribe,
                supportsKeepalive: true
            )
        },
        SSHChannelTypeNames.panesStateV3: SubsystemSpec(
            maximumBufferSize: PanesStateChannelHandler.maximumV3InboundBytes + 16,
            compressed: true,
            maxDecompressedBytes: PanesStateChannelHandler.maximumV3InboundBytes
        ) { dispatcher in
            guard let v3Subscribe = dispatcher.panesStateV3Subscribe else { return nil }
            return PanesStateChannelHandler(v3Subscribe: v3Subscribe)
        },
        SSHChannelTypeNames.paneControl: SubsystemSpec(maximumBufferSize: (1 << 20) + 4) { dispatcher in
            PaneControlChannelHandler(mutator: dispatcher.paneControlMutator)
        },
        SSHChannelTypeNames.worktreeManagement: SubsystemSpec(maximumBufferSize: (8 << 20) + 4) { dispatcher in
            guard dispatcher.worktreeManagementAllowed() else { return nil }
            return WorktreeManagementChannelHandler(mutator: dispatcher.worktreeManagementMutator)
        },
        SSHChannelTypeNames.worktreeManagementV2: SubsystemSpec(
            maximumBufferSize: (8 << 20) + 16,
            compressed: true,
            maxDecompressedBytes: 8 << 20
        ) { dispatcher in
            guard dispatcher.worktreeManagementAllowed() else { return nil }
            return WorktreeManagementV2ChannelHandler(mutator: dispatcher.worktreeManagementMutator)
        },
    ]

    /// Fails the request (if it wants a reply) and closes the channel.
    private func refuse(
        _ request: SSHChannelRequestEvent.SubsystemRequest,
        context: ChannelHandlerContext
    ) {
        if request.wantReply {
            context.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
        }
        context.close(promise: nil)
    }

    /// Installs the shared framing stack (codec → decoder → prepender → [compression] → `handler`)
    /// after `self` in the pipeline, acks or nacks the subsystem request, then
    /// removes `self`. Each `.after(self)` insert lands immediately after
    /// `self`, so inserting in reverse yields `[codec, decoder, prepender,
    /// (compression,) handler]` from the channel inward.
    private func installSubsystem(
        handler: any NIOCore.ChannelHandler,
        maximumBufferSize: Int?,
        compressed: Bool,
        maxDecompressedBytes: Int,
        request: SSHChannelRequestEvent.SubsystemRequest,
        context: ChannelHandlerContext
    ) {
        do {
            let pipeline = context.pipeline.syncOperations
            try pipeline.addHandler(handler, position: .after(self))
            if compressed {
                try pipeline.addHandler(
                    CompressedFrameCodec(maxDecompressedBytes: maxDecompressedBytes),
                    position: .after(self)
                )
            }
            try pipeline.addHandler(LengthPrefixedFraming.makeFramePrepender(), position: .after(self))
            try pipeline.addHandler(
                LengthPrefixedFraming.makeFrameDecoder(maximumBufferSize: maximumBufferSize),
                position: .after(self)
            )
            // SSHChannelDataCodec bridges SSHChannelData ↔ ByteBuffer
            // so the downstream framing handlers operate on raw bytes.
            try pipeline.addHandler(SSHChannelDataCodec(), position: .after(self))
            if request.wantReply {
                context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            }
            pipeline.removeHandler(context: context, promise: nil)
        } catch {
            refuse(request, context: context)
        }
    }
}
