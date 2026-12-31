import Foundation
import GrafttyKit
import GrafttyProtocol

/// Routes only directly connected peers. Each peer answers from its local
/// roster, so paired Macs cannot recursively rediscover or relay each other.
@MainActor
final class RemoteTeamRouter {
    typealias Sender = @Sendable (Data) async throws -> Data
    typealias Handler = @MainActor @Sendable (RemoteDeviceID, Data) async -> Data

    private struct Route: Sendable {
        let id: UUID
        let label: String
        let order: UInt64
        let send: Sender
        let closeForReconnect: (@Sendable () async -> Void)?
    }

    private var routes: [RemoteDeviceID: [UUID: Route]] = [:]
    private var worktreeTargets: [String: (device: RemoteDeviceID, lastUsed: Date)] = [:]
    /// A local project and the device it is copied to.
    private struct SetupTarget: Hashable {
        let device: RemoteDeviceID
        let source: String
    }

    /// A creation that needed automatic project setup first.
    private enum SetupOperation {
        case running(SetupTarget)
        /// `reported` once a caller has received the reply.
        case finished(ResponseMessage, reported: Bool = false)
    }

    private var setupOperations: [String: SetupOperation] = [:]
    private var lastSetup: [RemoteDeviceID: Task<String, any Error>] = [:]
    /// Projects to set up again, because the host may have registered the checkout without its configuration or an agent.
    private var incompleteSetups: Set<SetupTarget> = []
    /// Copies the project at a local path to the device and returns its registered path there.
    var setUpProject: (@MainActor (RemoteDeviceID, String, Set<TeamHookRuntime>) async throws -> String)?
    enum GitRelayShare { case unavailable, existing, added }
    /// Records that the user approved work on a branch of the local project at this path.
    var allowGitRelay: (@MainActor (RemoteDeviceID, String, RemoteWorktreeCreation) async -> GitRelayShare)?
    var withdrawGitRelay: (@MainActor (RemoteDeviceID, RemoteWorktreeCreation) async -> Void)?
    var launchPollInterval = Duration.seconds(2)
    private var sequence: UInt64 = 0
    private var reconnectsInFlight: Set<UUID> = []
    var savedHostName: (RemoteDeviceID) -> String? = { _ in nil }
    var handler: Handler = { _, _ in
        (try? JSONEncoder().encode(RemoteTeamResponse.error("Team messaging is not ready"))) ?? Data()
    }

    func register(
        deviceID: RemoteDeviceID, connectionID: UUID, label: String,
        closeForReconnect: (@Sendable () async -> Void)? = nil,
        send: @escaping Sender
    ) {
        sequence &+= 1
        routes[deviceID, default: [:]][connectionID] = Route(
            id: connectionID, label: label, order: sequence, send: send,
            closeForReconnect: closeForReconnect
        )
    }

    func reconnectClient(target: String) async -> ResponseMessage {
        // Only host-side routes represent viewers. An outgoing connection
        // to the same device must never substitute for a missing viewer.
        let clients = routes.compactMap { device, connections -> (RemoteDeviceID, Route)? in
            connections.values.filter { $0.closeForReconnect != nil }
                .max { $0.order < $1.order }.map { (device, $0) }
        }
        let ids = clients.filter { $0.0.value == target }
        let matches = ids.isEmpty ? clients.filter { $0.1.label == target } : ids
        guard matches.count == 1 else {
            let choices = clients.map { "\($0.1.label): \($0.0.value)" }.sorted().joined(separator: ", ")
            let reason = matches.isEmpty ? "Unknown or disconnected" : "Ambiguous"
            return .error("\(reason) viewing Mac '\(target)'. Connected clients: \(choices.isEmpty ? "none" : choices)")
        }
        let (device, route) = matches[0]
        guard reconnectsInFlight.insert(route.id).inserted else {
            return .error("A reconnect request for \(route.label) is already in progress")
        }
        defer { reconnectsInFlight.remove(route.id) }
        do {
            let data = try await route.send(JSONEncoder().encode(RemoteTeamRequest.prepareReconnect))
            switch try JSONDecoder().decode(RemoteTeamResponse.self, from: data) {
            case .ok:
                guard routes[device]?[route.id] != nil else {
                    return .error("The viewing Mac's connection changed during the reconnect request; check its status")
                }
                // The viewer has acknowledged and armed reconnect. Closing
                // this exact subsystem is the commit signal, so teardown
                // cannot consume the acknowledgement or close a replacement.
                unregister(deviceID: device, connectionID: route.id)
                await route.closeForReconnect?()
                return .ok
            case .error(let message):
                return .error(message)
            case .members, .worktreeCreate, .gitRelay:
                return .error("Unexpected response to client reconnect; update Graftty on both Macs")
            }
        } catch {
            return .error("Client reconnect was not acknowledged; the client may still reconnect. Check its status before retrying: \(error)")
        }
    }

