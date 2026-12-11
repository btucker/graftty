import Foundation
import SwiftUI
import Testing
@testable import GrafttyMobileKit
import GrafttyProtocol

@Suite
struct LiveSessionReadinessTests {

    @Test("foreground readiness requires an active unlocked scene")
    func isActiveOnlyWhenForegroundedAndUnlocked() {
        // Foreground + unlocked: dial.
        #expect(LiveSessionReadiness.isActive(scene: .active, gateUnlocked: true))
        // Foreground + locked: don't open WSes behind the lock overlay (IOS-3.1).
        #expect(!LiveSessionReadiness.isActive(scene: .active, gateUnlocked: false))
        // Backgrounded: never.
        #expect(!LiveSessionReadiness.isActive(scene: .background, gateUnlocked: true))
        #expect(!LiveSessionReadiness.isActive(scene: .inactive, gateUnlocked: true))
    }

    @Test("transport suspension is scoped to the background phase")
    func suspendsTransportOnlyOnBackground() {
        #expect(!LiveSessionReadiness.shouldSuspendTransport(scene: .active))
        #expect(!LiveSessionReadiness.shouldSuspendTransport(scene: .inactive))
        #expect(LiveSessionReadiness.shouldSuspendTransport(scene: .background))
    }
}

#if canImport(UIKit)
@Suite("paired transport downgrade policy")
struct PairedTransportDowngradeTests {

    @Test("""
@spec IOS-4.28: When an authenticated connection to a paired Mac is \
unavailable, GrafttyMobile shall fail closed and shall not downgrade the \
terminal to the legacy unauthenticated `/ws` transport.
""")
    func productionPolicyFailsClosed() async {
        await #expect(throws: RemoteSessionTransportError.pairedConnectionUnavailable) {
            _ = try await SessionClient.dialTransport(sessionName: "s", role: .fullscreen, remoteHost: nil)
        }
        await #expect(throws: RemoteSessionTransportError.relayRequiresPairedConnection) {
            _ = try await SessionClient.dialTransport(sessionName: "relay-pane-1", role: .preview, remoteHost: nil)
        }
    }
}
#endif

@Suite
struct SessionRehydrationTests {

    @Test("""
@spec IOS-7.2: When the application foregrounds and the biometric gate is satisfied (either the ≥5 min path with re-prompt per `IOS-3.2` or the within-5-min fast path), the application shall fetch a fresh authenticated panes-state snapshot for each paired Mac whose panes were previously active and concurrently re-dial every preserved `SessionClient` and mounted `TerminalView` so foreground resume does not serialize terminal attach behind panes-state. Per `PERSIST-4.1` the application does not persist scrollback itself; whatever the zmx daemon still has is what the user sees.
""")
    func dialsWhenSessionStillListed() {
        let worktrees = [worktree(withSessions: ["alpha", "beta"])]
        let decision = SessionRehydration.decide(
            sessionName: "alpha",
            worktreesResult: .success(worktrees)
        )
        #expect(decision == .dial)
    }

    @Test("""
@spec IOS-7.3: When a previously active pane's session name is absent from the fresh authenticated panes-state snapshot (e.g., the worktree was stopped on the Mac while the iOS app was backgrounded), the application shall mark that pane as `sessionEnded` with a non-retryable banner and tear down any concurrent resume dial for it. The banner shall offer "Back to worktrees" as the only action.
""")
    func endsWhenSessionGoneFromList() {
        let worktrees = [worktree(withSessions: ["beta"])]
        let decision = SessionRehydration.decide(
            sessionName: "alpha",
            worktreesResult: .success(worktrees)
        )
        #expect(decision == .ended)
    }

    @MainActor
    @Test("Concurrent foreground resume starts terminal open before worktree verification completes and tears down when ended")
    func concurrentResumeStartsOpenBeforeVerificationCompletes() async {
        var events: [String] = []
        let (gateStream, gateCont) = AsyncStream<Result<[WorktreePanes], Error>>.makeStream()
        let runTask = Task { @MainActor in
            await SessionRehydration.verifyConcurrently(
                sessionName: "alpha",
                openTerminal: {
                    events.append("openTerminal")
                },
                fetchWorktrees: {
                    var iterator = gateStream.makeAsyncIterator()
                    return try (await iterator.next() ?? .success([])).get()
                },
                onEnded: {
                    events.append("ended")
                }
            )
        }
        for _ in 0..<50 {
            if events.contains("openTerminal") { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        // Terminal resume MUST start before worktreePanes finishes!
        #expect(events == ["openTerminal"])
        gateCont.yield(.success([worktree(withSessions: ["beta"])]))
        gateCont.finish()
        await runTask.value
        #expect(events == ["openTerminal", "ended"])
    }

    /// A transient panes-state transport blip on foreground shouldn't
    /// strand the user behind a non-retryable banner. Falling through
    /// to a terminal dial keeps connection-level failure handling in charge.
    @Test
    func dialsOnTransportFailureToAvoidStrandingUser() {
        let decision = SessionRehydration.decide(
            sessionName: "alpha",
            worktreesResult: .failure(URLError(.notConnectedToInternet))
        )
        #expect(decision == .dial)
    }

    private func worktree(withSessions sessions: [String]) -> WorktreePanes {
        let nodes = sessions.map {
            PaneLayoutNode.leaf(
                sessionName: $0,
                title: $0,
                attentionText: nil,
                isBusy: false,
                attentionSource: nil
            )
        }
        let layout = nodes.dropFirst().reduce(nodes.first) { accumulated, node in
            guard let accumulated else { return node }
            return .split(
                direction: .horizontal,
                ratio: 0.5,
                left: accumulated,
                right: node
            )
        }
        return WorktreePanes(
            path: "/repo",
            displayName: "repo",
            repoDisplayName: "repo",
            displayBranch: "main",
            state: .running,
            isMainCheckout: true,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: layout
        )
    }
}
