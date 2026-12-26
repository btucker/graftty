import Foundation
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import NIOSSH
import Testing
@testable import Graftty

@Suite("@spec PERF-1.99: While remote terminal input is arriving, the Mac host shall hold one latency-critical user-initiated activity that allows idle system sleep and release it after five seconds without input.")
struct RemoteTerminalActivityTests {
    @Test func teardownEndsActivityWithoutWaitingForTheTimer() {
        var ended = 0
        var check: (() -> Void)?
        var activity: RemoteTerminalActivity? = RemoteTerminalActivity(
            begin: { _ in NSObject() },
            end: { _ in ended += 1 },
            schedule: { _, action in check = action }
        )
        activity?.recordInput()
        activity = nil
        #expect(ended == 1)
        check?()
        #expect(ended == 1)
    }

    @Test func renewedInputExtendsOneActivity() {
        var now = ContinuousClock.now
        var options: [ProcessInfo.ActivityOptions] = []
        var ended = 0
        var deadlines: [Duration] = []
        var check: (() -> Void)?
        let activity = RemoteTerminalActivity(
            now: { now },
            begin: { options.append($0); return NSObject() },
            end: { _ in ended += 1 },
            schedule: { delay, action in deadlines.append(delay); check = action }
        )

        activity.recordInput()
        now += .seconds(4)
        activity.recordInput()
        #expect(options == [[.userInitiatedAllowingIdleSystemSleep, .latencyCritical]])
        #expect(options.first?.contains(.idleSystemSleepDisabled) == false)
        #expect(options.first?.contains(.idleDisplaySleepDisabled) == false)
        #expect(deadlines == [.seconds(5)])
        now += .seconds(1)
        check?()
        #expect(ended == 0)
        #expect(deadlines == [.seconds(5), .seconds(4)])
        now += .seconds(4)
        check?()
        #expect(ended == 1)
        activity.recordInput()
        #expect(options.count == 2)
    }
}

@Suite("@spec PERF-1.103: While one or more remote terminal sessions are attached on a Mac host, the host shall hold one user-initiated activity allowing idle system sleep to prevent App Nap and timer coalescing across local and relayed terminals, trigger the latency-critical burst on attach and interactive traffic before PTY dispatch, and release the attachment activity when the last remote terminal detaches.")
struct RemoteTerminalAttachmentActivityTests {
    @Test func attachmentHoldsSingleAppNapSuppressionAcrossRegistryAndSSHSessions() {
        var started: [(NSObject, ProcessInfo.ActivityOptions)] = []
        var ended: [NSObject] = []
        let activity = RemoteTerminalActivity(
            begin: { option in
                let token = NSObject()
                started.append((token, option))
                return token
            },
            end: { token in
                if let object = token as? NSObject { ended.append(object) }
            },
            schedule: { _, _ in }
        )

        activity.syncRegistryAttachments { true }
        #expect(started.count == 1)
        #expect(started[0].1 == .userInitiatedAllowingIdleSystemSleep)
        #expect(!started[0].1.contains(.latencyCritical))
        #expect(!started[0].1.contains(.idleSystemSleepDisabled))
        #expect(!started[0].1.contains(.idleDisplaySleepDisabled))

        // Additional SSH/relayed attachments share the same attachment activity token.
        activity.record(.attached)
        activity.record(.attached)
        #expect(started.count == 1)

        // Dropping registry attachments keeps the activity alive while SSH/relayed sessions remain.
        activity.syncRegistryAttachments { false }
        #expect(ended.isEmpty)

        activity.record(.detached)
        #expect(ended.isEmpty)

        // Last detach releases the attachment activity immediately.
        activity.record(.detached)
        #expect(ended.count == 1)
        #expect(ended[0] === started[0].0)

        // Extra detach is a safe no-op.
        activity.record(.detached)
        #expect(ended.count == 1)
    }

    @Test func burstExpiryPreservesAttachmentActivityUntilLastDetach() {
        var now = ContinuousClock.now
        var started: [(NSObject, ProcessInfo.ActivityOptions)] = []
        var ended: [NSObject] = []
        var check: (() -> Void)?
        let activity = RemoteTerminalActivity(
            now: { now },
            begin: { option in
                let token = NSObject()
                started.append((token, option))
                return token
            },
            end: { token in
                if let object = token as? NSObject { ended.append(object) }
            },
            schedule: { _, action in check = action }
        )

        activity.record(.attached)
        activity.record(.interactive)
        #expect(started.count == 2)
        #expect(started[0].1 == .userInitiatedAllowingIdleSystemSleep)
        #expect(started[1].1 == [.userInitiatedAllowingIdleSystemSleep, .latencyCritical])

        now += .seconds(5)
        check?()
        // Only the latency-critical burst token expires; App Nap stays suppressed while attached.
        #expect(ended.count == 1)
        #expect(ended[0] === started[1].0)

        activity.record(.detached)
        #expect(ended.count == 2)
        #expect(ended[1] === started[0].0)
    }

