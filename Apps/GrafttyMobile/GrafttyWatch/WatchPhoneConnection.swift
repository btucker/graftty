import Foundation
import GrafttyWatchKit
import Observation
@preconcurrency import WatchConnectivity

@Observable @MainActor
final class WatchPhoneConnection: NSObject, WCSessionDelegate {
    let inbox: WatchInboxModel
    private var session: WCSession?
    private(set) var isReachable = false
    private var activationFinished = false
    @ObservationIgnored private var lastContext: Data?
    @ObservationIgnored private var backgroundWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]

    override init() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--watch-preview") {
            inbox = WatchInboxModel(snapshot: .preview)
            super.init()
            isReachable = true
            return
        }
        #endif
        let snapshot = UserDefaults.standard.data(forKey: WatchCompanionSettings.snapshotKey)
            .flatMap { try? JSONDecoder().decode(WatchAttentionSnapshot.self, from: $0) }
        inbox = WatchInboxModel(snapshot: snapshot ?? .init())
        super.init()
    }

    func activate() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--watch-preview") { return }
        #endif
        guard session == nil, WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        self.session = session
        activationFinished = false
        session.activate()
    }

    func refresh() async { await inbox.refresh(using: send) }

    /// Keep the background task alive until WatchConnectivity has delivered its
    /// pending context. Background reception never asks the phone to dial a host.
    func receiveBackgroundUpdate() async {
        activate()
        guard let session else { return }
        if !activationFinished || session.hasContentPending {
            // Register before rechecking pending content, so a delivery between
            // the initial check and observation cannot strand a background task.
            let id = UUID()
            let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            backgroundWaiters[id] = signal
            let observation = session.observe(\.hasContentPending, options: [.initial, .new]) { _, _ in
                signal.yield()
            }
            let timeout = Task {
                try await Task.sleep(for: .seconds(15))
                signal.finish()
            }
            defer {
                observation.invalidate()
                backgroundWaiters[id] = nil
                timeout.cancel()
            }
            for await _ in events {
                guard activationFinished else { continue }
                guard session.activationState == .activated else { return }
                if !session.hasContentPending { break }
            }
        }
        guard !Task.isCancelled, session.activationState == .activated, !session.hasContentPending else { return }
        receiveContext(session.receivedApplicationContext["snapshot"] as? Data)
    }

    func answer(_ card: WatchAttentionCard, text: String) async {
        await inbox.answer(card, text: text, using: send)
    }

    // Activation, the delegate and background completion may all deliver the same bytes.
    private func receiveContext(_ bytes: Data?) {
        guard let bytes, bytes != lastContext,
              let snapshot = try? JSONDecoder().decode(WatchAttentionSnapshot.self, from: bytes) else { return }
        lastContext = bytes
        receive(snapshot)
    }

    private func receive(_ snapshot: WatchAttentionSnapshot) {
        guard inbox.receive(snapshot) else { return }
        if let bytes = try? inbox.snapshot.encodedForTransfer() {
            UserDefaults.standard.set(bytes, forKey: WatchCompanionSettings.snapshotKey)
        }
    }

    func send(_ request: WatchRequest) async throws -> WatchResponse {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--watch-preview") {
            if case .answer = request { return .answered }
            if case .terminal(let target) = request {
                return .terminal(.init(targetID: target.id, text: Self.previewTerminalOutput))
            }
            return .snapshot(.preview)
        }
        #endif
        guard let session, session.activationState == .activated else {
            throw WCError(.sessionNotActivated)
        }
        let bytes = try request.encodedForTransfer()
        let response: WatchResponse = try await withCheckedThrowingContinuation { continuation in
            session.sendMessageData(bytes, replyHandler: { bytes in
                do { continuation.resume(returning: try JSONDecoder().decode(WatchResponse.self, from: bytes)) }
                catch { continuation.resume(throwing: error) }
            }, errorHandler: { error in continuation.resume(throwing: error) })
        }
        if case .snapshot(let snapshot) = response { receive(snapshot) }
        return response
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let bytes = activationState == .activated ? session.receivedApplicationContext["snapshot"] as? Data : nil
        Task { @MainActor in
            self.activationFinished = true
            self.isReachable = activationState == .activated && session.isReachable
            for waiter in self.backgroundWaiters.values { waiter.yield() }
            self.receiveContext(bytes)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.isReachable = session.activationState == .activated && session.isReachable
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let bytes = applicationContext["snapshot"] as? Data
        Task { @MainActor in self.receiveContext(bytes) }
    }
}

#if DEBUG
extension WatchPhoneConnection {
    nonisolated static let previewTerminal = WatchTerminalTarget(hostID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        worktreeID: "/preview/watch", paneID: "preview", project: "Graftty", worktree: "watch", host: "MacBook Pro", title: "Codex")
    nonisolated static let previewTerminalOutput = """
    graftty/watch  main → watchOS
    $ scripts/swiftpm test
    Building for debugging...
    Build complete! (2.18s)

    ✓ Worktree routing
    ✓ Watch reply delivery
    ✓ Terminal read-only access
    ✓ Unicode output bounds

    Test run passed.

    ──────────────────────────────
    Codex · Apple Watch companion

    The terminal viewer is ready.
    It reads output through your
    paired iPhone without resizing
    the Mac's terminal.

    Waiting for your answer:
    Merge now or wait for CI?

    ›
    """
}

private extension WatchAttentionSnapshot {
    static var preview: Self {
        .init(cards: [
            .init(hostID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                  worktreeID: "/preview/watch", project: "Graftty", worktree: "watch",
                  host: "MacBook Pro", title: "Apple Watch companion", question: "Merge now or wait for CI?",
                  context: "The watch companion is ready. Unit tests passed; the device checks are still running.",
                  options: [.init(label: "Wait for CI", cost: "About 5 minutes", suggested: true),
                            .init(label: "Merge now", cost: "Device checks pending")],
                  target: .init(paneID: "preview", occurrence: Data("preview".utf8)), timestamp: .now),
            .init(hostID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                  worktreeID: "/preview/docs", project: "Graftty", worktree: "docs",
                  host: "MacBook Pro", title: "Release notes", question: "Include the terminal experiment?",
                  context: "The notes currently cover questions and replies.", options: [],
                  target: .init(paneID: "docs", occurrence: Data("docs".utf8)), timestamp: .now)
        ], updatedAt: .now, terminals: [WatchPhoneConnection.previewTerminal])
    }
}
#endif
