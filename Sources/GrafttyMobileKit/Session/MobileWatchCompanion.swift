#if os(iOS)
import Foundation
import GrafttyCommandUI
import GrafttyProtocol
import GrafttyRemoteClient
import GrafttyWatchKit
import UIKit
@preconcurrency import WatchConnectivity

/// WatchConnectivity wakes this relay independently of RootView's foreground
/// connection lifecycle. Only an explicitly enabled, paired watch can use it.
@MainActor
final class MobileWatchCompanion: NSObject, WCSessionDelegate {
    static let shared = MobileWatchCompanion(coordinator: .init(connectionsAllowedInitially: false))
    static var isSupported: Bool { WCSession.isSupported() }
    let coordinator: RemoteConnectionCoordinator
    private let defaults: UserDefaults
    private lazy var access = WatchConnectionAccess(watchEnabled: isEnabled) { [coordinator] allowed in
        coordinator.setConnectionsAllowed(allowed)
    }
    private var session: WCSession?
    private var accessGeneration = UUID()
    private weak var foregroundFeed: MultiHostFeed?
    private weak var projectIcons: ProjectIconCache?
    private weak var worktreeDrawings: WorktreeDrawingCache?
    private var cached = WatchAttentionSnapshot(isEnabled: false)
    private var cacheRevision: UInt64 = 0
    private var active: [UUID: WatchBackgroundOperation] = [:]
    private var answers: [String: (text: String, task: Task<WatchResponse, Never>)] = [:]
    private var completed: [String: String] = [:]
    private var completionOrder: [String] = []

    init(coordinator: RemoteConnectionCoordinator, defaults: UserDefaults = .standard) {
        self.coordinator = coordinator
        self.defaults = defaults
        super.init()
    }

    var isEnabled: Bool { defaults.bool(forKey: WatchCompanionSettings.enabledKey) }

    func setForegroundConnectionsAllowed(_ allowed: Bool, consumer: UUID) {
        access.setForegroundAllowed(allowed, consumer: consumer)
    }

    func install() {
        guard session == nil, WCSession.isSupported() else { return }
        if let bytes = defaults.data(forKey: WatchCompanionSettings.snapshotKey),
           let snapshot = try? JSONDecoder().decode(WatchAttentionSnapshot.self, from: bytes) { cached = snapshot }
        let session = WCSession.default
        session.delegate = self
        self.session = session
        session.activate()
    }

    func setEnabled(_ enabled: Bool) {
        accessGeneration = UUID()
        defaults.set(enabled, forKey: WatchCompanionSettings.enabledKey)
        access.setWatchEnabled(enabled)
        if !enabled {
            for id in cached.directGrants?.keys.compactMap(UUID.init(uuidString:)) ?? [] {
                Task { await coordinator.revokeWatchAccess(hostID: id) }
            }
            for operation in active.values { operation.finish() }
            answers.values.forEach { $0.task.cancel() }
            publish(.init(updatedAt: .now, isEnabled: false))
        } else {
            publish(.init(updatedAt: .now))
        }
    }

    /// No watch timer keeps a host awake.
    func update(from feed: MultiHostFeed) {
        guard isEnabled else { return }
        // Another window can still retain a host removed from the shared pins.
        let hosts = feed.hosts.filter { coordinator.isPaired($0) }
        record(WatchAttentionProjection.snapshot(from: feed.state, hosts: hosts, previous: cached,
                                                  icons: projectIcons, drawings: worktreeDrawings))
    }

    /// Icon loads can finish after a newer interactive refresh. Only enrich
    /// matching questions, and never invalidate a concurrent host read.
    func updateArtwork(from feed: MultiHostFeed, icons: ProjectIconCache, drawings: WorktreeDrawingCache) {
        foregroundFeed = feed
        projectIcons = icons
        worktreeDrawings = drawings
        guard isEnabled, !cached.cards.isEmpty, !feed.hosts.isEmpty else { return }
        let hosts = feed.hosts.filter { coordinator.isPaired($0) }
        let feedSnapshot = WatchAttentionProjection.snapshot(from: feed.state, hosts: hosts, previous: .init(),
                                                              icons: projectIcons, drawings: worktreeDrawings)
        let images = Dictionary(feedSnapshot.cards.compactMap { card in
            card.artwork.map { (card.questionID, $0) }
        }, uniquingKeysWith: { first, _ in first })
        var updated = cached
        for index in updated.cards.indices {
            if let art = images[updated.cards[index].questionID] { updated.cards[index].artwork = art }
        }
        guard updated != cached else { return }
        cached = updated
        if updated.needsPush(over: defaults.data(forKey: WatchCompanionSettings.snapshotKey)) {
            transfer(updated)
        }
    }

