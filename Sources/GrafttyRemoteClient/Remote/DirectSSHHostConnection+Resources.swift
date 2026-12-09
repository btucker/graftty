import Foundation
import GrafttyProtocol

extension DirectSSHHostConnection {
    /// Read one authenticated sample without retaining a background subscription.
    public func resourceObservation(timeout: Duration = .seconds(15)) async throws -> HostResourceObservation? {
        guard timeout > .zero else { throw ConnectionError.timedOut }
        let opened: (client: PanesStateChannelClient, stream: AsyncStream<HostResourceObservation?>, continuation: AsyncStream<HostResourceObservation?>.Continuation)
        do {
            opened = try await openResourceProbe(compressed: true)
        } catch let error where Self.isPanesStateSubsystemRejection(error) {
            try Task.checkCancellation()
            opened = try await openResourceProbe(compressed: false)
        }
        defer { opened.client.close(); opened.continuation.finish() }
        return try await withThrowingTaskGroup(of: HostResourceObservation?.self) { group in
            group.addTask {
                for await observation in opened.stream { return observation }
                try Task.checkCancellation()
                throw ConnectionError.notConnected
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ConnectionError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func openResourceProbe(
        compressed: Bool
    ) async throws -> (client: PanesStateChannelClient, stream: AsyncStream<HostResourceObservation?>, continuation: AsyncStream<HostResourceObservation?>.Continuation) {
        let snapshots = AsyncStream<HostResourceObservation?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let client = try makePanesStateClient(
            onSnapshot: { _ in },
            onClosed: { _ in snapshots.continuation.finish() },
            originAware: true,
            compressed: compressed,
            requestReply: true,
            onSidebarSnapshot: { sidebar in
                let receivedAt = Date().timeIntervalSince1970
                snapshots.continuation.yield(sidebar?.hostResources.map {
                    HostResourceObservation(sample: $0, receivedAt: receivedAt)
                })
            }
        )
        do {
            try await client.open()
            return (client, snapshots.stream, snapshots.continuation)
        } catch {
            client.close()
            snapshots.continuation.finish()
            throw error
        }
    }

    private static func isPanesStateSubsystemRejection(_ error: any Error) -> Bool {
        switch error as? PanesStateChannelClient.ClientError {
        case .subsystemRejected: return true
        case .openFailed(let underlying): return isPanesStateSubsystemRejection(underlying)
        default: return false
        }
    }

}
