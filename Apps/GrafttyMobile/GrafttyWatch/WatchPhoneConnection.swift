import Foundation
import GrafttyWatchKit
import Observation
import Security
@preconcurrency import WatchConnectivity

@Observable @MainActor
final class WatchPhoneConnection: NSObject, WCSessionDelegate {
    let inbox: WatchInboxModel
    private let router = WatchRouter(grants: [])
    private var phonePolicy = WatchGrantStore.policy
    private var session: WCSession?
    private var enrolled = false
    var hasDirectAccess: Bool { enrolled && (activationFinished || !WCSession.isSupported()) }
    private(set) var isReachable = false
    var prefersDirect: Bool { hasDirectAccess && !isReachable }
    private var activationFinished = false
    @ObservationIgnored private var lastContext: Data?
    @ObservationIgnored private var backgroundWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]

    override init() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--watch-preview") {
            inbox = WatchInboxModel(snapshot: .preview)
            super.init()
            isReachable = true
            if ProcessInfo.processInfo.arguments.contains("--watch-preview-sent"),
               let first = inbox.snapshot.cards.first, let choice = first.options.first {
                Task { await self.answer(first, text: choice.label) }
            }
            return
        }
        #endif
        let snapshot = UserDefaults.standard.data(forKey: WatchCompanionSettings.snapshotKey)
            .flatMap { try? JSONDecoder().decode(WatchAttentionSnapshot.self, from: $0) }
        inbox = WatchInboxModel(snapshot: snapshot ?? .init())
        super.init()
        restoreDirectAccess()
    }

    private func restoreDirectAccess() {
        guard inbox.snapshot.isEnabled, let phonePolicy, phonePolicy.isEnabled,
              router.grants.isEmpty else { return }
        router.replace(WatchGrantStore.load())
        router.reconcile(phonePolicy)
        enrolled = !router.grants.isEmpty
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
        guard snapshot.updatedAt >= (phonePolicy?.updatedAt ?? .distantPast) else { return }
        let update = snapshot.applyingPolicy(after: phonePolicy, to: inbox.snapshot)
        var policy = WatchAttentionSnapshot(updatedAt: snapshot.updatedAt, isEnabled: snapshot.isEnabled)
        policy.directGrants = snapshot.directGrants
        if policy.directGrants != phonePolicy?.directGrants || policy.isEnabled != phonePolicy?.isEnabled {
            WatchGrantStore.policy = policy
        }
        phonePolicy = policy
        let previous = router.grants
        router.reconcile(policy)
        if previous != router.grants {
            _ = WatchGrantStore.save(router.grants)
            enrolled = !router.grants.isEmpty
        }
        cache(update)
    }

    private func cache(_ snapshot: WatchAttentionSnapshot) {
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
        if !hasDirectAccess, phonePolicy?.directGrants?.isEmpty == false { restoreDirectAccess() }
        let result = try await router.send(request, previous: inbox.snapshot,
                                           reachable: session?.isReachable == true, phone: sendPhone)
        if case .snapshot(let snapshot) = result, snapshot != inbox.snapshot { cache(snapshot) }
        return result
    }

    private func sendPhone(_ request: WatchRequest) async throws -> WatchResponse {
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
        if case .snapshot(let snapshot) = response {
            receive(snapshot)
            return .snapshot(inbox.snapshot)
        }
        return response
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data,
                             replyHandler: @escaping (Data) -> Void) {
        Task { @MainActor in
            guard self.inbox.snapshot.isEnabled,
                  let grant = try? JSONDecoder().decode(WatchGrant.self, from: messageData), grant.usable,
                  (self.phonePolicy?.updatedAt ?? .distantPast) < grant.enrolledAt ||
                    self.phonePolicy?.directGrants?[grant.hostID.uuidString] == grant.id else {
                replyHandler(Data([0]))
                return
            }
            let grants = self.router.grants.filter { $0.hostID != grant.hostID && $0.usable } + [grant]
            guard WatchGrantStore.save(grants) else { replyHandler(Data([0])); return }
            // The interactive message can precede the first application context.
            if (self.phonePolicy?.updatedAt ?? .distantPast) < grant.enrolledAt {
                var policy = self.phonePolicy ?? WatchAttentionSnapshot()
                policy.updatedAt = grant.enrolledAt
                policy.directGrants = (policy.directGrants ?? [:]).merging([grant.hostID.uuidString: grant.id]) { _, new in new }
                WatchGrantStore.policy = policy
                self.phonePolicy = policy
            }
            self.router.replace(grants)
            self.enrolled = true
            replyHandler(Data([1]))
        }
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
        let terminal = WatchPhoneConnection.previewTerminal
        let now = Date.now
        var notice = WatchAttentionCard(hostID: terminal.hostID, worktreeID: "/preview/build",
            project: "Graftty", worktree: "build", host: terminal.host, title: "Build",
            question: "Simulator checks passed.", context: nil, options: [], target: nil, timestamp: now.addingTimeInterval(-600))
        notice.isNotice = true
        var watch = WatchAttentionCard(hostID: terminal.hostID, worktreeID: "/preview/watch",
            project: "Graftty", worktree: "watch", host: terminal.host, title: "Apple Watch companion",
            question: "Merge now or wait for CI?", context: "Unit tests passed. Device checks are still running.",
            options: [.init(label: "Wait for CI", cost: "About 5 minutes", suggested: true),
                      .init(label: "Merge now", cost: "Device checks pending")],
            target: .init(paneID: "preview", occurrence: Data("preview".utf8)), timestamp: now.addingTimeInterval(-120))
        watch.terminal = terminal
        let icon = ProcessInfo.processInfo.environment["WATCH_PREVIEW_ICON"].flatMap { Data(base64Encoded: $0) }
        watch.artwork = .init(glyph: "⌚", primary: 0x42CBBC, accent: 0x4099DF, png: icon, projectColor: 0x64DCCA)
        var docs = WatchAttentionCard(hostID: terminal.hostID, worktreeID: "/preview/docs",
            project: "Graftty", worktree: "release-notes", host: terminal.host, title: "Release notes",
            question: "What goes in the changelog?", context: "The draft covers questions and replies.", options: [],
            target: .init(paneID: "docs", occurrence: Data("docs".utf8)), timestamp: now.addingTimeInterval(-300))
        docs.artwork = .init(glyph: "📝", primary: 0xF1973A, accent: 0xE66545, projectColor: 0x64DCCA)
        var site = WatchAttentionCard(hostID: terminal.hostID, worktreeID: "/preview/site",
            project: "Harbor", worktree: "homepage", host: terminal.host, title: "Website",
            question: "Publish the new homepage?", context: nil, options: [.init(label: "Publish")],
            target: .init(paneID: "site", occurrence: Data("site".utf8)), timestamp: now.addingTimeInterval(-710))
        site.artwork = .init(glyph: "⛵", primary: 0x6381FF, accent: 0x6B47E3, projectColor: 0x9E9EFF)
        var older = docs
        older.worktreeID = "/preview/guides"
        older.worktree = "guides"
        older.timestamp = now.addingTimeInterval(-32000)
        older.question = "Which examples should we keep?"
        let prompt = WatchAttentionCard(hostID: terminal.hostID, worktreeID: "/preview/deploy",
            project: "Harbor", worktree: "deploy", host: terminal.host, title: "Deployment",
            question: "Allow this command?", context: nil, options: [], target: nil, timestamp: now.addingTimeInterval(-900))
        let sections = ProcessInfo.processInfo.arguments.contains("--watch-preview-sections")
        return .init(cards: (sections ? [] : [watch, docs, site]) + [notice, prompt, older],
                     updatedAt: now, terminals: [terminal])
    }
}
#endif

private enum WatchGrantStore {
    // Remember withdrawals separately from direct inbox timestamps, even
    // when the Watch is locked and Keychain items are unavailable.
    static var policy: WatchAttentionSnapshot? {
        get {
            UserDefaults.standard.data(forKey: "watchDirectPolicy").flatMap {
                try? JSONDecoder().decode(WatchAttentionSnapshot.self, from: $0)
            }
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "watchDirectPolicy")
        }
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.quotably.graftty.watch.direct",
         kSecAttrAccount as String: "grants"]
    }

    static func load() -> [WatchGrant] {
        var read = query
        read[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(read as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return [] }
        return (try? JSONDecoder().decode([WatchGrant].self, from: data)) ?? []
    }

    static func save(_ grants: [WatchGrant]) -> Bool {
        if grants.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        guard let bytes = try? JSONEncoder().encode(grants) else { return false }
        let attributes: [String: Any] = [kSecValueData as String: bytes,
                                        kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        return SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }
}
