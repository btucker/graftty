import Foundation
import GrafttyProtocol
import GrafttyRemoteClient
import Testing
@testable import Graftty

@Suite("RemoteMacPaneEnvironment")
struct RemoteMacPaneEnvironmentTests {
    @Test("builder opens panes-state and pane-control")
    func builderOpensPanesAndControl() async throws {
        let panesDriver = RecordingPanesStateDriver()
        let controlDriver = RecordingPaneControlDriver()
        let remoteHost = PaneEnvironmentHost(
            panesDriver: panesDriver,
            controlDriver: controlDriver
        )

        let environment = await RemoteMacPaneEnvironment.build(remoteHost: remoteHost)

        #expect(environment.worktreePanesStore != nil)
        #expect(environment.paneControlClient != nil)
        #expect(panesDriver.openCount == 1)
        #expect(controlDriver.openCount == 1)
    }

    @Test("builder returns empty when panes-state fails to open")
    func builderReturnsEmptyWhenPanesStateFails() async throws {
        let remoteHost = PaneEnvironmentHost(
            panesDriver: ThrowingPanesStateDriver(),
            controlDriver: RecordingPaneControlDriver()
        )

        let environment = await RemoteMacPaneEnvironment.build(remoteHost: remoteHost)

        #expect(environment.isEmpty)
    }

    @Test("builder closes panes-state when pane-control fails after subscribe")
    func builderClosesPanesStateWhenPaneControlFails() async throws {
        let opened = OneShotSignal()
        let panesDriver = RecordingPanesStateDriver(onOpen: { await opened.signal() })
        let remoteHost = PaneEnvironmentHost(
            panesDriver: panesDriver,
            controlDriver: ThrowingPaneControlDriver(waitBeforeThrowing: opened)
        )

        let environment = await RemoteMacPaneEnvironment.build(remoteHost: remoteHost)

        #expect(environment.isEmpty)
        #expect(panesDriver.openCount == 1)
        #expect(panesDriver.closeCount == 1)
    }

    @Test("@spec REMOTE-36.18: When a Mac connects to a remote host, RemoteMacPaneEnvironment.build shall open PanesStateSubscription and PaneControlClient concurrently and clean up any opened channel if its sibling fails.", .timeLimit(.minutes(1)))
    func builderOpensPanesAndControlConcurrently() async throws {
        let barrier = TwoPartyBarrier()
        let panesDriver = BarrierPanesStateDriver(barrier: barrier)
        let controlDriver = BarrierPaneControlDriver(barrier: barrier)
        let remoteHost = PaneEnvironmentHost(
            panesDriver: panesDriver,
            controlDriver: controlDriver
        )

        let environment = await RemoteMacPaneEnvironment.build(remoteHost: remoteHost)

        #expect(environment.worktreePanesStore != nil)
        #expect(environment.paneControlClient != nil)
        #expect(panesDriver.openCount == 1)
        #expect(controlDriver.openCount == 1)

        // Verify reverse partial-failure cleanup: panes-state fails after pane-control opens.
        let controlOpened = OneShotSignal()
        let closingControl = RecordingPaneControlDriver(onOpen: { await controlOpened.signal() })
        let reverseHost = PaneEnvironmentHost(
            panesDriver: DelayedThrowingPanesStateDriver(waitBeforeThrowing: controlOpened),
            controlDriver: closingControl
        )
        let failed = await RemoteMacPaneEnvironment.build(remoteHost: reverseHost)
        #expect(failed.isEmpty)
        #expect(closingControl.openCount == 1)
        #expect(closingControl.closeCount == 1)
    }
}

private actor PaneEnvironmentHost: RemoteHostLinkFake {
    var state: RemoteHostConnectionState { .connected }
    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {}
    private let panesDriver: any PanesStateSubscriptionDriver
    private let controlDriver: any PaneControlChannelDriver

    init(
        panesDriver: any PanesStateSubscriptionDriver,
        controlDriver: any PaneControlChannelDriver
    ) {
        self.panesDriver = panesDriver
        self.controlDriver = controlDriver
    }

    func makePanesStateDriver(originAware _: Bool) -> any PanesStateSubscriptionDriver {
        panesDriver
    }

    func makePaneControlDriver() async throws -> any PaneControlChannelDriver {
        controlDriver
    }

    func openTerminalClient(sessionName: String, preferPaged: Bool) throws -> any WebSocketClient & Sendable {
        throw RemoteHostLinkChannelUnavailable()
    }

    func close() {}
}

private final class RecordingPanesStateDriver: PanesStateSubscriptionDriver, @unchecked Sendable {
    private let onOpen: (@Sendable () async -> Void)?

