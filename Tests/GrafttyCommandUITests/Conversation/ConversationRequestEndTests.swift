#if os(macOS)
import AppKit
import GrafttyProtocol
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor @Observable private final class Shown {
    var end: ConversationRequestEnd
    var wasAnswered = false
    init(_ end: ConversationRequestEnd) { self.end = end }
}

private struct ShownEnd: View {
    let shown: Shown
    let context: ConversationRowContext
    var body: some View { RequestEndRow(end: shown.end, context: context) }
}

@MainActor
struct ConversationRequestEndTests {
    private func message(_ id: String, _ actor: ConversationActor, complete: Bool = true, delivery: ConversationMessage.Delivery? = nil) -> ConversationRow {
        .init(id: id, content: .message(.init(id: id, actor: actor, body: .message(.init(text: id, isComplete: complete, delivery: delivery)))))
    }

    private func request(_ state: ConversationRequestState, _ rows: [ConversationRow]? = nil, tasks: [ConversationRecord] = [], id: String = "q") -> ConversationRequest {
        .init(id: id, state: state, origin: .user, tasks: tasks, rows: rows ?? [message(id + "-ask", .user), message(id + "-answer", .agent)])
    }

    private func task(_ name: String, canStop: Bool = true) -> ConversationRecord {
        .init(id: name, actor: .agent, body: .task(.init(name: name, isRunning: true, canStop: canStop)))
    }

