#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import GrafttyProtocol
import NIOCore
import NIOHTTP1
import NIOSSL

/// Web credentials are separate from SSH trust. The lock serializes proof
/// consumption and channel registration with revocation.
public final class WebBrowserApproval: @unchecked Sendable {
    public struct Request: Sendable {
        public let key: RemoteIdentityPublicKey
        public let name: String
        public let code: String
    }

    struct Challenge: Codable, Sendable {
        let message: Data
        let pairing: Bool
    }

    struct Session: Encodable, Sendable {
        let token: String
        let remaining: Double
    }

    private struct Pending {
        let key: Data
        let invitation: String?
        let pairing: Bool
        let deadline: ContinuousClock.Instant
    }

    private final class Grant {
        let key: Data
        let deadline: ContinuousClock.Instant
        let bearer = WebServer.WebSocketCredential()
        var tickets: [(key: WebServer.WebSocketCredential, deadline: ContinuousClock.Instant)] = []
        var channels: [ObjectIdentifier: Channel] = [:]
        var expiry: Task<Void, Never>?

        init(key: Data, deadline: ContinuousClock.Instant) {
            self.key = key
            self.deadline = deadline
        }
    }

    private let lock = NSLock()
    private let registry: WebBrowserRegistry
    private var activeOrigin: String?
    public var origin: String? { lock.withLock { activeOrigin } }

    public func activate(origin: String) {
        lock.withLock {
            guard !stopped, activeOrigin == nil else { return }
            activeOrigin = origin
        }
    }
    private let lifetime: Duration
    private let inviteLifetime: Duration
    private let approve: @Sendable (Request) async -> Bool
    private var invitation: (credential: WebServer.WebSocketCredential, deadline: ContinuousClock.Instant)?
    private var pending: [Data: Pending] = [:]
    private var grants: [Grant] = []
    private var generation = UUID()
    private var stopped = false

    public init(registry: WebBrowserRegistry, origin: String? = nil, lifetime: Duration = .seconds(28800),
                inviteLifetime: Duration = .seconds(120), approve: @escaping @Sendable (Request) async -> Bool) {
        self.registry = registry
        self.activeOrigin = origin
        self.lifetime = lifetime
        self.inviteLifetime = inviteLifetime
        self.approve = approve
    }

    var paired: [WebBrowserRegistry.Browser] { registry.paired.filter { $0.origin == origin } }
    public var isInviting: Bool { lock.withLock { invitation.map { $0.deadline > .now } ?? false } }

    public func invite() -> String {
        lock.withLock {
            generation = UUID()
            let credential = WebServer.WebSocketCredential()
            invitation = (credential, .now + inviteLifetime)
            return credential.token
        }
    }

    public func cancelInvite() {
        lock.withLock {
            generation = UUID()
            invitation = nil
        }
    }

    private func validInvite(_ token: String?) -> Bool {
        guard let invitation, invitation.deadline > .now, let token else { return false }
        return invitation.credential.matches(token[...])
    }

    func challenge(key: Data, invite: String?) -> Challenge? {
        lock.withLock {
            guard let origin = activeOrigin, !stopped, key.count == 32 else { return nil }
            let known = registry.contains(key, origin: origin)
            guard known || validInvite(invite) else { return nil }
            pending = pending.filter { $0.value.deadline > .now }
            guard pending.count < 128 else { return nil }
            let message = Data("Graftty Web sign in v1\0".utf8) + SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            pending[message] = Pending(key: key, invitation: invite, pairing: !known, deadline: .now + .seconds(30))
            return Challenge(message: message, pairing: !known)
        }
    }

