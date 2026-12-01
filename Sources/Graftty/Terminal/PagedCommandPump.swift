import Foundation
import GrafttyKit
import GrafttyProtocol

/// @spec PERF-1.31
/// Forwards a paged terminal's input and resizes to its zmx stream in order.
/// Resizes wait until the checkpoint is restored; the latest one is sent
/// before the next command once it is.
enum PagedCommandPump {
    enum Command: Sendable {
        case input(Data)
        case resize(PtyProcess.WindowSize)
        /// Wakes an idle pump after restoration so a held resize goes out.
        case restored
    }

    static func start(
        commands: AsyncStream<Command>,
        isRestored: @escaping @Sendable () -> Bool,
        send: @escaping @Sendable (Data) async throws -> Void,
        resize: @escaping @Sendable (PtyProcess.WindowSize) throws -> Void,
        failed: @escaping @MainActor (any Error) async -> Void
    ) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) {
            var pendingSize: PtyProcess.WindowSize?
            for await command in commands {
                guard !Task.isCancelled else { return }
                do {
                    let restored = isRestored()
                    if restored, let size = pendingSize {
                        try resize(size)
                        pendingSize = nil
                    }
                    switch command {
                    case .input(let data): try await send(data)
                    case .resize(let size):
                        if !restored { pendingSize = size }
                        else { try resize(size) }
                    case .restored:
                        break
                    }
                } catch {
                    await failed(error)
                    return
                }
            }
        }
    }
}

/// @spec PERF-1.33
/// Applies a paged terminal's events in order. Output is parsed through
/// `writeOutput`; checkpoints, grids and pages go to `handle` on main.
enum PagedEventPump {
    enum Outcome {
        case ended(Int32)
        /// The stream finished without an exit status.
        case interrupted
        case failed(any Error)
    }

    /// Nonisolated, so it runs on the cooperative pool even when called
    /// from the main actor.
    static func run(
        _ events: AsyncStream<PagedTerminalEvent>.Iterator,
        writeOutput: @escaping @Sendable (Data) async throws -> Void,
        handle: @escaping @MainActor (PagedTerminalEvent) async throws -> Void
    ) async -> Outcome {
        var events = events
        do {
            while let event = await events.next() {
                try Task.checkCancellation()
                switch event {
                case .output(let bytes): try await writeOutput(bytes)
                case .ended(let status): return .ended(status)
                default: try await handle(event)
                }
            }
            return .interrupted
        } catch {
            return .failed(error)
        }
    }
}
