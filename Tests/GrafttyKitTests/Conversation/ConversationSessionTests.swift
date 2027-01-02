import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite(.timeLimit(.minutes(1)))
struct ConversationSessionTests {
    private let time = ManualSleep()

    /// A session that has loaded its history, and gathers changes until the test ends the 50 ms.
    private func session(_ connection: ScriptedConnection) async throws -> ConversationSession {
        let session = ConversationSession(binding: Sample.binding, connection: connection, sleep: { [time] in await time($0) })
        try await session.start()
        return session
    }

    /// Waits until the session has taken everything the connection emitted so far.
    private func settle(_ session: ConversationSession, pending count: Int) async {
        while !Task.isCancelled, await session.pendingEvents < count { await Task.yield() }
    }

    // MARK: Gathering

    @Test("@spec CHAT-3.1: While changes to a conversation follow each other within 50 ms, the application shall send them as one update, and shall send the first change after a pause at once.")
    func changesAreGathered() async throws {
        let connection = ScriptedConnection(history: [Sample.you("u1"), Sample.start("t1")])
        let session = try await session(connection)
        var device = try #require(Device(await session.subscribe(nil)))

        connection.emit(.textDelta(id: "a1", delta: "One"))
        #expect(await device.follow())
        #expect(device.text(of: "a1") == "One")

        connection.emit(.textDelta(id: "a1", delta: " two"), .textDelta(id: "a1", delta: " three"))
        await settle(session, pending: 2)
        await time.end(ConversationSession.gathering)
        #expect(await device.follow())
        #expect(device.text(of: "a1") == "One two three")
        #expect(device.received.count == 2)

        // Nothing came during this pause, so the next text does not wait.
        await time.end(ConversationSession.gathering)
        while !Task.isCancelled, await session.isGathering { await Task.yield() }
        connection.emit(.textDelta(id: "a1", delta: " four"))
        #expect(await device.follow())
        #expect(device.text(of: "a1") == "One two three four")
    }

    @Test func historyIsInTheFirstPageAndNotSentAsUpdates() async throws {
        let session = try await session(ScriptedConnection(history: Sample.finishedRequests(1...3)))
        let device = try #require(Device(await session.subscribe(nil)))
        #expect(device.view.requests.map(\.id) == ["u1", "u2", "u3"])
        #expect(device.cursor.sequence == 1)
    }

    @Test("@spec CHAT-3.9: If an agent's connection does not say within 2 seconds that the history is complete, then the application shall show what there is and send the rest as updates.")
    func aPageDoesNotWaitLongForHistory() async throws {
        let connection = ScriptedConnection(history: Sample.finishedRequests(1...2), isLoaded: false)
        let session = ConversationSession(binding: Sample.binding, connection: connection, sleep: { [time] in await time($0) })
        async let started: Void = session.start()
        await settle(session, pending: 8)
        await time.end(ConversationSession.historyDeadline)
        try await started
        var device = try #require(Device(await session.subscribe(nil)))
        #expect(device.view.requests.map(\.id) == ["u1", "u2"])
        time.skip(ConversationSession.gathering)
        connection.emit(Sample.you("u3"), .historyLoaded)
        #expect(await device.follow())
        #expect(device.view.requests.map(\.id) == ["u1", "u2", "u3"])
    }

    @Test func aDeviceThatOpensDuringAPauseMissesNothing() async throws {
        let connection = ScriptedConnection(history: [Sample.you("u1"), Sample.start("t1")])
        let session = try await session(connection)
        connection.emit(.textDelta(id: "a1", delta: "One"))
        while !Task.isCancelled, await !session.isGathering { await Task.yield() }
        connection.emit(.textDelta(id: "a1", delta: " two"))
        await settle(session, pending: 1)
        var device = try #require(Device(await session.subscribe(nil)))
        #expect(device.text(of: "a1") == "One two")
        connection.emit(.textDelta(id: "a1", delta: " three"))
        await settle(session, pending: 1)
        await time.end(ConversationSession.gathering)
        #expect(await device.follow())
        #expect(device.text(of: "a1") == "One two three")
    }

    // MARK: Resuming

