#if canImport(Network)
import Foundation
import GrafttyProtocol
import Network

/// Keeps a sign-in page's return address open on this device until the page has used it.
@MainActor
public final class SignInForwards {
    public typealias Sleep = @Sendable (Duration) async throws -> Void

    /// The host approves a return address for this long.
    public static let limit: Duration = .seconds(900)
    /// Lets the browser finish loading the last page of the sign-in.
    public static let grace: Duration = .seconds(60)

    private struct Entry {
        let hostID: UUID
        let forwards: LoopbackForwards
        let limit: Task<Void, Never>
        var grace: Task<Void, Never>?
    }
    private var entries: [UUID: Entry] = [:]
    private let sleep: Sleep

    public init(sleep: @escaping Sleep = { try await Task.sleep(for: $0) }) { self.sleep = sleep }

    public var isEmpty: Bool { entries.isEmpty }

    /// Forwards exactly the port that the page returns to. Throws if this device can't use that port.
    public func open(_ url: URL, callbackHost: String, hostID: UUID, connect: @escaping LoopbackForwards.Connector) async throws -> UUID {
        let id = UUID()
        let forwards = LoopbackForwards()
        try await forwards.start(url: url, hostID: hostID, callbackHost: callbackHost) { [weak self] socket, host, port, reply in
            try await connect(socket, host, port, reply)
            await self?.returned(id)
        }
        entries[id] = Entry(hostID: hostID, forwards: forwards, limit: close(id, after: Self.limit))
        return id
    }

    public func close(_ id: UUID) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.limit.cancel()
        entry.grace?.cancel()
        entry.forwards.stop()
    }

    /// Call when the host disconnects.
    public func closeAll(hostID: UUID) {
        for (id, entry) in entries where entry.hostID == hostID { close(id) }
    }

    private func returned(_ id: UUID) {
        guard let entry = entries[id] else { return }
        entry.grace?.cancel()
        entries[id]?.grace = close(id, after: Self.grace)
    }

    private func close(_ id: UUID, after delay: Duration) -> Task<Void, Never> {
        Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            self?.close(id)
        }
    }
}
#endif
