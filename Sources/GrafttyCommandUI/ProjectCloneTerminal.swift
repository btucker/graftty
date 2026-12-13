import Foundation
import GhosttyTerminal
import GrafttyProtocol

/// Ghostty delivers keyboard and resize callbacks off the UI actor. One RPC
/// at a time drains them in order and returns only the host PTY's output.
@MainActor
final class ProjectCloneTerminal {
    private enum InputError: LocalizedError {
        case overflow
        var errorDescription: String? { "The pasted text exceeds the terminal input buffer. Retry with a shorter entry." }
    }

    private final class Input: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        private var cols: UInt16 = 80
        private var rows: UInt16 = 24
        private var overflow = false
        private var resized = false
        private var sleeper: Task<Void, Error>?

        func write(_ data: Data) {
            lock.withLock {
                sleeper?.cancel()
                guard data.count <= 65536 - bytes.count else { overflow = true; return }
                bytes.append(data)
            }
        }

        func resize(_ viewport: InMemoryTerminalViewport) {
            lock.withLock {
                guard viewport.columns != cols || viewport.rows != rows else { return }
                cols = viewport.columns
                rows = viewport.rows
                resized = true
                sleeper?.cancel()
            }
        }

        // Check for input that arrived during the RPC and arm the idle
        // timer under the same lock so a keystroke cannot miss the wakeup.
        func waitWhileIdle(for interval: Duration) async {
            let timer = lock.withLock { () -> Task<Void, Error>? in
                guard !resized, !overflow, bytes.isEmpty else { return nil }
                let timer = Task { try await Task.sleep(for: interval) }
                sleeper = timer
                return timer
            }
            guard let timer else { return }
            await withTaskCancellationHandler {
                _ = await timer.result
            } onCancel: {
                timer.cancel()
            }
            lock.withLock { sleeper = nil }
        }

        func take() throws -> (Data, UInt16, UInt16) {
            try lock.withLock {
                if overflow { throw InputError.overflow }
                resized = false
                let data = bytes.prefix(8192)
                bytes.removeFirst(data.count)
                return (Data(data), cols, rows)
            }
        }
    }

    private let input = Input()
    let session: InMemoryTerminalSession
    let view = TerminalViewState(controller: .shared)

    private let pollInterval: Duration

    init(pollInterval: Duration = .milliseconds(75)) {
        self.pollInterval = pollInterval
        let input = self.input
        session = InMemoryTerminalSession(write: { input.write($0) }, resize: { input.resize($0) }, suppressesPixelOnlyResizes: true)
        view.configuration = .init(backend: .inMemory(session))
    }

    func run(id: UUID, send: ProjectHistoryCopy.Send) async throws -> WorktreeManagementResponse {
        while true {
            try Task.checkCancellation()
            let (bytes, cols, rows) = try input.take()
            let response = try await send(.terminal(id, input: bytes, cols: cols, rows: rows))
            guard case .projectSetup(.terminal(let output)) = response else {
                if case .error = response { return response }
                return .error(code: "clone-failed", message: "The host returned an unexpected terminal response.", forceAllowed: false, shortStatus: nil)
            }
            session.receive(output.bytes)
            if let status = output.exitStatus {
                guard status == 0 else {
                    return .error(code: "clone-failed", message: "Git clone exited with status \(status).", forceAllowed: false, shortStatus: nil)
                }
                try Task.checkCancellation()
                return try await send(.finish(id))
            }
            if output.bytes.isEmpty { await input.waitWhileIdle(for: pollInterval) }
        }
    }
}