    @Test("@spec CHAT-3.2: When a device returns and the host still holds every update it missed, the application shall send only those updates. Otherwise it shall send the newest part of the conversation again.")
    func aKeptCursorResumes() async throws {
        let connection = ScriptedConnection(history: [Sample.you("u1"), Sample.start("t1")])
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        var device = try #require(Device(await session.subscribe(nil)))
        connection.emit(.textDelta(id: "a1", delta: "0"))
        #expect(await device.follow())
        let held = device.cursor

        for index in 1...3 {
            connection.emit(.textDelta(id: "a1", delta: " \(index)"))
            await session.waitForSequence(held.sequence + index)
        }
        #expect(device.resume(await session.subscribe(held)))
        for _ in 1...3 { #expect(await device.follow()) }
        #expect(device.text(of: "a1") == "0 1 2 3")

        let limit = ConversationSession.keptUpdates
        for index in 1...(limit + 300) {
            connection.emit(.textDelta(id: "a1", delta: "."))
            await session.waitForSequence(held.sequence + 3 + index)
        }
        let fresh = try #require(Device(await session.subscribe(held)))
        #expect(fresh.text(of: "a1")?.hasSuffix("...") == true)
        for unknown in ["", "other/0", held.token + "1"] {
            let cursor = ConversationCursor(binding: held.binding, sequence: held.sequence, token: unknown)
            #expect(Device(await session.subscribe(cursor)) != nil)
        }
        let ahead = ConversationCursor(binding: held.binding, sequence: 1_000_000, token: held.token)
        #expect(Device(await session.subscribe(ahead)) != nil)
    }

    // MARK: Pages

    private func encodedBytes(_ page: some Encodable) throws -> Int { try JSONEncoder().encode(page).count }

    private func page(_ feed: ConversationFeed) throws -> ConversationPage {
        guard case .attached(let page, _) = feed else { throw AgentChatHostError.sessionReplaced }
        return page
    }

    @Test("@spec CHAT-3.3: When a device opens a conversation, the application shall send the newest 30 requests, or fewer so that they take at most 1 MB, but always everything since the first open question when that takes at most 4 MB. It shall load earlier ones on demand.")
    func aPageHoldsTheNewestRequests() async throws {
        let session = try await session(ScriptedConnection(history: Sample.finishedRequests(1...70)))
        var device = try #require(Device(await session.subscribe(nil)))
        #expect(device.view.requests.map(\.id) == (41...70).map { "u\($0)" })
        #expect(device.view.moments.count == 70)

        let secondToken = try #require(device.earlier)
        let second = try #require(await session.earlier(secondToken))
        #expect(second.view.requests.map(\.id) == (11...40).map { "u\($0)" })
        device.add(second)
        let nextToken = try #require(device.earlier)
        device.add(try #require(await session.earlier(nextToken)))
        #expect(device.earlier == nil)
        #expect(device.view == (await session.view))
    }

    @Test func aLargeConversationComesInPagesOfAtMostOneMegabyte() async throws {
        let session = try await session(ScriptedConnection(history: Sample.finishedRequests(1...5).map { event in
            guard case .record(var record) = event, record.actor == .agent, case .message(var message) = record.body else { return event }
            message.text = String(repeating: "x", count: 300_000)
            record.body = .message(message)
            return .record(record)
        }))
        let first = try page(await session.subscribe(nil))
        #expect(first.view.requests.map(\.id) == ["u3", "u4", "u5"])
        #expect(try encodedBytes(first) <= 1_000_000)
        let secondToken = try #require(first.earlier)
        let second = try #require(await session.earlier(secondToken))
        #expect(second.view.requests.map(\.id) == ["u1", "u2"])
        #expect(second.earlier == nil)
    }

    @Test func oneRequestLargerThanAPageArrivesAsItsNewestRows() async throws {
        let texts = (1...30).map { Sample.says("a\($0)", String(repeating: "x", count: 99_000) + "?", turn: "t1") }
        let connection = ScriptedConnection(history: Sample.finishedRequests(91...92) + [Sample.you("u1"), Sample.start("t1")] + texts)
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        let first = try page(await session.subscribe(nil))
        #expect(first.view.requests.map(\.id) == ["u1"])
        #expect(first.view.requests[0].rows.first?.id == "a21")
        #expect(try encodedBytes(first) <= 1_000_000)

        var device = try #require(Device(await session.subscribe(nil)))
        while let token = device.earlier {
            let page = try #require(await session.earlier(token))
            #expect(try encodedBytes(page) <= 1_000_000)
            device.add(page)
        }
        #expect(device.view == (await session.view))
    }

    @Test("@spec CHAT-3.4: While a device holds only the newest part of a conversation, the application shall send it only the changes to that part.")
    func aDeviceReceivesChangesOnlyToWhatItHolds() async throws {
        let big = (1...30).map { Sample.says("a\($0)", String(repeating: "x", count: 99_000) + "?", turn: "t1") }
        let connection = ScriptedConnection(history: Sample.finishedRequests(91...92) + [Sample.you("u1"), Sample.start("t1")] + big)
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        var device = try #require(Device(await session.subscribe(nil)))
        let sequence = await session.sequence

        // To a request it does not hold, to a row it does not hold, and to the newest row.
        connection.emit(Sample.says("a91", "Changed.", turn: "t91"))
        await session.waitForSequence(sequence + 1)
        connection.emit(Sample.says("a1", "Changed too.", turn: "t1"))
        await session.waitForSequence(sequence + 2)
        connection.emit(Sample.says("a31", "The newest.", turn: "t1"))
        while device.view.requests[0].rows.last?.id != "a31", await device.follow() {}
        #expect(device.view.requests.map(\.id) == ["u1"])
        #expect(device.view.requests[0].rows.first?.id == "a21")
        #expect(device.view.requests[0].rows.last?.id == "a31")
        // The state of the request can come without rows. The rows it does not hold never come.
        let changes = device.received.flatMap(\.change.requests)
        #expect(changes.allSatisfy { $0.id == "u1" })
        #expect(changes.flatMap(\.rows).count == 1)

        // What it loads later is complete, and stays up to date.
        while let token = device.earlier { device.add(try #require(await session.earlier(token))) }
        #expect(device.view == (await session.view))
        connection.emit(Sample.says("a91", "Changed again.", turn: "t91"))
        #expect(await device.follow())
        #expect(device.text(of: "a91") == "Changed again.")
        #expect(device.view == (await session.view))
    }

    @Test func aMessageSentAgainReachesADeviceThatHoldsOnlyTheNewestRows() async throws {
        func mine(_ delivery: ConversationMessage.Delivery) -> ConversationEvent {
            Sample.record("m", .message(.init(text: "And the docs", submissionID: "m", delivery: delivery)), actor: .user)
        }
        let big = (1...30).map { Sample.says("a\($0)", String(repeating: "x", count: 99_000) + "?", turn: "t1") }
        let connection = ScriptedConnection(history: [Sample.you("u1"), Sample.start("t1"), mine(.failed(retrySafe: true))] + big)
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        var device = try #require(Device(await session.subscribe(nil)))
        #expect(device.view.requests.first?.rows.first?.id == "a21")
        let sequence = await session.sequence
        connection.emit(mine(.sending))
        await session.waitForSequence(sequence + 1)
        connection.emit(Sample.says("a31", "The newest.", turn: "t1"))
        await session.waitForSequence(sequence + 2)
        for _ in 1...2 { #expect(await device.follow()) }
        #expect(device.view.requests.first?.rows.map(\.id) == (21...30).map { "a\($0)" } + ["m", "a31"])
        while let token = device.earlier { device.add(try #require(await session.earlier(token))) }
        #expect(device.view == (await session.view))
    }

    @Test func aLostEarlierPageIsNotTakenAsHeld() async throws {
        let session = try await session(ScriptedConnection(history: Sample.finishedRequests(1...40)))
        let device = try #require(Device(await session.subscribe(nil)))
        _ = await session.earlier(try #require(device.earlier))
        #expect(Device(await session.subscribe(device.cursor)) != nil)
        #expect(await session.earlier("nonsense") == nil)
    }

    @Test("@spec CHAT-3.5: When an earlier request that a device does not hold begins to wait for the user, the application shall make the device load the conversation again with that request in it.")
    func aQuestionInAnEarlierRequestReachesTheDevice() async throws {
        let connection = ScriptedConnection(history: Sample.finishedRequests(1...40))
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        var device = try #require(Device(await session.subscribe(nil)))
        connection.emit(Sample.start("late", cause: "a2", actor: .graftty), Sample.question("ask", turn: "late"))
        while await device.follow() {}
        let again = try #require(Device(await session.subscribe(device.cursor)))
        #expect(again.view.requests.first?.id == "u2")
        #expect(again.view.requests.first?.state == .needsYou)
    }

    @Test func aWaitingRequestIsInTheFirstPageUpToTheLargestPage() async throws {
        let big = String(repeating: "x", count: 300_000)
        let later = (2...13).flatMap { [Sample.you("u\($0)"), Sample.start("t\($0)"), Sample.says("a\($0)", big, turn: "t\($0)"), Sample.end("t\($0)")] }
        let connection = ScriptedConnection(history: Sample.finishedRequests(1...1) + later)
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        var device = try #require(Device(await session.subscribe(nil)))
        #expect(device.view.requests.first?.id == "u11")
        connection.emit(Sample.start("late", cause: "a1", actor: .graftty), Sample.question("ask", turn: "late"))
        while await device.follow() {}
        let again = try #require(Device(await session.subscribe(device.cursor)))
        #expect(again.view.requests.map(\.id) == (1...13).map { "u\($0)" })
        #expect(again.view.requests.first?.state == .needsYou)
    }

    @Test func aWaitingRequestBehindMoreThanTheLargestPageIsLoadedOnDemand() async throws {
        let big = String(repeating: "x", count: 300_000)
        let later = (2...15).flatMap { [Sample.you("u\($0)"), Sample.start("t\($0)"), Sample.says("a\($0)", big, turn: "t\($0)"), Sample.end("t\($0)")] }
        let connection = ScriptedConnection(history: Sample.finishedRequests(1...1) + later)
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        var device = try #require(Device(await session.subscribe(nil)))

        // It does not have to open again, because the question would still be missing.
        connection.emit(Sample.start("late", cause: "a1", actor: .graftty), Sample.question("ask", turn: "late"))
        while !Task.isCancelled, await session.view.place(ofRow: "ask") == nil { await Task.yield() }
        connection.emit(Sample.says("more", "One more thing.", turn: "t15"))
        while device.text(of: "more") == nil { try #require(await device.follow()) }

        var again = try #require(Device(await session.subscribe(nil)))
        #expect(again.view.requests.map(\.id) == ["u13", "u14", "u15"])
        while let token = again.earlier { again.add(try #require(await session.earlier(token))) }
        #expect(again.view.requests.first?.state == .needsYou)
    }

    @Test func aNewerQuestionIsInTheFirstPageWhenAnOlderOneDoesNotFit() async throws {
        let big = String(repeating: "x", count: 300_000)
        let later = (2...15).flatMap { [Sample.you("u\($0)"), Sample.start("t\($0)"), Sample.says("a\($0)", big, turn: "t\($0)"), Sample.end("t\($0)")] }
        let connection = ScriptedConnection(history: Sample.finishedRequests(1...1) + later + [Sample.question("older", turn: "t1")])
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        let device = try #require(Device(await session.subscribe(nil)))
        #expect(device.view.requests.first?.id == "u13")
        connection.emit(Sample.question("newer", turn: "t10"))
        await session.waitForRow("newer")
        let again = try #require(Device(await session.subscribe(device.cursor)))
        #expect(again.view.requests.map(\.id) == (10...15).map { "u\($0)" })
        #expect(again.view.requests.first?.state == .needsYou)
    }

    @Test func aQuestionIsInTheFirstPageHoweverMuchItsRequestDidSince() async throws {
        let big = (1...6).map { Sample.says("a\($0)", String(repeating: "x", count: 300_000), turn: "t1") }
        let session = try await session(ScriptedConnection(
            history: [Sample.you("u1"), Sample.start("t1"), Sample.question("ask", turn: "t1")] + big))
        var device = try #require(Device(await session.subscribe(nil)))
        #expect(device.view.requests.first?.rows.first?.id == "ask")
        let token = try #require(device.earlier)
        device.add(try #require(await session.earlier(token)))
        #expect(device.view == (await session.view))
    }

    // MARK: Viewers

    @Test("@spec CHAT-3.6: While one device reads a conversation slowly, the application shall send updates to the others without delay.")
    func aSlowDeviceDoesNotDelayAnother() async throws {
        let connection = ScriptedConnection(history: [Sample.you("u1"), Sample.start("t1")])
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        var slow = try #require(Device(await session.subscribe(nil)))
        var quick = try #require(Device(await session.subscribe(nil)))
        let count = ConversationSession.unreadUpdates + 20
        for _ in 1...count {
            connection.emit(.textDelta(id: "a1", delta: "."))
            #expect(await quick.follow())
        }
        #expect(quick.text(of: "a1")?.count == count)

        // It is cut off in time to still continue from what it read.
        while await slow.follow() {}
        #expect(slow.text(of: "a1")?.count == ConversationSession.unreadUpdates)
        #expect(slow.resume(await session.subscribe(slow.cursor)))
        while slow.text(of: "a1")?.count != count { try #require(await slow.follow()) }
        #expect(slow.view == quick.view)
    }

    // MARK: Ending

    @Test func aLostConnectionEndsTheUpdatesAndAnEndedAgentDoesNot() async throws {
        let lost = ScriptedConnection(history: [Sample.you("u1")])
        let session = try await session(lost)
        time.skip(ConversationSession.gathering)
        var device = try #require(Device(await session.subscribe(nil)))
        lost.disconnect()
        #expect(await !device.follow())
        #expect(await !session.canReuse)
        guard case .refused = await session.perform(.stop) else { Issue.record("a lost agent took a command"); return }

        let ended = ScriptedConnection(history: [Sample.you("u1"), Sample.start("t1")])
        let other = try await self.session(ended)
        var viewer = try #require(Device(await other.subscribe(nil)))
        ended.emit(.ended(reason: "Claude exited."))
        ended.disconnect()
        #expect(await viewer.follow())
        #expect(viewer.view.requests[0].state == .stopped)
        #expect(await !other.canReuse)
        #expect(Device(await other.subscribe(nil))?.view == viewer.view)
    }

    // MARK: Commands

    @Test("@spec CHAT-3.34: If an agent cannot continue by itself or it is not known when its usage limit resets, then the application shall refuse to plan a continuation.")
    func aContinuationNeedsAnAgentThatCanAndAKnownReset() async throws {
        func outcome(_ cause: ConversationFailureCause?, capabilities: Set<String> = [ConversationSettings.continueAfterLimit],
                     then more: [ConversationEvent] = [], isPlanned: Bool = true) async throws -> (ConversationOutcome, [ConversationCommand]) {
            let end = ConversationEvent.record(.init(id: "e", turnID: "t1", actor: .agent, failureCause: cause, body: .turn(.ended(.failed("No.")))))
            let connection = ScriptedConnection(history: [.settings(.init(capabilities: capabilities)), Sample.you("u1"), Sample.start("t1"), end] + more)
            let session = try await session(connection)
            return (await session.perform(.continueAfterLimit(isPlanned)), await connection.performed)
        }
        let limit = ConversationFailureCause.usageLimit(resetsAt: .distantFuture)
        #expect(try await outcome(limit) == (.accepted, [.continueAfterLimit(true)]))
        #expect(try await outcome(limit, then: [Sample.record("m", .message(.init(text: "Hi", delivery: .held(blocked: nil))), actor: .user)]).0 == .accepted)
        for cause in [nil, .signedOut, .usageLimit(resetsAt: nil), .usageLimit(resetsAt: .distantPast)] as [ConversationFailureCause?] {
            let (outcome, performed) = try await outcome(cause)
            guard case .refused = outcome else { Issue.record("\(String(describing: cause)) gave \(outcome)"); continue }
            #expect(performed.isEmpty)
        }
        guard case .refused = try await outcome(limit, capabilities: ["stop"]).0 else { Issue.record("not refused"); return }
        #expect(try await outcome(nil, isPlanned: false) == (.accepted, [.continueAfterLimit(false)]))
    }

    @Test("@spec CHAT-3.7: When a device sends the same message again, the application shall give it the outcome of the first and not send it to the agent twice.")
    func aMessageIsSentOnce() async throws {
        let attempts = Counter()
        let connection = ScriptedConnection(outcome: { _ in attempts.next() == 1 ? .refused("Busy.") : .accepted })
        let session = try await session(connection)
        let message = ConversationCommand.send(id: "m1", text: "Hi", files: [], images: [], afterThisTurn: false)
        #expect(await session.perform(message) == .refused("Busy."))
        async let first = session.perform(message)
        async let second = session.perform(message)
        #expect(await [first, second] == [.accepted, .accepted])
        #expect(await session.perform(message) == .accepted)
        #expect(await connection.performed.count == 2)
        guard case .refused = await session.perform(.unknown("dance")) else { Issue.record("an unknown command was taken"); return }
        #expect(await connection.performed.count == 2)
    }

    private func message(_ delivery: ConversationMessage.Delivery, waitsUntil: Date? = nil) -> ConversationEvent {
        Sample.record("m1", .message(.init(text: "Hi", submissionID: "m1", delivery: delivery, startsNextTurn: true, waitsUntil: waitsUntil)), actor: .user)
    }

    private static let release = ConversationCommand.send(id: "m1", text: "Hi", files: [], images: [], afterThisTurn: false)

    @Test("@spec CHAT-3.21: While a message is held until the user sends it again, the application shall pass that send to the agent once, also when two devices send it at the same time.")
    func aHeldMessageIsReleasedOnce() async throws {
        let gate = Gate()
        let connection = ScriptedConnection { _ in
            await gate.wait()
            return .accepted
        }
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        async let first = session.perform(Self.release)
        while !Task.isCancelled, await connection.performed.isEmpty { await Task.yield() }
        await gate.open()
        #expect(await first == .accepted)

        for round in 1...2 {
            connection.emit(message(.queued), message(.held(blocked: nil)))
            await session.waitForDelivery(.held(blocked: nil), of: "m1")
            async let mac = session.perform(Self.release)
            async let phone = session.perform(Self.release)
            #expect(await [mac, phone] == [.accepted, .accepted])
            // The agent has taken it, and its record does not say so yet, or says again that it was held.
            connection.emit(message(.held(blocked: nil)), Sample.you("after\(round)"))
            await session.waitForRow("after\(round)")
            #expect(await session.perform(Self.release) == .accepted)
            #expect(await connection.performed.count == round + 1)
            connection.emit(message(.queued))
            await session.waitForDelivery(.queued, of: "m1")
        }
    }

    @Test func aHeldMessageThatThenWaitsForALimitCanBeSentAtOnce() async throws {
        let connection = ScriptedConnection(history: [message(.held(blocked: nil))])
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        #expect(await session.perform(Self.release) == .accepted)
        for round in 1...2 {
            connection.emit(message(.held(blocked: nil), waitsUntil: Date(timeIntervalSinceReferenceDate: 820_000_000)), Sample.you("after\(round)"))
            await session.waitForRow("after\(round)")
            #expect(await session.perform(Self.release) == .accepted)
            #expect(await connection.performed.count == 2)
        }
    }

    @Test func aLateReportThatASentMessageWasHeldDoesNotReleaseIt() async throws {
        let connection = ScriptedConnection(history: [message(.held(blocked: nil))])
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        #expect(await session.perform(Self.release) == .accepted)
        connection.emit(message(.sent), message(.queued), message(.held(blocked: nil)), Sample.you("after"))
        await session.waitForRow("after")
        #expect(await session.perform(Self.release) == .accepted)
        #expect(await connection.performed.count == 1)
    }

    @Test("@spec CHAT-3.27: When the user sends files or images with a message, the application shall name them with the message on every device, also after the message was held and sent again.")
    func aMessageNamesItsFiles() async throws {
        let connection = ScriptedConnection()
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        let files = [AgentChatDocument(name: "plan.md", data: Data())]
        #expect(await session.perform(.send(id: "m1", text: "Hi", files: files, images: [Data()], afterThisTurn: false)) == .accepted)
        for delivery in [ConversationMessage.Delivery.held(blocked: nil), .sent] {
            connection.emit(message(delivery))
            await session.waitForDelivery(delivery, of: "m1")
            guard case .message(let shown)? = await session.view.record("m1")?.body else { Issue.record("The message is gone"); return }
            #expect(shown.attachments == ["plan.md", "Image"])
            #expect(await session.perform(Self.release) == .accepted)
        }
    }

    @Test func aMessageDoesNotNameFilesThatWereRefused() async throws {
        let attempts = Counter()
        let connection = ScriptedConnection(outcome: { _ in attempts.next() == 1 ? .refused("The file is too large.") : .accepted })
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        let files = [AgentChatDocument(name: "plan.md", data: Data())]
        #expect(await session.perform(.send(id: "m1", text: "Hi", files: files, images: [], afterThisTurn: false)) == .refused("The file is too large."))
        #expect(await session.perform(Self.release) == .accepted)
        connection.emit(message(.sent))
        await session.waitForDelivery(.sent, of: "m1")
        guard case .message(let shown)? = await session.view.record("m1")?.body else { Issue.record("The message is gone"); return }
        #expect(shown.attachments.isEmpty)
    }

    @Test func aMessageThatWaitsCanBeTakenBack() async throws {
        let connection = ScriptedConnection(history: [message(.held(blocked: "It had a screenshot."))])
        let session = try await session(connection)
        #expect(await session.perform(.takeBack(id: "m1")) == .accepted)
        #expect(await connection.performed == [.takeBack(id: "m1")])
    }

    @Test func aKnownMessageThatIsNotHeldIsNotDeliveredAgain() async throws {
        let connection = ScriptedConnection()
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        #expect(await session.perform(Self.release) == .accepted)
        for delivery in [ConversationMessage.Delivery.queued, .sent, .seen, .uncertain, .failed(retrySafe: false)] {
            connection.emit(message(delivery))
            await session.waitForDelivery(delivery, of: "m1")
            #expect(await session.perform(Self.release) == .accepted)
        }
        #expect(await connection.performed.count == 1)
    }

    @Test(arguments: [
        (ConversationMessage.Delivery.failed(retrySafe: false), ConversationMessage.Delivery.held(blocked: nil)), (.seen, .failed(retrySafe: true)),
    ])
    func aLateOldStateDoesNotDeliverAMessageTwice(known: ConversationMessage.Delivery, late: ConversationMessage.Delivery) async throws {
        let connection = ScriptedConnection()
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        #expect(await session.perform(Self.release) == .accepted)
        connection.emit(message(known), message(late), Sample.you("after"))
        await session.waitForRow("after")
        #expect(await session.perform(Self.release) == .accepted)
        #expect(await connection.performed.count == 1)
    }

    @Test func aMessageThatCertainlyDidNotArriveIsSentAgainOnce() async throws {
        let connection = ScriptedConnection()
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        #expect(await session.perform(Self.release) == .accepted)
        for round in 1...2 {
            connection.emit(message(.sending), message(.failed(retrySafe: true)))
            await session.waitForDelivery(.failed(retrySafe: true), of: "m1")
            async let mac = session.perform(Self.release)
            async let phone = session.perform(Self.release)
            #expect(await [mac, phone] == [.accepted, .accepted])
            // The record can say again that it failed before it says that the agent has it.
            connection.emit(message(.failed(retrySafe: true)), Sample.you("after\(round)"))
            await session.waitForRow("after\(round)")
            #expect(await session.perform(Self.release) == .accepted)
            #expect(await connection.performed.count == round + 1)
            connection.emit(message(.sending))
            await session.waitForDelivery(.sending, of: "m1")
        }
    }

    @Test func aRefusedReleaseCanBeTriedAgainAndAnUncertainOneNot() async throws {
        let calls = Counter()
        let connection = ScriptedConnection(history: [message(.held(blocked: nil))]) { _ in
            calls.next() == 1 ? .refused("The file is gone.") : .uncertain
        }
        let session = try await session(connection)
        #expect(await session.perform(Self.release) == .refused("The file is gone."))
        #expect(await session.perform(Self.release) == .uncertain)
        #expect(await session.perform(Self.release) == .uncertain)
        #expect(await connection.performed.count == 2)
    }

    private static let withdrawal = ConversationCommand.takeBack(id: "m1")

    @Test("@spec CHAT-3.35: When the user takes a message back and then sends it again, the application shall pass it to the agent again.")
    func aMessageTakenBackCanBeSentAgain() async throws {
        let connection = ScriptedConnection()
        let session = try await session(connection)
        for command in [Self.release, Self.withdrawal, Self.release, Self.release] {
            #expect(await session.perform(command) == .accepted)
        }
        #expect(await connection.performed == [Self.release, Self.withdrawal, Self.release])
    }

    @Test func aMessageSentAgainDoesNotNameTheFilesItHadBefore() async throws {
        let connection = ScriptedConnection()
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        let files = [AgentChatDocument(name: "plan.md", data: Data())]
        #expect(await session.perform(.send(id: "m1", text: "Hi", files: files, images: [], afterThisTurn: false)) == .accepted)
        connection.emit(message(.queued))
        await session.waitForDelivery(.queued, of: "m1")
        #expect(await session.perform(Self.withdrawal) == .accepted)
        #expect(await session.perform(Self.release) == .accepted)
        connection.emit(.removed(id: "m1"), message(.sent))
        await session.waitForDelivery(.sent, of: "m1")
        guard case .message(let shown)? = await session.view.record("m1")?.body else { Issue.record("The message is gone"); return }
        #expect(shown.attachments.isEmpty)
    }

    @Test(arguments: [ConversationOutcome.refused("It was read."), .uncertain])
    func aMessageThatWasNotTakenBackIsNotSentAgain(answer: ConversationOutcome) async throws {
        let connection = ScriptedConnection { $0 == Self.withdrawal ? answer : .accepted }
        let session = try await session(connection)
        for (command, outcome) in [(Self.release, .accepted), (Self.withdrawal, answer), (Self.release, .accepted)] as [(ConversationCommand, ConversationOutcome)] {
            #expect(await session.perform(command) == outcome)
        }
        #expect(await connection.performed == [Self.release, Self.withdrawal])
    }

    @Test func aMessageSentAgainWhileItIsTakenBackIsSentOnce() async throws {
        let gate = Gate()
        let connection = ScriptedConnection {
            if $0 == Self.withdrawal { await gate.wait() }
            return .accepted
        }
        let session = try await session(connection)
        time.skip(ConversationSession.gathering)
        #expect(await session.perform(Self.release) == .accepted)
        async let takenBack = session.perform(Self.withdrawal)
        while !Task.isCancelled, await connection.performed.count < 2 { await Task.yield() }
        connection.emit(message(.queued), message(.held(blocked: nil)))
        await session.waitForDelivery(.held(blocked: nil), of: "m1")
        #expect(await session.perform(Self.release) == .accepted)
        await gate.open()
        #expect(await takenBack == .accepted)
        #expect(await session.perform(Self.release) == .accepted)
        #expect(await connection.performed == [Self.release, Self.withdrawal, Self.release])
    }

    @Test func detailComesInPartsThatFitAFrame() async throws {
        let output = Data((0..<1_200_000).map { UInt8(truncatingIfNeeded: $0) })
        let session = try await session(ScriptedConnection(details: ["s1": output]))
        var loaded = Data()
        while let part = await session.detail("s1", offset: loaded.count), !part.isEmpty {
            #expect(part.count <= 524_288)
            loaded += part
        }
        #expect(loaded == output)
        #expect(await session.detail("s1", offset: -1) == nil)
    }

    @Test("@spec CHAT-3.20: When a device asks for the details of a request's results, the application shall send the diffs of all changed files that the results show, oldest first and as one text.")
    func theResultsRowGivesTheDiffsItShows() async throws {
        func files(_ id: String, _ paths: String, turn: String) -> ConversationEvent {
            Sample.record(id, .result(.init(kind: .files, title: "Files", target: paths)), turn: turn)
        }
        func link(_ id: String, turn: String) -> ConversationEvent {
            Sample.record(id, .result(.init(kind: .link, title: "Docs", target: "https://example.com")), turn: turn)
        }
        let large = String(repeating: "x", count: 600_000)
        let connection = ScriptedConnection(history: [
            Sample.you("u1"), Sample.start("t1"), files("f1", "a.swift", turn: "t1"), files("f2", "b.swift", turn: "t1"),
            files("f3", "c.swift", turn: "t1"), link("l1", turn: "t1"), Sample.end("t1"),
            Sample.you("u2"), Sample.start("t2"), link("l2", turn: "t2"), Sample.end("t2"),
        ], details: ["f1": Data("one".utf8), "f2": Data("two\n".utf8), "f3": Data(large.utf8)])
        let session = try await session(connection)
        var loaded = Data()
        while let part = await session.detail("u1-results", offset: loaded.count), !part.isEmpty {
            #expect(part.count <= 524_288)
            loaded += part
        }
        #expect(loaded == Data("one\ntwo\n\(large)".utf8))
        #expect(await session.detail("u1-results", offset: 4)?.prefix(3) == Data("two".utf8))
        #expect(await session.detail("u2-results", offset: 0) == nil)
        #expect(await session.detail("u9-results", offset: 0) == nil)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func next() -> Int { lock.withLock { value += 1; return value } }
}

private extension ConversationView {
    func record(_ rowID: String) -> ConversationRecord? {
        for row in requests.flatMap(\.rows) where row.id == rowID {
            if case .message(let record) = row.content { return record }
        }
        return nil
    }
}

private extension ConversationSession {
    func waitForRow(_ id: String) async {
        while !Task.isCancelled, !view.requests.contains(where: { $0.rows.contains { $0.id == id } }) { await Task.yield() }
    }

    func waitForDelivery(_ delivery: ConversationMessage.Delivery, of id: String) async {
        while !Task.isCancelled {
            for row in view.requests.flatMap(\.rows) where row.id == id {
                if case .message(let record) = row.content, case .message(let message) = record.body, message.delivery == delivery { return }
            }
            await Task.yield()
        }
    }

    func waitForSequence(_ target: Int) async {
        while !Task.isCancelled, sequence < target { await Task.yield() }
    }
}
