import Foundation
import GrafttyProtocol
import MCP

public struct MCPProxyEndpoint: Sendable {
    public let transport: any Transport
    public let stop: @Sendable () async -> Void
    public init(transport: any Transport, stop: @escaping @Sendable () async -> Void = {}) {
        self.transport = transport; self.stop = stop
    }
    public func close() async { await transport.disconnect(); await stop() }
}

/// One broker belongs to one authenticated SSH channel. Session IDs cannot be
/// reopened or moved to a new connection. A failed send is never retried here.
public actor MCPProxyBroker {
    public typealias Authorize = @Sendable (MCPProxyScope, RemoteMacConnectionSummary.ID) throws -> MCPProxyPolicy.Server
    public typealias AuthorizeGrant = @Sendable (MCPProxyScope, RemoteMacConnectionSummary.ID) throws -> MCPProxyPolicy.Authorization
    public typealias Factory = @Sendable (MCPProxyPolicy.Server) async throws -> MCPProxyEndpoint
    public static let maximumMessageBytes = 256 * 1024
    public static let maximumSessions = 32
    private struct Session {
        let scope: MCPProxyScope
        let definition: MCPProxyPolicy.Authorization
        var endpoint: MCPProxyEndpoint?
        var reader: Task<Void, Never>?
        var monitor: Task<Void, Never>?
        var sends: [UUID: Task<Void, Never>] = [:]
        var lastSend: Task<Void, Never>?
        var sendingBytes = 0
        var budget = MCPMessageBudget()
        var queued: [Data] = []
        var queueBytes = 0
        var transportEnded = false
        var error: MCPProxyError?
        var lastActivity = ContinuousClock.now

        /// Returns nil when a denied call was answered locally.
        mutating func prepareSend(_ raw: Data) throws -> Data? {
            guard let object = MCPProxyBroker.messageObject(raw) else { throw MCPProxyError.invalidRequest }
            try budget.record(object, from: .worker)
            lastActivity = .now
            let message: Data
            if let allowed = definition.allowedTools {
                if object["method"] as? String == "tools/call" {
                    let params = object["params"] as? [String: Any]
                    guard let name = params?["name"] as? String, allowed.contains(Data(name.utf8)) else {
                        if let callID = object["id"], !(callID is NSNull) {
                            let denial: [String: Any] = ["jsonrpc": "2.0", "id": callID,
                                "error": ["code": -32602, "message": "Tool is unavailable for this grant."]]
                            try budget.record(denial, from: .parent)
                            try enqueue(JSONSerialization.data(withJSONObject: denial))
                        }
                        return nil
                    }
                }
                // Forward the same interpretation we authorized, including for repeated JSON keys.
                message = try JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes)
            } else {
                message = raw
            }
            guard message.count <= MCPProxyBroker.maximumMessageBytes else { throw MCPProxyError.invalidRequest }
            guard sends.count < 16, sendingBytes + message.count <= 2 * MCPProxyBroker.maximumMessageBytes else {
                throw MCPProxyError.overloaded
            }
            return message
        }

        mutating func enqueue(_ reply: Data) throws {
            guard queued.count < 32, queueBytes + reply.count <= MCPProxyBroker.maximumMessageBytes else {
                throw MCPProxyError.overloaded
            }
            queued.append(reply)
            queueBytes += reply.count
        }
    }
    private let peer: RemoteMacConnectionSummary.ID
    private let authorizeGrant: AuthorizeGrant
    private let makeTransport: Factory
    private var sessions: [UUID: Session] = [:]
    private var closed = false
    public var isClosed: Bool { closed }

    public init(peer: RemoteMacConnectionSummary.ID, authorize: @escaping Authorize,
                makeTransport: @escaping Factory = { try await MCPProxyUpstream.open($0) }) {
        self.init(peer: peer, authorizeGrant: { scope, peer in
            try MCPProxyPolicy.Authorization(server: authorize(scope, peer))
        }, makeTransport: makeTransport)
    }

    public init(peer: RemoteMacConnectionSummary.ID, authorizeGrant: @escaping AuthorizeGrant,
                makeTransport: @escaping Factory = { try await MCPProxyUpstream.open($0) }) {
        // The caller binds authorization to this authenticated peer, never to a
        // worker-supplied identity. This broker is discarded on disconnect.
        self.peer = peer; self.authorizeGrant = authorizeGrant; self.makeTransport = makeTransport
    }

    public func handle(_ bytes: Data) async -> Data {
        let response: MCPProxyResponse
        if bytes.count <= 2 * Self.maximumMessageBytes,
           let request = try? JSONDecoder().decode(MCPProxyRequest.self, from: bytes) {
            response = await handle(request)
        } else { response = .error(.invalidRequest) }
        return (try? JSONEncoder().encode(response)) ?? Data()
    }

    public func handle(_ request: MCPProxyRequest) async -> MCPProxyResponse {
        guard !closed, !Task.isCancelled else { return .error(.unavailable) }
        switch request {
        case .open(let id, let scope):
            guard sessions[id] == nil else { return .error(.invalidRequest) }
            guard sessions.count < 1024, sessions.values.filter({ $0.error == nil }).count < Self.maximumSessions else { return .error(.overloaded) }
            let definition: MCPProxyPolicy.Authorization
            do { definition = try authorizeGrant(scope, peer) } catch { return .error(.unauthorized) }
            sessions[id] = Session(scope: scope, definition: definition)
            do {
                let endpoint = try await makeTransport(definition.server)
                guard !closed, sessions[id]?.error == nil, !Task.isCancelled,
                      (try? authorizeGrant(scope, peer)) == definition else {
                    await endpoint.close(); await fail(id, .unauthorized); return .error(.unauthorized)
                }
                sessions[id]?.endpoint = endpoint
                try await endpoint.transport.connect()
                guard !closed, sessions[id]?.error == nil, !Task.isCancelled,
                      (try? authorizeGrant(scope, peer)) == definition else {
                    await fail(id, .unauthorized); return .error(.unauthorized)
                }
                sessions[id]?.reader = Task { [weak self] in
                    do {
                        for try await message in await endpoint.transport.receive() {
                            guard !Task.isCancelled else { return }
                            await self?.enqueue(message, id: id)
                        }
                    } catch { }
                    await self?.upstreamEnded(id)
                }
                sessions[id]?.monitor = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                        guard await self?.check(id) == true else { return }
                    }
                }
                return .opened
            } catch { await fail(id, .unavailable); return .error(.unavailable) }
        case .close(let id):
            await fail(id, .unavailable)
            return .closed
        case .send(let id, let rawMessage):
            guard await canSend(id), let session = sessions[id], let endpoint = session.endpoint else { return failure(id) }
            let message: Data
            do {
                guard let prepared = try sessions[id]?.prepareSend(rawMessage) else { return .accepted }
                message = prepared
            } catch let error as MCPProxyError { await fail(id, error); return .error(error) }
            catch { await fail(id, .invalidRequest); return .error(.invalidRequest) }
            let sendID = UUID()
            sessions[id]?.sendingBytes += message.count
            let previous = session.lastSend
            let task = Task { [weak self] in
                await previous?.value
                guard !Task.isCancelled, await self?.canSend(id) == true else {
                    await self?.sent(id, sendID: sendID, bytes: message.count); return
                }
                do { try await endpoint.transport.send(message) }
                catch {
                    // EOF cancels pending writes while retaining complete replies.
                    // A cancellation from that cleanup must not discard them.
                    if !Task.isCancelled { await self?.fail(id, .outcomeUnknown) }
                }
                await self?.sent(id, sendID: sendID, bytes: message.count)
            }
            sessions[id]?.sends[sendID] = task
            sessions[id]?.lastSend = task
            return .accepted
        case .receive(let id):
            guard await check(id), let session = sessions[id] else { return failure(id) }
            sessions[id]?.queued = []; sessions[id]?.queueBytes = 0
            if session.transportEnded { await fail(id, .outcomeUnknown) }
            return .messages(session.queued)
        }
    }

    public func close() async {
        closed = true
        for id in sessions.keys { await fail(id, .outcomeUnknown) }
    }

    private func failure(_ id: UUID) -> MCPProxyResponse {
        .error(sessions[id]?.error ?? (sessions[id]?.transportEnded == true ? .outcomeUnknown : .unavailable))
    }
    private func canSend(_ id: UUID) async -> Bool {
        await check(id) && sessions[id]?.transportEnded == false
    }
    private func check(_ id: UUID) async -> Bool {
        guard !closed, let session = sessions[id], session.error == nil else { return false }
        guard (try? authorizeGrant(session.scope, peer)) == session.definition else { await fail(id, .unauthorized); return false }
        guard !session.budget.hasExpired(), session.lastActivity.duration(to: .now) < .seconds(3600) else { await fail(id, .outcomeUnknown); return false }
        return true
    }
    private func enqueue(_ message: Data, id: UUID) async {
        guard await check(id) else { return }
        guard let object = Self.messageObject(message) else { await fail(id, .invalidRequest); return }
        do {
            let listsTools = try sessions[id]?.budget.record(object, from: .parent)
            let allowed = sessions[id]?.definition.allowedTools
            // Under a restricted grant, an uncorrelated result cannot safely be classified.
            if allowed != nil, object["result"] != nil, listsTools == nil { throw MCPProxyError.invalidRequest }
            if listsTools == true, let allowed, object["result"] != nil {
                let reply = try Self.filteredToolList(object, allowed: allowed)
                try sessions[id]?.enqueue(reply)
            } else {
                try sessions[id]?.enqueue(message)
            }
        } catch let error as MCPProxyError { await fail(id, error) }
        catch { await fail(id, .invalidRequest) }
    }

    private static func filteredToolList(_ response: [String: Any], allowed: Set<Data>) throws -> Data {
        var object = response
        guard var result = object["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else { throw MCPProxyError.invalidRequest }
        result["tools"] = tools.filter { tool in
            guard let name = tool["name"] as? String else { return false }
            return allowed.contains(Data(name.utf8))
        }
        object["result"] = result
        return try JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes)
    }

    private func sent(_ id: UUID, sendID: UUID, bytes: Int) {
        guard sessions[id]?.sends.removeValue(forKey: sendID) != nil else { return }
        sessions[id]?.sendingBytes -= bytes
    }
    private func upstreamEnded(_ id: UUID) async {
        guard let session = sessions[id], session.error == nil, !session.transportEnded else { return }
        sessions[id]?.transportEnded = true
        sessions[id]?.reader = nil; sessions[id]?.endpoint = nil
        sessions[id]?.sends = [:]; sessions[id]?.lastSend = nil; sessions[id]?.sendingBytes = 0
        session.sends.values.forEach { $0.cancel() }
        // Keep the monitor while replies wait for an authorized receive. Hard
        // failures still use fail(), which discards the queue immediately.
        if session.queued.isEmpty { await fail(id, .outcomeUnknown) }
        await session.endpoint?.close()
    }
    private func fail(_ id: UUID, _ error: MCPProxyError) async {
        guard let session = sessions[id], session.error == nil else { return }
        sessions[id]?.error = error
        sessions[id]?.reader = nil; sessions[id]?.monitor = nil; sessions[id]?.endpoint = nil
        sessions[id]?.sends = [:]; sessions[id]?.lastSend = nil; sessions[id]?.sendingBytes = 0; sessions[id]?.queued = []; sessions[id]?.queueBytes = 0
        session.reader?.cancel(); session.monitor?.cancel()
        session.sends.values.forEach { $0.cancel() }
        await session.endpoint?.close()
    }
    static func validMessage(_ data: Data) -> Bool { messageObject(data) != nil }

    private static func messageObject(_ data: Data) -> [String: Any]? {
        guard data.count <= maximumMessageBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["jsonrpc"] as? String == "2.0",
              object["method"] is String || object["result"] != nil || object["error"] != nil else { return nil }
        return object
    }
}
