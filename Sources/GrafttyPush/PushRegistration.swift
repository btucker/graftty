import Foundation

@MainActor
public final class PushRegistration {
    public struct Token: Equatable, Sendable {
        public let hex: String

        fileprivate init(data: Data) {
            hex = data.map { String(format: "%02x", $0) }.joined()
        }
    }

    private let requestToken: () -> Void
    private let stopRegistration: () -> Void
    private let updateRelay: (Token?) async throws -> Void
    private let onError: (Error) -> Void
    private let queue = PushSerialQueue()
    private var active = false
    private var lastUploaded: Token??
    private var generation = 0

    public init(requestToken: @escaping () -> Void, stopRegistration: @escaping () -> Void,
                updateRelay: @escaping (Token?) async throws -> Void, onError: @escaping (Error) -> Void = { _ in }) {
        self.requestToken = requestToken
        self.stopRegistration = stopRegistration
        self.updateRelay = updateRelay
        self.onError = onError
    }

    public func updateAuthorization(allowed: Bool, enrolled: Bool) async {
        if active != (allowed && enrolled) {
            active = allowed && enrolled
            generation += 1
            lastUploaded = nil
            if !active { stopRegistration() }
        }
        if active {
            requestToken()
        } else if enrolled {
            await synchronize(nil)
        }
    }

    public func receiveToken(_ data: Data) async {
        guard active, !data.isEmpty else { return }
        await synchronize(Token(data: data))
    }

    private func synchronize(_ token: Token?) async {
        let revision = generation
        do {
            try await queue.perform {
                guard self.generation == revision, self.lastUploaded != .some(token) else { return }
                try await self.updateRelay(token)
                if self.generation == revision { self.lastUploaded = .some(token) }
            }
        } catch {
            if generation == revision { onError(error) }
        }
    }
}
