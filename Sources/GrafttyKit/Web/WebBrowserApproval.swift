#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import NIOCore
import NIOHTTP1
import NIOSSL

/// One in-memory grant per listener. Mac Settings alone can issue or revoke.
/// The lock serializes redemption and channel registration with revocation.
/// Never close a channel under the lock, since its callbacks can run inline.
public final class WebBrowserApproval: @unchecked Sendable {
    /// @spec WEB-2.10
    /// When the Mac preauthorizes a browser, the application shall throttle redemption attempts, accept the code once for eight hours from issue, and expire access at that same deadline or on revocation or stop.
    public enum Status: Sendable {
        case off
        case waiting(code: String, expires: Date)
        case redeemed(expires: Date)
    }

    struct Session: Encodable {
        let token: String
        let expires: TimeInterval
        let remaining: Double
    }

    private struct Grant {
        let deadline: ContinuousClock.Instant
        let expires: Date
        var code: String?
        var attempts = 0
        var retryAfter: ContinuousClock.Instant
        let bearer = WebServer.WebSocketCredential()
        var tickets: [(key: WebServer.WebSocketCredential, deadline: ContinuousClock.Instant)] = []
    }

    private let lock = NSLock()
    private var grant: Grant?
    private var channels: [ObjectIdentifier: Channel] = [:]
    private var expiry: Task<Void, Never>?
    private let lifetime: Duration
    private let now: @Sendable () -> ContinuousClock.Instant

    public convenience init() { self.init(now: { .now }) }

    init(lifetime: Duration = .seconds(8 * 3600), now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.lifetime = lifetime
        self.now = now
    }

    private var current: Grant? {
        guard let grant, now() < grant.deadline else { return nil }
        return grant
    }

    public var status: Status {
        lock.withLock {
            guard let grant = current else { return .off }
            if let code = grant.code { return .waiting(code: code, expires: grant.expires) }
            return .redeemed(expires: grant.expires)
        }
    }

    @MainActor public func issue() {
        revoke()
        let start = now()
        let deadline = start + lifetime
        // 26 uniform base32 characters, excluding ambiguous glyphs (130 bits).
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let code = String((0..<26).map { _ in alphabet.randomElement()! })
        lock.withLock {
            grant = Grant(deadline: deadline, expires: Date().addingTimeInterval(Double(lifetime.components.seconds)),
                          code: code, retryAfter: start)
            expiry = Task.detached { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                self?.clear(ifDeadline: deadline)
            }
        }
    }

    public func revoke() { clear(ifDeadline: nil) }

    private func clear(ifDeadline deadline: ContinuousClock.Instant?) {
        let closing: [Channel] = lock.withLock {
            if let deadline, deadline != grant?.deadline { return [] }
            expiry?.cancel()
            expiry = nil
            grant = nil
            defer { channels.removeAll() }
            return Array(channels.values)
        }
        for channel in closing {
            // Revocation must not wait for an idle peer to acknowledge TLS
            // close_notify. Start the outbound close below the TLS handler.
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

    private func remaining(_ grant: Grant) -> Double {
        let duration = (grant.deadline - now()).components
        return max(0, Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
    }

    func redeem(_ code: String) -> Session? {
        lock.withLock {
            guard var grant = current, let expected = grant.code else { return nil }
            let instant = now()
            if instant >= grant.retryAfter {
                grant.attempts = 0
                grant.retryAfter = instant + .seconds(30)
            }
            guard grant.attempts < 8 else { return nil }
            grant.attempts += 1
            defer { self.grant = grant }
            guard code.utf8.count == expected.utf8.count,
                  SHA256.hash(data: Data(code.utf8)) == SHA256.hash(data: Data(expected.utf8)) else { return nil }
            grant.code = nil
            return Session(token: grant.bearer.token, expires: grant.expires.timeIntervalSince1970, remaining: remaining(grant))
        }
    }

    private func authorized(_ authorization: [String]) -> Grant? {
        guard let grant = current, grant.code == nil, authorization.count == 1,
              authorization[0].hasPrefix("Bearer "),
              grant.bearer.matches(authorization[0].dropFirst(7)) else { return nil }
        return grant
    }

    func accepts(_ authorization: [String]) -> Bool {
        lock.withLock { authorized(authorization) != nil }
    }

    func beginRequest(_ headers: HTTPHeaders, channel: Channel) -> Bool {
        let accepted = lock.withLock {
            guard authorized(headers["Authorization"]) != nil else { return false }
            channels[ObjectIdentifier(channel)] = channel
            return true
        }
        if accepted { observeClose(channel) }
        return accepted
    }

    func session(_ headers: HTTPHeaders, channel: Channel) -> (expires: TimeInterval, remaining: Double)? {
        lock.withLock {
            guard channels[ObjectIdentifier(channel)] != nil,
                  let grant = authorized(headers["Authorization"]) else { return nil }
            return (grant.expires.timeIntervalSince1970, remaining(grant))
        }
    }

    /// Bound outstanding handshakes, including tabs that requested a ticket
    /// but closed before upgrading. Each pane asks for a separate ticket.
    func ticket(for channel: Channel) -> String? {
        lock.withLock {
            guard var grant = current, channels[ObjectIdentifier(channel)] != nil else { return nil }
            let instant = now()
            grant.tickets.removeAll { $0.deadline <= instant }
            guard grant.tickets.count < 64 else { return nil }
            let key = WebServer.WebSocketCredential()
            grant.tickets.append((key, instant + .seconds(30)))
            self.grant = grant
            return key.token
        }
    }

    func authorizeUpgrade(_ headers: HTTPHeaders, channel: Channel) -> Bool {
        guard let candidate = WebServer.WebSocketCredential.protocolToken(in: headers) else { return false }
        let accepted = lock.withLock {
            guard var grant = current, grant.code == nil,
                  let index = grant.tickets.firstIndex(where: { $0.deadline > now() && $0.key.matches(candidate) })
            else { return false }
            grant.tickets.remove(at: index)
            self.grant = grant
            channels[ObjectIdentifier(channel)] = channel
            return true
        }
        if accepted { observeClose(channel) }
        return accepted
    }

    private func observeClose(_ channel: Channel) {
        let id = ObjectIdentifier(channel)
        channel.closeFuture.whenComplete { [weak self] _ in
            self?.lock.withLock { self?.channels[id] = nil }
        }
    }

    func isActive(_ channel: Channel) -> Bool {
        lock.withLock { current != nil && channels[ObjectIdentifier(channel)] != nil }
    }
}