    /// Each pushed context wakes the watch app, so title-only changes stay on
    /// the phone (WATCH-1.10). Keeping them here still carries the latest titles
    /// into the next push, such as for a host that goes offline (WATCH-2.9).
    private func record(_ snapshot: WatchAttentionSnapshot) {
        if snapshot.needsPush(after: cached) { return publish(snapshot) }
        cacheRevision &+= 1
        cached = snapshot
    }

    private func publish(_ snapshot: WatchAttentionSnapshot) {
        cacheRevision &+= 1
        cached = snapshot
        transfer(snapshot)
    }

    private func transfer(_ snapshot: WatchAttentionSnapshot) {
        guard let bytes = try? snapshot.encodedForTransfer() else { return }
        defaults.set(bytes, forKey: WatchCompanionSettings.snapshotKey)
        guard let session, session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        do { try session.updateApplicationContext(["snapshot": bytes]) }
        catch { /* An interactive refresh can still retrieve the cached state. */ }
    }

    private func handle(_ request: WatchRequest) async -> WatchResponse {
        guard isEnabled else { return .snapshot(.init(updatedAt: .now, isEnabled: false)) }
        if case .answer(_, let card, let text) = request {
            let key = card.questionID
            let duplicate = WatchResponse.failure("A different answer was already submitted. Refresh the inbox.")
            if let accepted = completed[key] { return accepted == text ? .answered : duplicate }
            if let pending = answers[key] { return pending.text == text ? await pending.task.value : duplicate }
            let task = Task { await perform(request) }
            answers[key] = (text, task)
            let response = await task.value
            answers[key] = nil
            // Remember accepted answers even if the watch missed the acknowledgement.
            if response == .answered {
                completed[key] = text
                completionOrder.append(key)
                if completionOrder.count > 100 { completed[completionOrder.removeFirst()] = nil }
            }
            return response
        }
        return await perform(request)
    }

    private func perform(_ request: WatchRequest) async -> WatchResponse {
        guard let token = access.beginWatchRequest() else { return .failure("Apple Watch access was turned off.") }
        let operation = WatchBackgroundOperation { [access] in access.endWatchRequest(token) }
        active[token] = operation
        let task = Task { await execute(request, lease: token) }
        operation.cancel = { task.cancel() }
        operation.identifier = UIApplication.shared.beginBackgroundTask(withName: "Watch request") {
            // UIKit invokes expiration handlers on the main thread. End the
            // assertion here even if signaling cannot unwind immediately.
            MainActor.assumeIsolated { operation.finish() }
        }
        defer {
            operation.finish()
            active[token] = nil
        }
        return await task.value
    }