    @Test func teardownReleasesBothAttachmentAndBurstTokens() {
        var ended = 0
        var activity: RemoteTerminalActivity? = RemoteTerminalActivity(
            begin: { _ in NSObject() },
            end: { _ in ended += 1 },
            schedule: { _, _ in }
        )
        activity?.record(.attached)
        activity?.record(.interactive)
        activity = nil
        #expect(ended == 2)
    }

    @Test func terminalSessionHandlerEmitsActivityOnAttachInputResizeAndDetachWithoutPassiveWakeups() async throws {
        let recorded = NIOLockedValueBox<[TerminalSessionActivity]>([])
        let gate = AsyncGate()
        let stream = ActivityTestPagedStream()
        let handler = TerminalSessionHandler(
            streamFactory: { _, _ in throw CancellationError() },
            pagedFactory: { _, _ in
                await gate.wait()
                return stream
            },
            ownershipStore: SessionDisplayOwnershipStore(),
            ownershipBroadcaster: DisplayOwnershipBroadcaster(),
            deviceID: RemoteDeviceID(value: "viewer-mac"),
            singleRTTAttach: true,
            onTerminalActivity: { event in
                recorded.withLockedValue { $0.append(event) }
            }
        )
        let channel = NIOAsyncTestingChannel()
        try await channel.pipeline.addHandler(handler)
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 0)).get()

        let attach = try TerminalAttachRequest(
            sessionName: "remote-pane",
            cols: 80,
            rows: 24,
            hello: TerminalAttachHello(
                clientID: DisplayClientID("viewer-1"),
                kind: .mac,
                role: .interactive,
                visible: true,
                cols: 80,
                rows: 24
            )
        ).encoded()
        let framedAttach = try #require(StdErrControlFraming.encode(attach))
        try await channel.writeInbound(SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: framedAttach))))

        // Interactive burst fires immediately on attach request BEFORE pagedFactory resolves.
        #expect(recorded.withLockedValue { $0 } == [.interactive])

        await gate.release()
        let deadline = ContinuousClock.now + .seconds(3)
        while !recorded.withLockedValue({ $0.contains(.attached) }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(recorded.withLockedValue { $0 } == [.interactive, .attached])

        // Passive credit ACK and pause must NOT trigger interactive latency-critical bursts.
        let countBeforePassive = recorded.withLockedValue { $0.count }
        let ackPayload = try #require(StdErrControlFraming.encode(TerminalOutputCredit.encodeConsumed(1024)))
        try await channel.writeInbound(SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: ackPayload))))
        let pausePayload = try #require(StdErrControlFraming.encode(WebControlEnvelope.pause.encoded()))
        try await channel.writeInbound(SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: pausePayload))))
        #expect(recorded.withLockedValue { $0.count } == countBeforePassive)

        // Inbound PTY input triggers interactive burst immediately on the event loop.
        try await channel.writeInbound(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: "ls\r"))))
        #expect(recorded.withLockedValue { $0.last } == .interactive)
        #expect(recorded.withLockedValue { $0.count } == countBeforePassive + 1)

        // Window resize triggers interactive burst.
        try await channel.testingEventLoop.submit {
            channel.pipeline.fireUserInboundEventTriggered(
                SSHChannelRequestEvent.WindowChangeRequest(
                    terminalCharacterWidth: 100,
                    terminalRowHeight: 40,
                    terminalPixelWidth: 0,
                    terminalPixelHeight: 0
                )
            )
        }.get()
        #expect(recorded.withLockedValue { $0.count } == countBeforePassive + 2)

        _ = try? await channel.finish()
        let finalEvents = recorded.withLockedValue { $0 }
        #expect(finalEvents.filter { $0 == .detached }.count == 1)
    }
}

private actor AsyncGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private final class ActivityTestPagedStream: PagedTerminalStream, @unchecked Sendable {
    let events: AsyncStream<PagedTerminalEvent>
    private let continuation: AsyncStream<PagedTerminalEvent>.Continuation

    init() {
        var cont: AsyncStream<PagedTerminalEvent>.Continuation!
        events = AsyncStream { cont = $0 }
        continuation = cont
    }

    func send(_ bytes: Data) async throws {}
    func resize(cols: Int, rows: Int) async {}
    func requestHistory(_ request: PagedTerminalHistoryRequest) async throws {}
    func requestCheckpoint() async throws {}
    func close() async { continuation.finish() }
}
