#if os(macOS)
import AppKit
import GrafttyProtocol
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor
struct ConversationRowsTests {
    private func context(_ model: ConversationModel, open: ConversationOpenRows? = nil) -> ConversationRowContext {
        .init(model: model, open: open ?? .init(), agentName: "Claude", theme: .fallback, palette: .init(theme: .fallback),
              openTerminal: {})
    }

    private func model(_ sample: SampleConversation) async -> ConversationModel {
        let model = ConversationModel(client: sample.client())
        await model.open()
        return model
    }

    private func parts(_ model: ConversationModel, isOpen: Bool = false) -> [ConversationPart] {
        model.view.requests.flatMap { request in
            zip(request.rows, ConversationRowSetting.all(in: request)).flatMap { ConversationPart.parts(of: $0, setting: $1, isOpen: isOpen) }
        }
    }

    private func part(_ content: ConversationRow.Content) -> ConversationPart { ConversationPart.parts(of: .init(id: "r", content: content), isOpen: false)[0] }

    /// Hosts the view for a check of what it says, once `words` are there.
    private func whenItSays(_ words: String, _ view: some View, width: CGFloat = 600, _ check: @MainActor (NSView) async throws -> Void = { _ in }) async throws {
        let window = UnanimatedTestWindow(contentRect: .init(x: -10_000, y: -10_000, width: width, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }
        for _ in 0 ..< 200 where !accessibilityContainsText(words, in: host) {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(accessibilityContainsText(words, in: host))
        try await check(host)
    }

    @Test("""
    @spec CHAT-4.22: When someone opens a step, the application shall show its whole command without the shell around it, and its output.
    """)
    func opensAStepWhole() async throws {
        let command = (1 ... 200).map { "echo \($0)" }.joined(separator: "\n")
        let record = ConversationRecord(id: "s", actor: .agent, body: .step(.init(tool: "Bash", command: "/bin/zsh -lc '\(command)'", outputBytes: 9, state: .finished)))
        let open = ConversationOpenRows(), output = Data("first\nlast".utf8)
        open.toggleStep(record, in: "r#1") { id, offset in id == "s" ? output.dropFirst(offset).prefix(4) : nil }
        #expect(open.outputs["s"] == .loading)
        for _ in 0 ..< 200 where open.outputs["s"] == .loading { try await Task.sleep(for: .milliseconds(5)) }
        #expect(open.outputs["s"]?.copyText == "first\nlast")
        let pieces = ConversationPart.parts(of: .init(id: "r", content: .steps(.init(steps: [record]))), isOpen: true, outputs: open.outputs).compactMap(\.place.detail)
        let commands = pieces.compactMap { if case .command(let text) = $0 { text } else { nil } }
        #expect(commands.joined(separator: "\n") == command)
        open.toggleStep(record, in: "r#1") { _, _ in nil }
        #expect(open.outputs.isEmpty)
    }

    @Test func anOpenedStepLoadsItsOutputFromTheConversation() async throws {
        let model = ConversationModel(client: .init(open: { _ in .olderHost }, perform: { _ in .accepted }, detail: { id, offset in
            id == "s" ? Data("All passed".utf8).dropFirst(offset) : nil
        }))
        let record = ConversationRecord(id: "s", actor: .agent, body: .step(.init(tool: "Bash", summary: "Run the tests", outputBytes: 10, state: .finished)))
        let open = ConversationOpenRows(), row = ConversationRow(id: "r", content: .steps(.init(steps: [record])))
        let line = try #require(ConversationPart.parts(of: row, isOpen: true).dropFirst().first)
        try await whenItSays("Run the tests", ConversationRowView(part: line, context: context(model, open: open))) { host in
            #expect(accessibilityPress(label: "Run the tests", in: host))
            for _ in 0 ..< 200 where open.outputs["s"]?.copyText == nil { try await Task.sleep(for: .milliseconds(5)) }
            #expect(open.outputs["s"]?.copyText == "All passed")
        }
    }

    @Test func saysWhenOutputIsMissingOrCouldNotLoad() async throws {
        func output(bytes: Int) async throws -> ConversationStepOutput? {
            let open = ConversationOpenRows()
            open.toggleStep(.init(id: "s", actor: .agent, body: .step(.init(tool: "Bash", outputBytes: bytes, state: .finished))), in: "r") { _, _ in nil }
            for _ in 0 ..< 200 where open.outputs["s"] == .loading { try await Task.sleep(for: .milliseconds(5)) }
            return open.outputs["s"]
        }
        #expect(try await output(bytes: 12) == .missing)
        #expect(try await output(bytes: 0) == .text([]))
    }

    @Test func aFailedStepStartsWithTheReason() {
        let step = ConversationStep(tool: "Bash", command: "make", exitStatus: 2, state: .failed)
        let pieces = ConversationStepPiece.pieces(of: step, output: .text([.init(runs: [.init(text: "make: *** No rule")]), .init(runs: [.init(text: "other")])]))
        #expect(pieces.first == .reason(title: "Exit code 2", lines: ["make: *** No rule"]))
        #expect(pieces.dropFirst().first == .command("make"))
    }

    @Test("""
    @spec CHAT-4.23: When a step changed a file, the application shall show added lines in the green and removed lines in the red of the theme, each with its sign.
    """)
    func drawsChanges() async throws {
        let diff = "diff --git a/a.swift b/a.swift\n--- a/a.swift\n+++ b/a.swift\n@@ -1,3 +1,3 @@\n same\n-old\n--- dashes\n+new\n"
        let step = ConversationStep(tool: "Edit", paths: ["a.swift"], added: 1, removed: 2, state: .finished)
        guard case .diff(let lines) = ConversationStepOutput(Data(diff.utf8), of: step) else { Issue.record("Not a diff"); return }
        #expect(lines.map(\.kind) == [.heading, .heading, .same, .removed, .removed, .added])
        #expect(lines.map(\.text) == ["a.swift", "@@ -1,3 +1,3 @@", "same", "old", "-- dashes", "new"])

        for kind in [ConversationDiffLine.Kind.added, .removed] {
            let view = StepDetail(piece: .diff([.init(kind: kind, text: "■■■■■■■■")]), part: part(.unknown(kind: "")), context: context(.init(client: SampleConversation.ordinary.client())))
            try await whenItSays("■■■■■■■■", view) { host in
                let image = try picture(of: host)
                let green = count(in: image) { $0.greenComponent > $0.redComponent + 0.08 && $0.greenComponent > $0.blueComponent + 0.08 }
                let red = count(in: image) { $0.redComponent > $0.greenComponent + 0.15 && $0.redComponent > $0.blueComponent + 0.15 }
                #expect(kind == .added ? green > 50 && red == 0 : red > 50 && green == 0, "\(green) green, \(red) red")
            }
        }
    }

    private func picture(of host: NSView) throws -> NSBitmapImageRep {
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    private func count(in image: NSBitmapImageRep, where matches: (NSColor) -> Bool) -> Int {
        var count = 0
        for y in 0 ..< image.pixelsHigh {
            for x in 0 ..< image.pixelsWide {
                if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.9, matches(color) { count += 1 }
            }
        }
        return count
    }

    @Test func aDeletedFileHasItsName() {
        let diff = "diff --git a/old.swift b/old.swift\ndeleted file mode 100644\n--- a/old.swift\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\n"
        let output = ConversationStepOutput(Data(diff.utf8), of: .init(tool: "Bash", state: .finished))
        #expect(output == .diff([.init(kind: .heading, text: "old.swift"), .init(kind: .heading, text: "@@ -1 +0,0 @@"), .init(kind: .removed, text: "gone")]))
    }

    @Test func aChangeWithoutLinesIsShownAsItCame() {
        let diff = "diff --git a/a.png b/b.png\nsimilarity index 100%\nrename from a.png\nrename to b.png"
        #expect(ConversationStepOutput(Data(diff.utf8), of: .init(tool: "Bash", state: .finished)).copyText == diff)
    }

    @Test func filesPutTogetherWithoutGitsLineKeepTheirNames() {
        let diff = "--- a/a.swift\n+++ b/a.swift\n@@ -1 +1 @@\n-x\n+y\n--- a/b.swift\n+++ b/b.swift\n@@ -1 +1 @@\n-x\n+y"
        #expect(ConversationDiffLine.lines(diff).filter { $0.kind == .heading }.map(\.text) == ["a.swift", "@@ -1 +1 @@", "b.swift", "@@ -1 +1 @@"])
    }

    @Test func aNewFileAmongChangesKeepsItsWholeText() {
        let diff = "--- a/a.swift\n+++ b/a.swift\n@@ -1,2 +1,2 @@\n same\n-x\n+y\n--- a/new.md\n+++ b/new.md\nTitle\n  indented\n- item\n--- a/b.swift\n+++ b/b.swift\n@@ -1 +1 @@\n-x\n+y"
        let lines = ConversationDiffLine.lines(diff)
        #expect(lines.filter { $0.kind == .heading }.map(\.text) == ["a.swift", "@@ -1,2 +1,2 @@", "new.md", "b.swift", "@@ -1 +1 @@"])
        #expect(lines.filter { $0.kind == .same }.map(\.text) == ["same", "Title", "  indented", "- item"])
    }

    @Test func theMarkOfAShortenedChangeStays() {
        #expect(ConversationDiffLine.lines(" same\n-old\n…\n+new").map(\.text) == ["same", "old", "…", "new"])
    }

    @Test func aChangedFileIsNamedOnce() {
        let step = ConversationStep(tool: "Edit", paths: ["a.swift"], added: 1, state: .finished)
        let pieces = ConversationStepPiece.pieces(of: step, output: .diff([.init(kind: .heading, text: "a.swift"), .init(kind: .added, text: "new")]))
        #expect(pieces == [.diff([.init(kind: .heading, text: "a.swift"), .init(kind: .added, text: "new")])])
    }

    @Test func whoAndWhenStandsAboveTheEndOfTheUsersBubble() async throws {
        let record = ConversationRecord(id: "r", actor: .user, at: .now, body: .message(.init(text: "Hello")))
        let view = ConversationRowView(part: part(.message(record)), context: context(.init(client: SampleConversation.ordinary.client())))
        try await whenItSays("You · ", view) { host in
            let image = try picture(of: host), scale = CGFloat(image.pixelsWide) / host.bounds.width
            func end(_ rows: Range<Int>) -> Int? {
                (0 ..< image.pixelsWide).last { x in rows.contains { (image.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.3 } }
            }
            let top = try #require((0 ..< image.pixelsHigh).first { y in (0 ..< image.pixelsWide).contains { (image.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.3 } })
            let sender = try #require(end(top ..< top + Int(10 * scale))), bubble = try #require(end(0 ..< image.pixelsHigh))
            #expect(abs(CGFloat(bubble - sender)) / scale < 4)
        }
    }

    @Test("""
    @spec CHAT-4.24: If text has no place to wrap, or a table has many columns, then the application shall keep the row within the width of the conversation.
    """, arguments: [320, 720] as [CGFloat])
    func staysWithinTheWidth(width: CGFloat) async {
        let model = await model(.huge), context = context(model)
        let parts = parts(model, isOpen: true)
        #expect(parts.count > 15)
        for part in parts {
            let host = NSHostingController(rootView: ConversationRowView(part: part, context: context).fixedSize(horizontal: false, vertical: true))
            let size = host.sizeThatFits(in: .init(width: width, height: 0))
            #expect(size.width <= width, "\(part.id)")
            #expect(size.height > 0, "\(part.id)")
        }
    }

    @Test("""
    @spec CHAT-4.27: When VoiceOver reads a message that is drawn in parts, the application shall say who sent it and when only once.
    """)
    func saysTheSenderOnce() async throws {
        let text = (0 ..< 30).map { "Paragraph \($0) " + String(repeating: "word ", count: 60) }.joined(separator: "\n\n")
        let record = ConversationRecord(id: "m", actor: .agent, at: .now, body: .message(.init(text: text)))
        let parts = ConversationPart.parts(of: .init(id: "m", content: .message(record)), isOpen: false)
        #expect(parts.count > 2)
        let spoken = parts.map { ConversationSpokenText.text($0, agentName: "Claude") }
        #expect(spoken.filter { $0.contains("Claude") }.count == 1)
        #expect(spoken[0].hasPrefix("Claude · "))
        let context = context(.init(client: SampleConversation.ordinary.client()))
        try await whenItSays("Claude · ", ConversationRowView(part: parts[0], context: context))
        try await whenItSays("word word", ConversationRowView(part: parts[1], context: context)) { #expect(!accessibilityContainsText("Claude · ", in: $0)) }
    }

    @Test func aStepsLineSaysWhetherItIsOpen() async throws {
        let open = ConversationOpenRows()
        let steps = part(.steps(.init(steps: [.init(id: "s", actor: .agent, body: .step(.init(tool: "Bash", state: .finished)))], changedFiles: 2)))
        let view = ConversationRowView(part: steps, context: context(.init(client: SampleConversation.ordinary.client()), open: open))
        try await whenItSays("1 step · changed 2 files", view) { #expect(accessibilityContainsText("Closed", in: $0)) }
        open.toggle("r", in: "r")
        try await whenItSays("Open", view) { #expect(!accessibilityContainsText("Closed", in: $0)) }
    }

    @Test("""
    @spec CHAT-4.28: If a conversation has an entry of a kind this version does not know, then the application shall say so in its place and offer the terminal.
    """)
    func offersTheTerminalForTheUnknown() async throws {
        try await whenItSays("Something Chat can’t show yet", ConversationRowView(part: part(.unknown(kind: "hologram")), context: context(.init(client: SampleConversation.ordinary.client())))) {
            #expect(accessibilityContainsText("Open the terminal", in: $0))
            #expect(!accessibilityContainsText("hologram", in: $0))
        }
    }

    @Test("""
    @spec CHAT-4.29: While a question is open, the application shall show only its place in the conversation, and afterwards the question with its answer or why it has none.
    """, arguments: [
        (ConversationAsk.State.open, "Asked you", false), (.answered(summary: "Merge"), "Merge", true),
        (.withdrawn, "No longer needed", true), (.interrupted, "Stopped before you answered", true),
    ])
    func showsWhatBecameOfAQuestion(state: ConversationAsk.State, words: String, showsQuestion: Bool) async throws {
        let ask = ConversationAsk(kind: .question, state: state, why: "The order matters.", questions: [.init(id: "q", text: "Ship it now?")])
        let row = part(.ask(.init(id: "r", actor: .agent, body: .ask(ask))))
        try await whenItSays(words, ConversationRowView(part: row, context: context(.init(client: SampleConversation.ordinary.client())))) {
            #expect(accessibilityContainsText("Ship it now?", in: $0) == showsQuestion)
            #expect(accessibilityContainsText("The order matters.", in: $0) == showsQuestion)
        }
        #expect(ConversationSpokenText.text(row, agentName: "Claude").contains(words))
    }

    @Test("""
    @spec CHAT-4.30: When a message of the user has not reached the agent, the application shall say what became of it and offer only what is safe.
    """)
    func saysWhatBecameOfAMessage() {
        func words(_ delivery: ConversationMessage.Delivery, next: Bool = false, working: Bool = true) -> (String, [ConversationDeliveryText.Action])? {
            ConversationDeliveryText.words(.init(text: "Hi", delivery: delivery, startsNextTurn: next), isWorking: working).map { ($0.text, $0.actions) }
        }
        #expect(words(.queued)?.1 == [.edit, .takeBack])
        #expect(words(.queued, next: true)?.0 == "Waits for the next turn")
        #expect(words(.failed(retrySafe: true))?.1 == [.sendAgain])
        #expect(words(.failed(retrySafe: false))?.1 == [])
        #expect(words(.seen)?.0 == "Seen")
        #expect(words(.seen, working: false) == nil)
    }

    private func delivered(_ delivery: ConversationMessage.Delivery, own: Bool = true, working: Bool = true, attachments: [String] = []) -> (text: String, actions: [ConversationDeliveryText.Action])? {
        ConversationDeliveryText.words(.init(text: "Hi", delivery: delivery, attachments: attachments), isOwn: own, isWorking: working)
    }

    @Test("""
    @spec CHAT-4.37: While a message waits until the user sends it, the application shall show all of its text and the names of its files, and offer to send it only if the user wrote it and nothing blocks that.
    """)
    func showsAllOfAHeldMessage() async throws {
        for own in [true, false] {
            #expect(delivered(.held(blocked: nil), own: own)?.text == "Not sent yet")
            #expect(delivered(.held(blocked: nil), own: own)?.actions == (own ? [.send, .takeBack] : [.takeBack]))
            #expect(delivered(.held(blocked: "It had a screenshot."), own: own)?.text == "Not sent. It had a screenshot.")
            #expect(delivered(.held(blocked: "It had a screenshot."), own: own)?.actions == [.takeBack])
        }
        let sent = Sent(), model = ConversationModel(client: .init(open: { _ in .olderHost }, perform: { await sent.take($0) }))
        let text = (1 ... 40).map { "line \($0)" }.joined(separator: "\n")
        for actor in [ConversationActor.user, .peer(name: "api")] {
            let record = ConversationRecord(id: "r", actor: actor, body: .message(.init(text: text, delivery: .held(blocked: nil), attachments: ["plan.md", "Image"])))
            let row = part(.message(record))
            #expect(ConversationSpokenText.text(row, agentName: "Claude").contains("plan.md"))
            #expect(ConversationSpokenText.text(row, agentName: "Claude").contains("Not sent yet"))
            try await whenItSays("Not sent yet", ConversationRowView(part: row, context: context(model))) { host in
                #expect(accessibilityContainsText("line 40", in: host))
                #expect(!accessibilityContainsText("Show more", in: host))
                #expect(accessibilityContainsText("plan.md", in: host))
                #expect(accessibilityContainsText("Image", in: host))
                guard actor == .user else {
                    #expect(!accessibilityPress(label: "Send", in: host), "Only text that the user wrote can be released")
                    return
                }
                #expect(accessibilityPress(label: "Send", in: host))
                for _ in 0 ..< 200 where await sent.commands.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
                #expect(await sent.commands == [.send(id: "r", text: text, files: [], images: [], afterThisTurn: false)])
            }
        }
    }

    @Test("""
    @spec CHAT-4.49: While a message waits for a usage limit to reset, the application shall say until when it waits, with the day if that is not today, and offer to take it back, and to send it now if the user wrote it and nothing blocks that. Once that time has passed, it shall say that the message is not sent.
    """)
    func saysUntilWhenAMessageWaits() {
        let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3_600), soon = now.addingTimeInterval(3_600), later = now.addingTimeInterval(3 * 86_400)
        func words(_ until: Date, own: Bool = true, blocked: String? = nil, at now: Date) -> (text: String, actions: [ConversationDeliveryText.Action])? {
            ConversationDeliveryText.words(.init(text: "Hi", delivery: .held(blocked: blocked), waitsUntil: until), isOwn: own, isWorking: false, now: now)
        }
        let time = soon.formatted(date: .omitted, time: .shortened)
        #expect(words(soon, at: now)?.text == "Waits until \(time)")
        #expect(words(soon, at: now)?.actions == [.send, .takeBack])
        #expect(words(soon, own: false, at: now)?.text == "Waits until \(time)")
        #expect(words(soon, own: false, at: now)?.actions == [.takeBack])
        #expect(words(later, at: now)?.text == "Waits until \(later.formatted(.dateTime.month().day())) at \(later.formatted(date: .omitted, time: .shortened))")
        #expect(words(soon, at: soon)?.text == "Not sent yet")
        #expect(words(soon, at: later)?.text == "Not sent yet")
        let blocked = "This came from another agent."
        for own in [true, false] {
            #expect(words(soon, own: own, blocked: blocked, at: now)?.text == "Waits until \(time)", "It goes out at the reset, also when the user can't send it")
            #expect(words(soon, own: own, blocked: blocked, at: now)?.actions == [.takeBack])
            #expect(words(soon, own: own, blocked: blocked, at: soon)?.text == "Not sent. \(blocked)")
        }
    }

    private func waiting(until date: Date) -> ConversationPart {
        part(.message(.init(id: "r", actor: .user, body: .message(.init(text: "Then update the docs", delivery: .held(blocked: nil), waitsUntil: date)))))
    }

    @Test func aWaitingMessageCanBeSentNowOrTakenBack() async throws {
        let row = waiting(until: .distantFuture)
        #expect(ConversationSpokenText.text(row, agentName: "Claude").contains("Waits until"))
        let commands: [(String, ConversationCommand)] = [
            ("Send", .send(id: "r", text: "Then update the docs", files: [], images: [], afterThisTurn: false)), ("Take back", .takeBack(id: "r")),
        ]
        for (label, command) in commands {
            let sent = Sent(), model = ConversationModel(client: .init(open: { _ in .olderHost }, perform: { await sent.take($0) }))
            try await whenItSays("Waits until", ConversationRowView(part: row, context: context(model))) { host in
                #expect(accessibilityPress(label: label, in: host))
                #expect(await looksUntil { await !sent.commands.isEmpty })
                #expect(await sent.commands == [command])
            }
        }
    }

    @Test func aNarrowListKeepsTheTimeOfAWaitingMessageInOnePiece() async throws {
        let until = Calendar.current.startOfDay(for: Date()).addingTimeInterval(4 * 86_400 - 60), context = context(.init(client: SampleConversation.ordinary.client()))
        let window = UnanimatedTestWindow(contentRect: .init(x: -10_000, y: -10_000, width: 180, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let list = ConversationListView(motion: .init(duration: 0.2, longJump: 400))
        list.frame = window.contentView!.bounds
        list.engine.render = { AnyView(ConversationRowView(part: $0, context: context).environment(\.accessibilityEnabled, true)) }
        window.contentView!.addSubview(list)
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }
        list.engine.show([waiting(until: until)])
        #expect(await looksUntil(atMost: 200) {
            list.layoutSubtreeIfNeeded()
            return accessibilityFrame(ofText: "Waits until", in: list) != nil
        })
        let time = NSAttributedString(string: until.formatted(date: .omitted, time: .shortened), attributes: [.font: NSFont.systemFont(ofSize: ConversationMetrics.mac.small.size)])
        let words = try #require(accessibilityFrame(ofText: "Waits until", in: list))
        #expect(words.width >= time.size().width)
        let send = try #require(accessibilityFrame(ofText: "Send", in: list)), takeBack = try #require(accessibilityFrame(ofText: "Take back", in: list))
        #expect(!words.intersects(send) && send.midY == takeBack.midY && send.maxX < takeBack.minX)
    }

    @Test func aWaitingMessageChangesItsWordsWhenTheTimeHasPassed() async throws {
        let model = ConversationModel(client: SampleConversation.ordinary.client()), until = Date().addingTimeInterval(2)
        try await whenItSays("Then update the docs", ConversationRowView(part: waiting(until: until), context: context(model))) { host in
            #expect(await looksUntil {
                host.layoutSubtreeIfNeeded()
                return accessibilityContainsText("Not sent yet", in: host)
            })
            #expect(Date() >= until)
            #expect(!accessibilityContainsText("Waits until", in: host))
        }
    }

    private actor Sent {
        private(set) var commands: [ConversationCommand] = []
        func take(_ command: ConversationCommand) -> ConversationOutcome { commands.append(command); return .accepted }
    }

    @Test func aMessageOfSomeoneElseSaysOnlyWhatWentWrong() {
        #expect(delivered(.failed(retrySafe: true), own: false)?.text == "Not sent.")
        #expect(delivered(.failed(retrySafe: true), own: false)?.actions == [], "Sending it again would make it the user's")
        #expect(delivered(.uncertain, own: false)?.text == "It’s not known whether this message arrived.")
        for delivery in [ConversationMessage.Delivery.sending, .queued, .sent, .seen] { #expect(delivered(delivery, own: false) == nil) }
    }

    @Test("""
    @spec CHAT-4.38: If a message with files was not sent and is safe to send again, or is taken back to edit it, then the application shall say that the files must be attached again.
    """)
    func neverDropsFilesSilently() async throws {
        let failed = delivered(.failed(retrySafe: true), attachments: ["plan.md"])
        #expect(failed?.text == "Not sent. Attach the files again to send it.")
        #expect(failed?.actions == [.editCopy])

        let sent = Sent(), model = ConversationModel(client: .init(open: { _ in .olderHost }, perform: { await sent.take($0) }))
        func row(_ delivery: ConversationMessage.Delivery) -> some View {
            ConversationRowView(part: part(.message(.init(id: "r", actor: .user, body: .message(.init(text: "Read it", delivery: delivery, attachments: ["plan.md"]))))), context: context(model))
        }
        try await whenItSays("Attach the files again", row(.failed(retrySafe: true))) { host in
            #expect(accessibilityPress(label: "Edit", in: host))
            #expect(accessibilityPress(label: "Edit", in: host))
            #expect(model.draft.text == "Read it")
            model.draft.text += "\nand answer"
            #expect(accessibilityPress(label: "Edit", in: host))
            #expect(model.draft.text == "Read it\nand answer")
            #expect(await sent.commands.isEmpty)
        }
        model.draft.text = ""
        try await whenItSays("Queued", row(.queued)) { host in
            #expect(accessibilityPress(label: "Edit", in: host))
            for _ in 0 ..< 200 where !accessibilityContainsText("You’ll have to attach the files again.", in: host) {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(accessibilityContainsText("You’ll have to attach the files again.", in: host))
            #expect(await sent.commands.isEmpty)
            #expect(accessibilityPress(label: "Edit anyway", in: host))
            for _ in 0 ..< 200 where model.draft.text.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await sent.commands == [.takeBack(id: "r")])
            #expect(model.draft.text == "Read it")
        }
    }

    @Test("""
    @spec CHAT-4.46: If it is not known whether a message of the user arrived, then the application shall say that it may arrive twice and offer to send it again as a new message, which arrives once however often and wherever they choose that.
    """)
    func sendsAnUncertainMessageAgainAsANewOne() async throws {
        let sent = Sent(), model = ConversationModel(client: .init(open: { _ in .olderHost }, perform: { await sent.take($0) }))
        func row(_ id: String) -> ConversationRowView {
            .init(part: part(.message(.init(id: id, actor: .user, body: .message(.init(text: "Hi", delivery: .uncertain, startsNextTurn: true))))), context: context(model))
        }
        func press(_ id: String) async throws {
            try await whenItSays("it may arrive twice", row(id)) { host in
                #expect(accessibilityPress(label: "Send again", in: host))
                for _ in 0 ..< 200 where !accessibilityContainsText("Sent again.", in: host) {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(accessibilityContainsText("Sent again.", in: host))
                #expect(!accessibilityPress(label: "Send again", in: host))
            }
        }
        for id in ["r", "r", "s"] { try await press(id) }
        let first = try #require(await sent.commands.first)
        guard case .send(let id, "Hi", [], [], true) = first else { Issue.record("\(first)"); return }
        #expect(id != "r")
        #expect(UUID(uuidString: id) != nil, "Claude takes no other kind of ID")
        #expect(id == id.lowercased(), "Claude reports it in lowercase")
        #expect(await sent.commands.dropLast() == [first, first], "The host delivers one ID once")
        #expect(await sent.commands.count == 3)
        #expect(await sent.commands.last != first)
    }

    @Test func anUncertainMessageWithFilesNeedsThemAttachedAgain() {
        #expect(delivered(.uncertain)?.text == "It’s not known whether this message arrived. If you send it again, it may arrive twice.")
        #expect(delivered(.uncertain, attachments: ["plan.md"])?.text == "It’s not known whether this message arrived. If you attach the files again and send it, it may arrive twice.")
        #expect(delivered(.uncertain, attachments: ["plan.md"])?.actions == [.editCopy])
        #expect(delivered(.uncertain, own: false)?.actions == [])
    }

    @Test func aMessageOfOnlyFilesHasNoTextToEditOrSay() {
        let message = ConversationMessage(text: "", delivery: .failed(retrySafe: true), attachments: ["plan.md"])
        #expect(ConversationDeliveryText.words(message, isWorking: false)?.actions == [])
        let row = part(.message(.init(id: "r", actor: .user, body: .message(message))))
        #expect(ConversationSpokenText.text(row, agentName: "Claude") == "You. plan.md. Not sent. Attach the files again to send it.")
    }

    @Test func anEmptyCommandIsNotSpoken() {
        let row = part(.ask(.init(id: "r", actor: .agent, body: .ask(.init(kind: .approval, state: .answered(summary: "Approved"), why: "", command: "")))))
        #expect(ConversationSpokenText.text(row, agentName: "Claude") == "Permission request. Approved")
    }

    @Test func voiceOverSaysThatAnAnswerWasCutOff() {
        var setting = ConversationRowSetting()
        setting.wasCutOff = true
        let text = (0 ..< 30).map { "Paragraph \($0) " + String(repeating: "word ", count: 60) }.joined(separator: "\n\n")
        let record = ConversationRecord(id: "m", actor: .agent, body: .message(.init(text: text, isComplete: false)))
        let spoken = ConversationPart.parts(of: .init(id: "m", content: .message(record)), setting: setting, isOpen: false).map { ConversationSpokenText.text($0, agentName: "Claude") }
        #expect(spoken.count > 2)
        #expect(spoken.map { $0.hasSuffix("This answer was cut off.") } == spoken.indices.map { $0 == spoken.count - 1 })
    }

    @Test("""
    @spec CHAT-4.39: When an approval was answered, the application shall show what it was for: the command, the reason or the names of the changed files, and otherwise that it was a request for permission.
    """, arguments: [
        ("diff --git a/a.swift b/a.swift\n--- a/a.swift\n+++ b/a.swift\n@@ -1 +1 @@\n-x\n+y\ndiff --git a/old.png b/new.png\nsimilarity index 100%\nrename from old.png\nrename to new.png\ndiff --git a/b.bin b/b.bin\nBinary files a/b.bin and b/b.bin differ", nil, ["a.swift", "new.png", "b.bin"]),
        ("--- a/gone.swift\n+++ /dev/null\n@@ -1 +0,0 @@\n-x", nil, ["gone.swift"]),
        ("--- a/a.swift\n+++ b/a.swift\n@@ -1 +1 @@\n-x\n+y\n--- a/b.swift\n+++ b/b.swift\n@@ -1,2 +1 @@\n-x\n y", nil, ["a.swift", "b.swift"]),
        ("--- a/new.swift\n+++ b/new.swift\nlet x = 1\n--- a/other.swift\n+++ b/other.swift\nlet y = 1", nil, ["new.swift", "other.swift"]),
        ("--- a/q.sql\n+++ b/q.sql\n@@ -1 +1 @@\n--- old\n+++ new", nil, ["q.sql"]),
        ("diff --git a/a.bat b/a.bat\n--- a/a.bat\n+++ b/a.bat\n@@ -1 +1 @@\n-x\r\n+y\r\ndiff --git a/b.bin b/b.bin\nBinary files a/b.bin and b/b.bin differ", nil, ["a.bat", "b.bin"]),
        ("--- a/my file.swift\t\n+++ b/my file.swift\t\n@@ -1 +1 @@\n-x\n+y\n--- a/my file.swift\t\n+++ b/my file.swift\t\n@@ -9 +9 @@\n-x\n+y", nil, ["my file.swift"]),
        (nil, nil, ["Permission request"]), ("", nil, ["Permission request"]), (nil, "", ["Permission request"]), (nil, "make", []),
    ] as [(String?, String?, [String])])
    func saysWhatAnApprovalWasFor(diff: String?, command: String?, words: [String]) {
        let ask = ConversationAsk(kind: .approval, state: .answered(summary: "Approved"), command: command, diff: diff)
        #expect(ConversationAskText.questions(ask) == words)
    }

    @Test("""
    @spec CHAT-4.41: While the steps are open, the application shall say which of them the agent's own reviewer approved without the user.
    """)
    func saysWhoApprovedAStep() async throws {
        let record = ConversationRecord(id: "s", actor: .agent, body: .step(.init(tool: "Bash", command: "make", state: .finished, approvedBy: "Auto-review")))
        let parts = ConversationPart.parts(of: .init(id: "r", content: .steps(.init(steps: [record]))), isOpen: true)
        let context = context(.init(client: SampleConversation.ordinary.client()))
        try await whenItSays("Approved by Auto-review, not by you", ConversationRowView(part: parts[1], context: context))
        #expect(ConversationSpokenText.text(parts[1], agentName: "Claude").contains("Approved by Auto-review, not by you"))
        #expect(!ConversationSpokenText.text(parts[0], agentName: "Claude").contains("Approved"))
    }

    @Test func aSecondTryReplacesWhatTheFirstOneSaid() async throws {
        let attempts = Attempts()
        let model = ConversationModel(client: .init(open: { _ in .olderHost }, perform: { _ in await attempts.next() }))
        let record = ConversationRecord(id: "r", actor: .user, body: .message(.init(text: "Hi", delivery: .failed(retrySafe: true))))
        try await whenItSays("Send again", ConversationRowView(part: part(.message(record)), context: context(model))) { host in
            #expect(accessibilityPress(label: "Send again", in: host))
            #expect(accessibilityPress(label: "Send again", in: host))
            @MainActor func waits(for words: String, isShown: Bool) async throws {
                for _ in 0 ..< 200 where accessibilityContainsText(words, in: host) != isShown {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(accessibilityContainsText(words, in: host) == isShown)
            }
            try await waits(for: "Not now.", isShown: true)
            #expect(await attempts.count == 1, "The second press came before the answer")
            #expect(accessibilityPress(label: "Send again", in: host))
            try await waits(for: "Not now.", isShown: false)
        }
    }

    private actor Attempts {
        private(set) var count = 0
        func next() async -> ConversationOutcome {
            count += 1
            let isFirst = count == 1
            try? await Task.sleep(for: .milliseconds(50))
            return isFirst ? .refused("Not now.") : .accepted
        }
    }

    @Test("""
    @spec CHAT-4.31: When someone copies a message, the application shall copy all of it, also when it is drawn in parts.
    """)
    func copiesTheWholeMessage() async throws {
        let model = await model(.huge), open = ConversationOpenRows()
        let host = NSHostingView(rootView: ConversationList(model: model, open: open) { part, _ in AnyView(Text(part.id)) })
        host.frame = .init(x: 0, y: 0, width: 600, height: 800)
        host.layoutSubtreeIfNeeded()
        let split = try #require(parts(model).first { $0.place.index > 0 }?.place.rowID)
        let whole = try #require(model.view.requests.flatMap(\.rows).first { $0.id == split })
        guard case .message(let record) = whole.content, case .message(let message) = record.body else { Issue.record("Not a message"); return }
        #expect(open.wholeText(of: split) == message.text)
    }

    @Test func rowsKnowWhatIsAroundThem() {
        func at(_ seconds: Double) -> Date { .init(timeIntervalSinceReferenceDate: seconds) }
        func message(_ id: String, _ actor: ConversationActor, _ seconds: Double, complete: Bool = true) -> ConversationRow {
            .init(id: id, content: .message(.init(id: id, actor: actor, at: at(seconds), body: .message(.init(text: id, isComplete: complete)))))
        }
        let current = ConversationRow(id: "s", content: .steps(.init(steps: [.init(id: "s", actor: .agent, at: at(9), body: .step(.init(tool: "Bash", state: .running)))], isCurrent: true)))
        var request = ConversationRequest(id: "r", state: .working, origin: .user, rows: [message("a", .user, 1), message("b", .agent, 2, complete: false), message("c", .user, 3), current])
        let working = ConversationRowSetting.all(in: request)
        #expect(working.map(\.next) == [.other, .added, .steps, .other])
        #expect(working.map(\.isAdded) == [false, false, true, false])
        #expect(working[3].workingSince == at(3))
        #expect(!working[1].wasCutOff)
        request.state = .needsYou
        #expect(!ConversationRowSetting.all(in: request)[1].wasCutOff, "Another part of the work asks")
        request.state = .stopped
        #expect(ConversationRowSetting.all(in: request)[1].wasCutOff)
    }
}
#endif