    func unregister(deviceID: RemoteDeviceID, connectionID: UUID) {
        routes[deviceID]?[connectionID] = nil
        if routes[deviceID]?.isEmpty == true { routes[deviceID] = nil }
    }

    func receive(from deviceID: RemoteDeviceID, data: Data) async -> Data {
        await handler(deviceID, data)
    }

    func send(callerWorktree: String, callerAgentID: String?, recipient: String, text: String, priority: TeamInboxPriority) async -> ResponseMessage {
        guard let address = RemoteTeamAddress(rawValue: recipient) else {
            return .error("Invalid remote team address")
        }
        guard let route = preferredRoute(for: address.deviceID) else {
            return .error("Remote Mac is disconnected or does not support team messaging; connect it and update Graftty on both Macs")
        }
        do {
            let request = RemoteTeamRequest.send(
                senderWorktree: callerWorktree,
                senderAgentID: callerAgentID,
                recipientWorktree: address.worktreePath,
                recipientSuffix: address.suffix,
                text: text,
                priority: priority
            )
            let data = try await route.send(JSONEncoder().encode(request))
            switch try JSONDecoder().decode(RemoteTeamResponse.self, from: data) {
            case .ok: return .ok
            case .error(let message): return .error(message)
            case .members, .worktreeCreate, .gitRelay: return .error("Unexpected response to remote team send")
            }
        } catch {
            // Never retry a send automatically: the peer may have persisted
            // the row before its acknowledgement was lost.
            return .error("Remote team send was not acknowledged; delivery may have occurred: \(error)")
        }
    }

    func members() async -> [TeamListMember] {
        let selected = routes.keys.compactMap { device in
            preferredRoute(for: device).map { route in
                RemoteTeamRoster.Peer(deviceID: device, connectionID: route.id, label: savedHostName(device) ?? route.label, send: route.send)
            }
        }
        return await RemoteTeamRoster.members(from: selected) { peer in
            routes[peer.deviceID]?[peer.connectionID] != nil
        }
    }