    @Test("""
    @spec CHAT-4.42: When a request that someone asked for ends, the application shall say below it how it ended, and why if it failed, unless a row already says so.
    """)
    func saysHowARequestEnded() {
        func text(_ request: ConversationRequest) -> String? { ConversationRequestEnd(of: request)?.text }
        #expect(text(request(.done)) == "Done")
        #expect(text(request(.stopped)) == "Stopped")
        #expect(text(request(.failed("The limit resets at 3 PM."))) == "Failed · The limit resets at 3 PM.")
        #expect(text(request(.failed(""))) == "Failed")
        #expect(text(request(.unknown("It was paused."))) == "It was paused.")
        #expect(text(request(.unknown(""))) == nil)
        #expect(text(request(.replied(running: ["dev server"]))) == "Replied · dev server running")
        for state in [ConversationRequestState.waitingToStart, .working, .needsYou] { #expect(text(request(state)) == nil) }

        #expect(text(request(.stopped, [message("ask", .user), message("answer", .agent, complete: false)])) == nil, "The answer says that it was cut off")
        #expect(text(request(.stopped, [message("early", .agent, complete: false), message("answer", .agent)])) == "Stopped")
        #expect(text(request(.failed("The message wasn't sent."), [message("ask", .user, delivery: .failed(retrySafe: true))])) == nil)
        #expect(text(request(.failed("Limit"), [message("ask", .user), message("more", .user, delivery: .failed(retrySafe: true))])) == "Failed · Limit")
        func started(by origin: ConversationActor, _ first: ConversationRow.Content) -> ConversationRequest {
            .init(id: "q", state: .done, origin: origin, rows: [.init(id: "first", content: first), message("answer", .agent)])
        }
        #expect(text(started(by: .agent, .automatic("Continued on its own"))) == nil)
        #expect(text(started(by: .graftty, .automatic("A check finished"))) == nil)
        #expect(text(started(by: .graftty, .notice(.init(text: "Started by Graftty")))) == "Done")
        #expect(text(request(.done, [])) == nil)
    }

    private func derived(_ events: [ConversationEvent]) -> [ConversationRequest] {
        var deriver = ConversationDeriver()
        _ = deriver.apply(events)
        return deriver.view.requests
    }

    private func input(_ text: String, _ delivery: ConversationMessage.Delivery) -> ConversationEvent {
        .record(.init(id: "m", actor: .user, body: .message(.init(text: text, delivery: delivery))))
    }

    private func turn(_ id: String, _ turn: ConversationTurn) -> ConversationEvent {
        .record(.init(id: id, turnID: "t", actor: .agent, body: .turn(turn)))
    }

    @Test func newsThatNobodyAskedForDoesNotEnd() {
        let requests = derived([input("Then the docs", .held(blocked: nil)), .ended(reason: "The agent exited.")])
        #expect(requests.map(\.state) == [.waitingToStart, .done])
        #expect(requests.map { ConversationRequestEnd(of: $0)?.text } == [nil, nil])
        let launch = ConversationRequest(id: "q", state: .failed("Limit"), origin: .graftty, rows: [.init(id: "q", content: .notice(.init(text: "Started by Graftty")))])
        #expect(ConversationRequestEnd(of: launch)?.text == "Failed · Limit")
    }

    @Test func saysWhyItFailedAlsoWhenNobodyKnowsWhetherTheMessageArrived() {
        let requests = derived([input("Fix it", .uncertain), turn("start", .started), turn("end", .ended(.failed("Limit")))])
        #expect(requests.map { ConversationRequestEnd(of: $0)?.text } == ["Failed · Limit"])
    }

    @Test(arguments: [(true, 1), (false, 2)])
    func aMessageFromSeveralSendersSaysOnceThatItWasNotSent(retrySafe: Bool, rows: Int) {
        let text = WorktreePromptContent.peerMessage(from: "/w/api#lead", text: "Review this") + "\n\nThen the docs"
        let requests = derived([input(text, .failed(retrySafe: retrySafe))])
        #expect(requests.map(\.rows.count) == [rows])
        #expect(requests.map { ConversationRequestEnd(of: $0)?.text } == [nil])
    }

    @Test func aQuestionThatSaysItWasStoppedIsEnough() {
        func asked(_ state: ConversationAsk.State) -> [ConversationRow] {
            [message("ask", .user), .init(id: "a", content: .ask(.init(id: "a", actor: .agent, body: .ask(.init(kind: .question, state: state)))))]
        }
        #expect(ConversationRequestEnd(of: request(.stopped, asked(.interrupted))) == nil)
        #expect(ConversationRequestEnd(of: request(.stopped, asked(.interrupted) + [message("answer", .agent)]))?.text == "Stopped")
        #expect(ConversationRequestEnd(of: request(.stopped, asked(.answered(summary: "Yes"))))?.text == "Stopped")
    }

    @Test func offersToStopOnlyWhatCanBeStopped() {
        let end = ConversationRequestEnd(of: request(.replied(running: ["server", "suite"]), tasks: [task("server"), task("suite", canStop: false)]))
        #expect(end?.stoppableTasks == [.init(id: "server", name: "server", stopTitle: "Stop server")], "Stop alone could mean either")
        #expect(ConversationRequestEnd(of: request(.replied(running: ["server"]), tasks: [task("server")]))?.stoppableTasks.map(\.stopTitle) == ["Stop"])
        #expect(ConversationRequestEnd(of: request(.done, tasks: [task("server")]))?.stoppableTasks == [])
    }

    @Test func aTaskOfWorkThatNobodyAskedForCanBeStoppedToo() {
        var request = ConversationRequest(id: "q", state: .replied(running: ["server"]), origin: .agent, tasks: [task("server")],
                                          rows: [.init(id: "q", content: .automatic("Continued on its own")), message("answer", .agent)])
        #expect(ConversationRequestEnd(of: request)?.text == "server running")
        #expect(ConversationRequestEnd(of: request)?.stoppableTasks.map(\.id) == ["server"])
        request.state = .done
        #expect(ConversationRequestEnd(of: request) == nil)
    }

    private actor Host {
        private(set) var commands: [ConversationCommand] = []
        func take(_ command: ConversationCommand) -> ConversationOutcome { commands.append(command); return .refused("It already ended.") }
    }

    private func window(_ view: some View) -> (NSWindow, NSView) {
        let window = UnanimatedTestWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func wait(_ host: NSView, until isTrue: () async -> Bool) async throws {
        for _ in 0 ..< 200 {
            if await isTrue() { return }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("""
    @spec CHAT-4.43: While a task that an answered request started still runs, the application shall name it below the request and let the user stop it there.
    """)
    func stopsATask() async throws {
        let sent = Host(), model = ConversationModel(client: .init(open: { _ in .olderHost }, perform: { await sent.take($0) }))
        let context = ConversationRowContext(model: model, open: .init(), agentName: "Claude", theme: .fallback, palette: .init(theme: .fallback), openTerminal: {})
        let end = try #require(ConversationRequestEnd(of: request(.replied(running: ["dev server"]), tasks: [task("dev server")])))
        let (window, host) = window(ConversationRowView(part: .end(end, of: "q"), context: context))
        defer { window.orderOut(nil); window.close() }
        try await wait(host) { accessibilityContainsText("dev server running", in: host) }
        #expect(accessibilityPress(label: "Stop dev server", in: host))
        try await wait(host) { accessibilityContainsText("It already ended.", in: host) }
        #expect(accessibilityContainsText("It already ended.", in: host))
        #expect(await sent.commands == [.stopTask(id: "dev server")])
    }

    private func context(perform: @escaping @Sendable (ConversationCommand) async -> ConversationOutcome) -> ConversationRowContext {
        .init(model: .init(client: .init(open: { _ in .olderHost }, perform: perform)), open: .init(), agentName: "Claude", theme: .fallback, palette: .init(theme: .fallback),
              openTerminal: {})
    }

    @Test func severalTasksHaveRoomOnIPhone() throws {
        let names = (1 ... 6).map { "pnpm run dev --port 300\($0)" }
        let end = try #require(ConversationRequestEnd(of: request(.replied(running: names), tasks: names.map { task($0) })))
        let host = NSHostingController(rootView: RequestEndRow(end: end, context: context { _ in .accepted }).fixedSize(horizontal: false, vertical: true))
        let size = host.sizeThatFits(in: .init(width: 339, height: 0))
        #expect(size.width <= 339)
        #expect(size.height < 400)
    }

    @Test func stopsTwoTasksAtOnce() async throws {
        let sent = Host()
        let end = try #require(ConversationRequestEnd(of: request(.replied(running: ["server", "suite"]), tasks: [task("server"), task("suite")])))
        let (window, host) = window(RequestEndRow(end: end, context: context { await sent.take($0) }))
        defer { window.orderOut(nil); window.close() }
        try await wait(host) { accessibilityContainsText("server and suite running", in: host) }
        #expect(accessibilityPress(label: "Stop server", in: host))
        #expect(accessibilityPress(label: "Stop server", in: host))
        #expect(accessibilityPress(label: "Stop suite", in: host))
        try await wait(host) { await sent.commands.count > 1 }
        #expect(await sent.commands == [.stopTask(id: "server"), .stopTask(id: "suite")])
    }

    @Test func aTaskThatEndsBeforeItIsStoppedLeavesDone() async throws {
        let shown = Shown(try #require(ConversationRequestEnd(of: request(.replied(running: ["server"]), tasks: [task("server")]))))
        let done = try #require(ConversationRequestEnd(of: request(.done)))
        let context = context { _ in
            await MainActor.run { shown.end = done }
            try? await Task.sleep(for: .milliseconds(50))
            await MainActor.run { shown.wasAnswered = true }
            return .refused("It already ended.")
        }
        let (window, host) = window(ShownEnd(shown: shown, context: context))
        defer { window.orderOut(nil); window.close() }
        try await wait(host) { accessibilityContainsText("server running", in: host) }
        #expect(accessibilityPress(label: "Stop server", in: host))
        try await wait(host) { shown.wasAnswered }
        for _ in 0 ..< 20 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(accessibilityContainsText("Done", in: host))
        #expect(!accessibilityContainsText("It already ended.", in: host))
    }

    @Test func theLineFollowsTheRowsAndIsNeverReadOrAPlaceToReturnTo() async throws {
        let sent = Host()
        let requests = (0 ..< 30).map { request($0 == 29 ? .failed("Limit") : .done, id: "q\($0)") }
        let page = ConversationPage(view: .init(requests: requests), cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 1, token: "t"))
        let model = ConversationModel(client: .init(open: { _ in .attached(page, AsyncStream { _ in }) }, perform: { await sent.take($0) }))
        await model.open()
        let (window, host) = window(ConversationList(model: model, isUsed: { _ in true }) { part, _ in
            AnyView(Text(part.id).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading))
        })
        defer { window.orderOut(nil); window.close() }
        func list(in view: NSView) -> ConversationListView? { view as? ConversationListView ?? view.subviews.lazy.compactMap { list(in: $0) }.first }
        let engine = try #require(list(in: host)).engine!
        #expect(engine.parts.suffix(3).map(\.id) == ["q29-ask", "q29-answer", "q29-state"])
        #expect(ConversationSpokenText.text(try #require(engine.parts.last), agentName: "Claude") == "Failed · Limit")
        try await wait(host) { await !sent.commands.isEmpty }
        #expect(await sent.commands.first == .read(rowID: "q29-answer"))

        engine.scroll(to: "q5-state", animated: false)
        #expect(engine.readingLine?.rowID == "q6-ask", "The line can be gone by then")
    }

    @Test(arguments: [false, true]) func aLineThatComesOrGoesMovesNothing(goes: Bool) async throws {
        var requests = (0 ..< 30).map { request($0 == 3 && !goes ? .working : .done, id: "q\($0)") }
        func parts() -> [ConversationPart] {
            requests.flatMap { request in request.rows.flatMap { ConversationPart.parts(of: $0, isOpen: false) } + (ConversationRequestEnd(of: request).map { [.end($0, of: request.id)] } ?? []) }
        }
        let view = ConversationListView(motion: .init(duration: 0.2, longJump: 400))
        view.frame = .init(x: 0, y: 0, width: 700, height: 800)
        view.engine.render = { part in AnyView(Text(part.id).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading)) }
        view.engine.show(parts())
        view.layoutSubtreeIfNeeded()
        view.engine.scroll(to: goes ? "q3-state" : "q4-answer", animated: false)
        let before = view.engine.distanceFromTop(of: "q4-answer")
        requests[3].state = goes ? .working : .done
        view.engine.show(parts())
        view.layoutSubtreeIfNeeded()
        #expect(view.engine.parts.contains { $0.id == "q3-state" } == !goes)
        #expect(view.engine.distanceFromTop(of: "q4-answer") == before)
    }

    @Test("""
    @spec CHAT-4.44: While the agent works, the application on iPhone shall show moving dots, what it does and below that for how long, and the dots shall stand still with Reduce Motion.
    """)
    func thePhoneShowsWhatTheAgentDoes() async throws {
        let step = ConversationRecord(id: "s", actor: .agent, body: .step(.init(tool: "Bash", summary: "Build the app", state: .running)))
        let context = ConversationRowContext(model: .init(client: SampleConversation.ordinary.client()), open: .init(), agentName: "Claude", theme: .fallback, palette: .init(theme: .fallback), openTerminal: {})
        let (window, host) = window(PhoneActivityLine(group: .init(steps: [step], isCurrent: true), since: .now, context: context))
        defer { window.orderOut(nil); window.close() }
        try await wait(host) { accessibilityContainsText("Build the app", in: host) }
        #expect(accessibilityContainsText("Build the app", in: host))
        #expect(host.fittingSize.height >= 44)
    }

    @Test(arguments: [true, false]) func theDotsStandStillWithReduceMotion(reduceMotion: Bool) async throws {
        let context = ConversationRowContext(model: .init(client: SampleConversation.ordinary.client()), open: .init(), agentName: "Claude", theme: .fallback, palette: .init(theme: .fallback), openTerminal: {})
        let (window, host) = window(WorkingDots(context: context, reduceMotion: reduceMotion))
        defer { window.orderOut(nil); window.close() }
        func picture() throws -> Data? {
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap.tiffRepresentation
        }
        let picturesInARound = Int(ConversationMotion.dotRound / 0.05) + 1
        var last = try picture()
        var unchanged = 0
        for _ in 0 ..< 3 * picturesInARound where unchanged < picturesInARound {
            try await Task.sleep(for: .milliseconds(50))
            let next = try picture()
            unchanged = next == last ? unchanged + 1 : 0
            last = next
        }
        #expect((unchanged == picturesInARound) == reduceMotion)
    }
}
#endif