    func authenticate(challenge: Data, signature: Data, name: String,
                      waiting: @Sendable () -> Void = {}) async -> Session? {
        guard let attempt = lock.withLock({ pending.removeValue(forKey: challenge) }),
              attempt.deadline > .now,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: attempt.key),
              publicKey.isValidSignature(signature, for: challenge),
              !Task.isCancelled else { return nil }
        if attempt.pairing, let invite = attempt.invitation {
            let ticket: UUID? = lock.withLock {
                guard validInvite(invite), !stopped else { return nil }
                invitation = nil
                return generation
            }
            guard let ticket, let identity = try? RemoteIdentityPublicKey(rawRepresentation: attempt.key) else { return nil }
            let code = PairingVerificationCode.nearby(transcript: attempt.key + challenge + Data(invite.utf8))
            let label = String(name.prefix(64))
            waiting()
            guard await approve(Request(key: identity, name: label, code: code)) else { return nil }
            return lock.withLock {
                guard let origin = activeOrigin, !stopped, !Task.isCancelled, ticket == generation else { return nil }
                registry.remember(attempt.key, name: label, origin: origin)
                return issueSession(for: attempt.key)
            }
        }
        return lock.withLock {
            guard let origin = activeOrigin, !stopped, registry.contains(attempt.key, origin: origin) else { return nil }
            if validInvite(attempt.invitation) { invitation = nil }
            return issueSession(for: attempt.key)
        }
    }

    private func issueSession(for key: Data) -> Session {
        if let existing = grants.first(where: { $0.key == key && $0.deadline > .now }) {
            let duration = ContinuousClock.now.duration(to: existing.deadline).components
            return Session(token: existing.bearer.token, remaining: Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
        }
        let grant = Grant(key: key, deadline: .now + lifetime)
        grants.append(grant)
        grant.expiry = Task.detached { [weak self, weak grant, lifetime] in
            guard (try? await Task.sleep(for: lifetime)) != nil, let grant else { return }
            self?.end { $0 === grant }
        }
        return Session(token: grant.bearer.token, remaining: Double(lifetime.components.seconds))
    }

    public func forget(_ key: Data) {
        end(updating: {
            if let activeOrigin { registry.forget(key, origin: activeOrigin) }
            pending = pending.filter { $0.value.key != key }
        }, matching: { $0.key == key })
    }

    public func revoke() {
        end(updating: {
            stopped = true
            pending.removeAll()
            invitation = nil
        }, matching: { _ in true })
    }

    private func end(updating change: () -> Void = {}, matching matches: (Grant) -> Bool) {
        let closing = lock.withLock {
            change()
            let expired = grants.filter(matches)
            grants.removeAll(where: matches)
            expired.forEach { $0.expiry?.cancel() }
            return expired.flatMap { $0.channels.values }
        }
        for channel in closing {
            channel.eventLoop.execute {
                guard channel.isActive else { return }
                if let tls = try? channel.pipeline.syncOperations.context(handlerType: NIOSSLServerHandler.self) {
                    tls.close(promise: nil)
                } else {
                    channel.close(promise: nil)
                }
            }
        }
    }

    private func authorized(_ authorization: [String]) -> Grant? {
        guard !stopped, authorization.count == 1, authorization[0].hasPrefix("Bearer ") else { return nil }
        let value = authorization[0].dropFirst(7)
        return grants.first { $0.deadline > .now && $0.bearer.matches(value) }
    }

    func accepts(_ authorization: [String]) -> Bool {
        lock.withLock { authorized(authorization) != nil }
    }

    func beginRequest(_ headers: HTTPHeaders, channel: Channel) -> Bool {
        let accepted = lock.withLock {
            guard let grant = authorized(headers["Authorization"]) else { return false }
            grant.channels[ObjectIdentifier(channel)] = channel
            return true
        }
        if accepted { observeClose(channel) }
        return accepted
    }

    func accepts(_ headers: HTTPHeaders, channel: Channel) -> Bool {
        lock.withLock { authorized(headers["Authorization"])?.channels[ObjectIdentifier(channel)] != nil }
    }

    func ticket(for channel: Channel) -> String? {
        lock.withLock {
            guard let grant = active(channel) else { return nil }
            grant.tickets.removeAll { $0.deadline <= .now }
            guard grant.tickets.count < 64 else { return nil }
            let key = WebServer.WebSocketCredential()
            grant.tickets.append((key, .now + .seconds(30)))
            return key.token
        }
    }

    func authorizeUpgrade(_ headers: HTTPHeaders, channel: Channel) -> Bool {
        guard let candidate = WebServer.WebSocketCredential.protocolToken(in: headers) else { return false }
        let accepted = lock.withLock {
            guard !stopped else { return false }
            for grant in grants where grant.deadline > .now {
                if let index = grant.tickets.firstIndex(where: { $0.deadline > .now && $0.key.matches(candidate) }) {
                    grant.tickets.remove(at: index)
                    grant.channels[ObjectIdentifier(channel)] = channel
                    return true
                }
            }
            return false
        }
        if accepted { observeClose(channel) }
        return accepted
    }

    private func observeClose(_ channel: Channel) {
        let id = ObjectIdentifier(channel)
        channel.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { for grant in self.grants { grant.channels[id] = nil } }
        }
    }

    private func active(_ channel: Channel) -> Grant? {
        guard !stopped else { return nil }
        return grants.first { $0.deadline > .now && $0.channels[ObjectIdentifier(channel)] != nil }
    }

    func isActive(_ channel: Channel) -> Bool {
        lock.withLock { active(channel) != nil }
    }
}