    func worktree(
        target: String, request: RemoteWorktreeRequest, repos: [RepoEntry],
        readOrigin: GitRepositoryOrigin.Loader? = nil,
        authorize: (@MainActor (RemoteDeviceID, UUID, String, RemoteWorktreeRequest) async -> ResponseMessage?)? = nil
    ) async -> ResponseMessage {
        let cutoff = Date().addingTimeInterval(-60 * 60)
        worktreeTargets = worktreeTargets.filter { $0.value.lastUsed > cutoff }
        setupOperations = setupOperations.filter { id, operation in
            if case .running = operation { return true }
            return worktreeTargets[id] != nil
        }
        let device: RemoteDeviceID
        if let pinned = worktreeTargets[request.operationID] {
            device = pinned.device
        } else {
            let selected = routes.keys.compactMap { device in
                preferredRoute(for: device).map { (device, savedHostName(device) ?? $0.label) }
            }
            let ids = selected.filter { $0.0.value == target }
            let matches = ids.isEmpty ? selected.filter { $0.1 == target } : ids
            guard matches.count == 1 else {
                let choices = selected.map { "\($0.1): \($0.0.value)" }.sorted().joined(separator: ", ")
                return .error("\(matches.isEmpty ? "Unknown or disconnected" : "Ambiguous") Mac '\(target)'. Connected Macs: \(choices.isEmpty ? "none" : choices)")
            }
            device = matches[0].0
        }
        // Pin before reading Git metadata, which suspends this actor too.
        worktreeTargets[request.operationID] = (device, Date())
        // The first request was approved, so polling it must not ask again.
        switch setupOperations[request.operationID] {
        case .running:
            return .worktreeCreateRetry(operationID: request.operationID)
        case .finished(.worktreeCreate, _):
            // The host has fresher progress than the retained reply, also for MCP, which polls by resending the launch.
            return await dispatch(.status(operationID: request.operationID), to: device)
        case .finished(_, reported: true) where request.creation != nil:
            // The caller already saw this failure, so this is a retry. It needs approval again.
            setupOperations[request.operationID] = nil
        case .finished(let response, _):
            setupOperations[request.operationID] = .finished(response, reported: true)
            return response
        case nil: break
        }
        let outgoing: RemoteWorktreeRequest
        do {
            switch request {
            case .create(let creation): outgoing = .create(try await creation.resolvingSourceProject(in: repos, readOrigin: readOrigin))
            case .createWithSelection(let creation, let selection):
                outgoing = .createWithSelection(try await creation.resolvingSourceProject(in: repos, readOrigin: readOrigin), selection)
            case .createDefaultAgent(let creation):
                outgoing = .createDefaultAgent(try await creation.resolvingSourceProject(in: repos, readOrigin: readOrigin))
            case .status: outgoing = request
            }
        } catch { return .error(String(describing: error)) }
        guard let route = preferredRoute(for: device) else {
            return .error("Destination Mac \(device.value) is disconnected; operation \(request.operationID) may still finish. Check that Mac before creating another worktree")
        }
        // Authorize the pinned device and resolved project, never a mutable nickname.
        if let authorize {
            let refusal = await authorize(device, route.id, savedHostName(device) ?? route.label, outgoing)
            guard isPreferredConnection(route.id, for: device) else {
                return .error("The destination connection changed. Retry the request.")
            }
            if let refusal { return refusal }
        }
        guard let setUpProject, let target = setupTarget(for: outgoing, on: device, in: repos) else {
            return await launch(outgoing, on: device, in: repos)
        }
        // The host registers a checkout before it is configured, so an origin match alone does not mean it is ready.
        if !needsSetup(target) {
            let response = await launch(outgoing, on: device, in: repos)
            guard case .error(let message) = response, TrackedProjectLookup.isUnknownOrigin(message) else { return response }
        }
        // A concurrent retry can reach this point first.
        if setupOperations[request.operationID] == nil {
            setupOperations[request.operationID] = .running(target)
            startSetup(outgoing, for: target, in: repos, setUpProject: setUpProject)
        }
        return .worktreeCreateRetry(operationID: request.operationID)
    }

    /// An explicit project is never copied.
    private func setupTarget(for request: RemoteWorktreeRequest, on device: RemoteDeviceID, in repos: [RepoEntry]) -> SetupTarget? {
        guard let creation = request.creation, creation.project == nil,
              let source = repos.first(where: { $0.worktrees.contains { $0.path == creation.callerWorktree } }) else { return nil }
        return SetupTarget(device: device, source: source.path)
    }

    private func needsSetup(_ target: SetupTarget) -> Bool {
        incompleteSetups.contains(target) || setupOperations.values.contains {
            if case .running(target) = $0 { true } else { false }
        }
    }

    /// Setup outlives the CLI's two-second socket requests, so the app finishes
    /// the creation itself and keeps the result for the next poll.
    private func startSetup(
        _ request: RemoteWorktreeRequest, for target: SetupTarget, in repos: [RepoEntry],
        setUpProject: @escaping @MainActor (RemoteDeviceID, String, Set<TeamHookRuntime>) async throws -> String
    ) {
        let device = target.device
        let previous = lastSetup[device]
        let agents = Set([request.creation?.agentRuntime].compactMap { $0 })
        let setup = Task { @MainActor in
            // A later launch reuses the checkout and adds only its own agent.
            _ = await previous?.result
            return try await setUpProject(device, target.source, agents)
        }
        lastSetup[device] = setup
        Task { @MainActor in
            let result: ResponseMessage
            do {
                let project = try await setup.value
                incompleteSetups.remove(target)
                let creation = request.targeting(project: project)
                var response = await launch(creation, on: device, in: repos)
                // The destination deduplicates by operation ID, so a lost reply is safe to resend.
                for _ in 0..<30 {
                    guard case .worktreeCreateRetry = response else { break }
                    try await Task.sleep(for: .seconds(1))
                    response = await launch(creation, on: device, in: repos)
                }
                if case .worktreeCreateRetry = response {
                    response = .error("The project is ready, but the host did not confirm worktree creation. Check it before retrying.")
                }
                // No agent was named, so setup installed none. The next launch can name one.
                if response == .error(AgentPreference.Error.noDefault.localizedDescription) { incompleteSetups.insert(target) }
                result = response
            } catch {
                if error is RemoteProjectAutoSetup.IncompleteSetupError { incompleteSetups.insert(target) }
                let reason = (error as? RemoteWorktreeError)?.description ?? error.localizedDescription
                result = .error("Could not set up this project on the host: \(reason)")
            }
            setupOperations[request.operationID] = .finished(result)
            worktreeTargets[request.operationID] = (device, Date())
        }
    }

