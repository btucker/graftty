import Foundation
import GrafttyProtocol

/// The authenticated SSH surface host transports expose once connected.
/// `DirectSSHHostConnection` (Tailcat / TCP) conforms directly; the Mac-to-Mac
/// registry and its tests depend on this protocol and `DirectHostLink`.
public protocol RemoteHostLink: PanesStateDriverMaking {
    var initialKeyExchangeAlgorithm: String? { get }
    var state: RemoteHostConnectionState { get async }
    func setOnStateChange(
        _ handler: (@Sendable (RemoteHostConnectionState) -> Void)?
    ) async
    func makePaneControlDriver() async throws -> any PaneControlChannelDriver
    func makeWorktreeManagementDriver() async throws -> any WorktreeManagementChannelDriver
    func sendWorktreeManagement(
        _ request: WorktreeManagementRequest
    ) async throws -> WorktreeManagementResponse
    func openProjectSetupChannel() async throws -> ProjectSetupSend
    func makeTeamClient(
        handler: @escaping TeamRPCSession.Handler,
        onClose: @escaping @Sendable () async -> Void
    ) async throws -> TeamChannelClient
    func openTerminalClient(sessionName: String, preferPaged: Bool) async throws -> any WebSocketClient & Sendable
    func openTerminalClient(
        sessionName: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?
    ) async throws -> any WebSocketClient & Sendable
    func openTerminalClient(
        sessionName: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?,
        passThroughBinaryPaging: Bool
    ) async throws -> any WebSocketClient & Sendable
    func openTerminalClient(
        sessionName: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?,
        passThroughBinaryPaging: Bool,
        adaptiveOutputWindow: Bool
    ) async throws -> any WebSocketClient & Sendable
    #if canImport(Network)
    func forwardLocalPort(host: String, port: Int) async throws -> LocalPortForward
    #endif
    func close() async
}

/// Optional parent-service channel on an existing authenticated link. Borrowers
/// own this channel, not the interactive link's lifetime or state observer.
public protocol MCPHostLink: RemoteHostLink {
    func makeMCPControlClient(handler: @escaping TeamRPCSession.Handler,
                              onClose: @escaping @Sendable () async -> Void) async throws -> TeamChannelClient
}

extension DirectSSHHostConnection: MCPHostLink {}

/// A link that can open the host's Chat channel for an agent tab.
public protocol AgentChatHostLink: RemoteHostLink {
    func makeAgentChatClient() async throws -> AgentChatChannelClient
}

extension DirectSSHHostConnection: AgentChatHostLink {}

/// A link dialed over a direct TCP or Tailcat endpoint.
public protocol DirectHostLink: RemoteHostLink {
    func connect(host: String, port: Int) async throws
}

extension RemoteHostLink {
    public var initialKeyExchangeAlgorithm: String? { nil }

    public var classicalKeyExchangeNotice: String? {
        guard let algorithm = initialKeyExchangeAlgorithm,
              algorithm.hasPrefix("ecdh-sha2-") || algorithm.hasPrefix("curve25519-sha256") else { return nil }
        return "Classical SSH key exchange"
    }

    public func openTerminalClient(sessionName: String, preferPaged: Bool, initialGrid: DisplayGrid?) async throws -> any WebSocketClient & Sendable {
        try await openTerminalClient(sessionName: sessionName, preferPaged: preferPaged)
    }

    public func openTerminalClient(
        sessionName: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?,
        passThroughBinaryPaging: Bool
    ) async throws -> any WebSocketClient & Sendable {
        try await openTerminalClient(sessionName: sessionName, preferPaged: preferPaged, initialGrid: initialGrid)
    }

    public func openTerminalClient(
        sessionName: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?,
        passThroughBinaryPaging: Bool,
        adaptiveOutputWindow: Bool
    ) async throws -> any WebSocketClient & Sendable {
        try await openTerminalClient(
            sessionName: sessionName,
            preferPaged: preferPaged,
            initialGrid: initialGrid,
            hello: hello,
            visibility: visibility,
            resume: resume,
            passThroughBinaryPaging: passThroughBinaryPaging
        )
    }

    /// Reports only failed or closed transitions. Installs the link's single
    /// state-change handler, replacing any earlier one;
    /// `setOnStateChange(nil)` removes it.
    public func observeTerminalState(
        _ handler: @escaping @Sendable (RemoteHostConnectionState) -> Void
    ) async {
        await setOnStateChange { state in
            if state.isTerminal { handler(state) }
        }
    }

    /// A setup owns its subsystem channel from the first request through
    /// cleanup. Closing it cancels the host's active mutator and drops staging.
    public func openProjectSetupChannel() async throws -> ProjectSetupSend {
        let channel = try await makeWorktreeManagementDriver()
        let lifetime = ProjectSetupChannelLifetime(channel)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await channel.open()
        } onCancel: { channel.close() }
        return { request in
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await lifetime.channel.send(request)
            } onCancel: { lifetime.channel.close() }
        }
    }

    /// Sends one request on its own worktree-management channel, closing the
    /// channel however the request ends.
    public func sendWorktreeManagement(
        _ request: WorktreeManagementRequest
    ) async throws -> WorktreeManagementResponse {
        let driver = try await makeWorktreeManagementDriver()
        defer { driver.close() }
        try await driver.open()
        return try await driver.send(request)
    }
}

extension DirectSSHHostConnection: DirectHostLink {
    public func makePaneControlDriver() throws -> any PaneControlChannelDriver {
        try makePaneControlClient()
    }

    public func makeWorktreeManagementDriver() throws -> any WorktreeManagementChannelDriver {
        try makeWorktreeManagementClient()
    }

    public func openTerminalClient(sessionName: String, preferPaged: Bool) async throws -> any WebSocketClient & Sendable {
        try await openTerminalSession(sessionName: sessionName, preferPaged: preferPaged)
    }

    public func openTerminalClient(
        sessionName: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?
    ) async throws -> any WebSocketClient & Sendable {
        try await openTerminalSession(sessionName: sessionName, preferPaged: preferPaged, initialGrid: initialGrid)
    }

    public func openTerminalClient(
        sessionName: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?,
        passThroughBinaryPaging: Bool
    ) async throws -> any WebSocketClient & Sendable {
        try await openTerminalSession(
            sessionName: sessionName,
            preferPaged: preferPaged,
            initialGrid: initialGrid,
            hello: hello,
            visibility: visibility,
            resume: resume,
            passThroughBinaryPaging: passThroughBinaryPaging
        )
    }

    public func openTerminalClient(
        sessionName: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?,
        passThroughBinaryPaging: Bool,
        adaptiveOutputWindow: Bool
    ) async throws -> any WebSocketClient & Sendable {
        try await openTerminalSession(
            sessionName: sessionName,
            preferPaged: preferPaged,
            initialGrid: initialGrid,
            hello: hello,
            visibility: visibility,
            resume: resume,
            passThroughBinaryPaging: passThroughBinaryPaging,
            adaptiveOutputWindow: adaptiveOutputWindow
        )
    }
}

private final class ProjectSetupChannelLifetime: Sendable {
    let channel: any WorktreeManagementChannelDriver
    init(_ channel: any WorktreeManagementChannelDriver) { self.channel = channel }
    deinit { channel.close() }
}