    init(onOpen: (@Sendable () async -> Void)? = nil) {
        self.onOpen = onOpen
    }

    func setCallbacks(
        onSnapshot _: @escaping PanesStateChannelClient.OnSnapshot,
        onClosed _: @escaping PanesStateChannelClient.OnClosed
    ) {}

    private let lock = NSLock()
    private var _openCount = 0

    var openCount: Int {
        lock.withLock { _openCount }
    }
    private var _closeCount = 0

    var closeCount: Int {
        lock.withLock { _closeCount }
    }

    func open() async throws {
        lock.withLock { _openCount += 1 }
        await onOpen?()
    }

    func close() {
        lock.withLock { _closeCount += 1 }
    }
}

private final class RecordingPaneControlDriver: PaneControlChannelDriver, @unchecked Sendable {
    private let onOpen: (@Sendable () async -> Void)?

    init(onOpen: (@Sendable () async -> Void)? = nil) {
        self.onOpen = onOpen
    }

    private let lock = NSLock()
    private var _openCount = 0
    private var _closeCount = 0

    var openCount: Int {
        lock.withLock { _openCount }
    }

    var closeCount: Int {
        lock.withLock { _closeCount }
    }

    func open() async throws {
        lock.withLock { _openCount += 1 }
        await onOpen?()
    }

    func close() {
        lock.withLock { _closeCount += 1 }
    }

    func send(_ request: PaneControlRequest) async throws -> PaneControlResponse {
        .ok
    }
}

private actor OneShotSignal {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signaled = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor TwoPartyBarrier {
    private var arrived = 0
    private var failed = false
    private var waiters: [CheckedContinuation<Void, Error>] = []

    func arrive() async throws {
        arrived += 1
        if arrived >= 2 {
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
            return
        }
        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(2))
            self.failPending()
        }
        defer { timeoutTask.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if arrived >= 2 {
                    continuation.resume()
                } else if failed || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(continuation)
                }
            }
        } onCancel: {
            Task { await self.failPending() }
        }
    }

    private func failPending() {
        guard arrived < 2 else { return }
        failed = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume(throwing: CancellationError()) }
    }
}

private final class BarrierPanesStateDriver: PanesStateSubscriptionDriver, @unchecked Sendable {
    private let barrier: TwoPartyBarrier
    private let lock = NSLock()
    private var _openCount = 0
    var openCount: Int { lock.withLock { _openCount } }

    init(barrier: TwoPartyBarrier) { self.barrier = barrier }
    func setCallbacks(
        onSnapshot _: @escaping PanesStateChannelClient.OnSnapshot,
        onClosed _: @escaping PanesStateChannelClient.OnClosed
    ) {}
    func open() async throws {
        lock.withLock { _openCount += 1 }
        try await barrier.arrive()
    }
    func close() {}
}

private final class BarrierPaneControlDriver: PaneControlChannelDriver, @unchecked Sendable {
    private let barrier: TwoPartyBarrier
    private let lock = NSLock()
    private var _openCount = 0
    var openCount: Int { lock.withLock { _openCount } }

    init(barrier: TwoPartyBarrier) { self.barrier = barrier }
    func open() async throws {
        lock.withLock { _openCount += 1 }
        try await barrier.arrive()
    }
    func close() {}
    func send(_ request: PaneControlRequest) async throws -> PaneControlResponse { .ok }
}

private struct DelayedThrowingPanesStateDriver: PanesStateSubscriptionDriver {
    var waitBeforeThrowing: OneShotSignal?

    func setCallbacks(
        onSnapshot _: @escaping PanesStateChannelClient.OnSnapshot,
        onClosed _: @escaping PanesStateChannelClient.OnClosed
    ) {}
    func open() async throws {
        await waitBeforeThrowing?.wait()
        throw NSError(domain: "RemoteMacPaneEnvironmentTests", code: 3)
    }
    func close() {}
}

private struct ThrowingPanesStateDriver: PanesStateSubscriptionDriver {
    func setCallbacks(
        onSnapshot _: @escaping PanesStateChannelClient.OnSnapshot,
        onClosed _: @escaping PanesStateChannelClient.OnClosed
    ) {}

    func open() async throws {
        throw NSError(domain: "RemoteMacPaneEnvironmentTests", code: 1)
    }

    func close() {}
}

private struct ThrowingPaneControlDriver: PaneControlChannelDriver {
    var waitBeforeThrowing: OneShotSignal?

    func open() async throws {
        await waitBeforeThrowing?.wait()
        throw NSError(domain: "RemoteMacPaneEnvironmentTests", code: 2)
    }

    func close() {}

    func send(_ request: PaneControlRequest) async throws -> PaneControlResponse {
        .error(code: "unopened", message: "test driver")
    }
}