    /// Creates the worktree, then lets the host fetch the project and push this branch through this Mac.
    /// Only an origin match identifies the local project, so an explicit project shares nothing.
    private func launch(_ request: RemoteWorktreeRequest, on device: RemoteDeviceID, in repos: [RepoEntry]) async -> ResponseMessage {
        let response = await dispatch(request, to: device)
        guard case .worktreeCreate(let status) = response, status.state != .failed, let allowGitRelay,
              let creation = request.creation, let origin = creation.origin,
              let source = repos.first(where: { $0.worktrees.contains { $0.path == creation.callerWorktree } }) else { return response }
        let share = await allowGitRelay(device, source.path, creation)
        if share == .added, status.state != .ready { withdrawAfterFailure(of: creation, on: device) }
        guard share != .unavailable, let route = preferredRoute(for: device) else { return response }
        // Older hosts reject this. They keep using their own Git sign-in.
        Task { _ = try? await route.send(JSONEncoder().encode(RemoteTeamRequest.offerGitRelay(origin))) }
        return response
    }

    /// Hosts accept a launch before Git creates the worktree, so the app follows it even if the caller stops polling.
    private func withdrawAfterFailure(of creation: RemoteWorktreeCreation, on device: RemoteDeviceID) {
        let interval = launchPollInterval
        Task { [weak self] in
            for _ in 0..<450 {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                guard case .worktreeCreate(let status) = await dispatch(.status(operationID: creation.operationID), to: device) else { continue }
                if status.state == .failed { await withdrawGitRelay?(device, creation) }
                if status.state == .failed || status.state == .ready { return }
            }
        }
    }

    /// Sends a Git request to the Mac that launched work here. Only that Mac's own connection qualifies.
    func relayGit(_ request: GitRelayRequest, to parent: RemoteDeviceID) async -> ResponseMessage {
        guard let route = routes[parent]?.values.filter({ $0.closeForReconnect != nil }).max(by: { $0.order < $1.order }) else {
            return .error("The Mac that launched this worktree is not connected. Commits stay on this host until it reconnects.")
        }
        return await GitRelay.forward(request, send: route.send)
    }

    private func dispatch(_ request: RemoteWorktreeRequest, to device: RemoteDeviceID) async -> ResponseMessage {
        guard let route = preferredRoute(for: device) else {
            return .error("Destination Mac \(device.value) is disconnected; operation \(request.operationID) may still finish. Check that Mac before creating another worktree")
        }
        do {
            let data = try await route.send(JSONEncoder().encode(RemoteTeamRequest.worktree(request)))
            switch try JSONDecoder().decode(RemoteTeamResponse.self, from: data) {
            case .worktreeCreate(let status):
                guard status.operationID == request.operationID else {
                    throw RemoteWorktreeError("Mismatched remote operation ID")
                }
                let address = try RemoteTeamAddress(deviceID: device, worktreePath: status.worktreePath)
                return .worktreeCreate(.init(operationID: status.operationID, state: status.state,
                    worktreePath: status.worktreePath, messageAddress: address.rawValue, error: status.error, progress: status.progress))
            case .error(let message):
                if request.selection != nil && message.hasPrefix("Invalid remote team request") {
                    return .error("The destination rejected the model, effort or role request. Update Graftty on both Macs.")
                }
                return .error(message)
            case .ok, .members, .gitRelay:
                throw RemoteWorktreeError("Unexpected response; update Graftty on both Macs")
            }
        } catch TeamRPCSession.SessionError.timedOut {
            return .worktreeCreateRetry(operationID: request.operationID)
        } catch {
            return .error("Remote worktree operation \(request.operationID) was not acknowledged and may still finish. Check the destination before creating another worktree. Both Macs must support remote worktree creation: \(error)")
        }
    }

    func isPreferredConnection(_ id: UUID, for device: RemoteDeviceID) -> Bool {
        preferredRoute(for: device)?.id == id
    }

    private func preferredRoute(for device: RemoteDeviceID) -> Route? {
        routes[device]?.values.max { $0.order < $1.order }
    }
}