    private func execute(_ request: WatchRequest, lease: UUID) async -> WatchResponse {
        let revision = cacheRevision
        let store = HostStore()
        await store.loadIfNeeded()
        guard access.isActive(lease), !Task.isCancelled else { return .failure("This watch request expired or access was turned off.") }
        let hosts = store.hosts.filter { coordinator.isPaired($0) }
        do {
            switch request {
            case .terminal(let target):
                guard let host = hosts.first(where: { $0.id == target.hostID }) else { return .failure("This host is no longer paired.") }
                let rows = try await coordinator.worktreePanes(for: host, wake: .now)
                let request = try WatchAttentionProjection.terminalRequest(target, rows: rows, host: host)
                guard access.isActive(lease), !Task.isCancelled else { return .failure("This watch request expired or access was turned off.") }
                switch try await coordinator.sendWorktreeManagement(request, to: host) {
                case .terminalText(let text):
                    guard access.isActive(lease), !Task.isCancelled else { return .failure("This watch request expired.") }
                    return .terminal(.init(targetID: target.id, text: text))
                case .error(let code, let message, _, _):
                    return .failure(code == "malformed-request" ? "Update Graftty on the host to view its terminal on the watch." : message)
                default: return .failure("The host couldn't read this terminal.")
                }
            case .refresh:
                var state = MultiHostFeedState()
                state.setHosts(hosts.map { .init(id: $0.id, label: $0.label, deviceID: $0.remoteDeviceID, isWakeable: false) })
                // A read does not start a sleeping cloud host.
                await withTaskGroup(of: (UUID, [WorktreePanes]?).self) { group in
                    for host in hosts {
                        group.addTask { @MainActor in
                            guard !Task.isCancelled else { return (host.id, nil) }
                            return (host.id, try? await self.coordinator.worktreePanes(for: host, wake: .never))
                        }
                    }
                    for await (hostID, rows) in group {
                        if let rows {
                            // The interactive rows endpoint omits project initials and accents.
                            let projects = foregroundFeed?.state.snapshot(of: hostID)?.projects ?? []
                            state.apply(rows: rows, projects: projects, from: hostID)
                        }
                    }
                }
                guard access.isActive(lease), !Task.isCancelled else { return .failure("This watch request expired or access was turned off.") }
                let snapshot: WatchAttentionSnapshot
                if revision != cacheRevision { snapshot = cached }
                else {
                    snapshot = WatchAttentionProjection.snapshot(from: state, hosts: hosts, previous: cached,
                                                                  icons: projectIcons, drawings: worktreeDrawings)
                    // The reply already carries it; push only a real change.
                    record(snapshot)
                }
                // Bound interactive responses as well as application context.
                return .snapshot(try JSONDecoder().decode(WatchAttentionSnapshot.self, from: snapshot.encodedForTransfer()))
            case .answer(_, let card, let text):
                guard let host = hosts.first(where: { $0.id == card.hostID }) else { return .failure("This host is no longer paired. Open Graftty on iPhone.") }
                let rows = try await coordinator.worktreePanes(for: host, wake: .now)
                let answer = try WatchAttentionProjection.answer(card, text: text, rows: rows, host: host)
                guard access.isActive(lease), !Task.isCancelled else { return .failure("This watch request expired or access was turned off.") }
                let response = try await coordinator.sendWorktreeManagement(answer, to: host)
                if let failure = AttentionAnswer.failureMessage(for: response) { return .failure(failure) }
                return .answered
            }
        } catch { return .failure(error.localizedDescription) }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            guard activationState == .activated, session.activationState == .activated else { return }
            let snapshot = self.isEnabled ? self.cached : WatchAttentionSnapshot(updatedAt: .now, isEnabled: false)
            guard snapshot.needsPush(over: session.applicationContext["snapshot"] as? Data) else { return }
            self.publish(snapshot)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        Task { @MainActor in
            let response: WatchResponse
            if messageData.count <= WatchRequest.maximumBytes, let request = try? JSONDecoder().decode(WatchRequest.self, from: messageData) {
                response = await self.handle(request)
            } else { response = .failure("Couldn't read this watch request. Update both apps.") }
            if let bytes = try? JSONEncoder().encode(response) { replyHandler(bytes) }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}

@MainActor
private final class WatchBackgroundOperation {
    var identifier: UIBackgroundTaskIdentifier = .invalid
    var cancel: (() -> Void)?
    private var finished = false
    private let release: () -> Void

    init(release: @escaping () -> Void) { self.release = release }

    func finish() {
        guard !finished else { return }
        finished = true
        cancel?()
        cancel = nil
        release()
        if identifier != .invalid {
            UIApplication.shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
    }
}

extension MobileWatchCompanion {
    func removeDirectAccess(_ hostID: UUID) -> Bool {
        guard cached.directGrants?.removeValue(forKey: hostID.uuidString) != nil else { return false }
        cached.updatedAt = .now
        cached.cards.removeAll { $0.hostID == hostID }
        cached.terminals?.removeAll { $0.hostID == hostID }
        publish(cached)
        return true
    }

    func enroll(_ host: Host) async -> String {
        let generation = accessGeneration
        guard isEnabled, let session, session.activationState == .activated, session.isReachable else {
            return "Open Graftty on your paired Watch and try again."
        }
        guard let identity = coordinator.pairedPeerIdentity(for: host),
              case .watchAccess(let data) = try? await coordinator.sendWorktreeManagement(.watchAccess(hostID: host.id), to: host, wake: .never),
              var grant = try? JSONDecoder().decode(WatchGrant.self, from: data),
              grant.usable, grant.hostID == host.id else {
            return "Check the Mac’s pairing and Watch relay sign-in or HTTPS endpoint."
        }
        grant.label = host.label
        grant.enrolledAt = .now
        guard generation == accessGeneration, isEnabled, identity == coordinator.pairedPeerIdentity(for: host),
              session.isReachable, let bytes = try? JSONEncoder().encode(grant) else {
            await coordinator.revokeWatchAccess(hostID: host.id)
            return "Watch setup was interrupted."
        }
        // Publish the ID even if the interactive acknowledgement gets lost.
        cached.directGrants = (cached.directGrants ?? [:]).merging([host.id.uuidString: grant.id]) { _, new in new }
        cached.updatedAt = .now
        publish(cached)
        let saved: Bool? = await withCheckedContinuation { continuation in
            session.sendMessageData(bytes, replyHandler: { continuation.resume(returning: $0 == Data([1])) },
                                    errorHandler: { _ in continuation.resume(returning: nil) })
        }
        // A definite refusal is different from losing the acknowledgement.
        if saved == false, cached.directGrants?[host.id.uuidString] == grant.id {
            cached.directGrants?[host.id.uuidString] = nil
            cached.updatedAt = .now
            publish(cached)
            await coordinator.revokeWatchAccess(hostID: host.id)
        }
        guard saved == true, cached.directGrants?[host.id.uuidString] == grant.id else {
            return "Open Graftty on your paired Watch and try setup again."
        }
        return "Direct access to \(host.label) lasts until \(grant.expires.formatted()) or the Mac app restarts."
    }
}
#endif
