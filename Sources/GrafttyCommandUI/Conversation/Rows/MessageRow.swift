import CryptoKit
import GrafttyProtocol
import SwiftUI

struct MessageRow: View {
    let record: ConversationRecord
    let message: ConversationMessage
    let part: ConversationPart
    let context: ConversationRowContext

    var body: some View {
        if record.actor == .user { UserMessage(record: record, message: message, part: part, context: context) } else { said }
    }

    private var said: some View {
        VStack(alignment: .leading, spacing: 0) {
            if part.place.index == 0 { SenderLine(text: ConversationSpokenText.sender(record, in: part, agentName: context.agentName), part: part, context: context) }
            ConversationMarkdownView(text: message.text, part: part, context: context)
            if part.place.isLast { AttachmentNames(names: message.attachments, context: context).foregroundStyle(context.palette.text) }
            if part.place.isLast, part.setting.wasCutOff {
                Text(ConversationSpokenText.cutOff).conversationText(context.metrics.small).foregroundStyle(context.palette.quiet)
                    .padding(.top, ConversationMetrics.spaceBeforeList)
            }
            if part.place.isLast { DeliveryLine(record: record, message: message, isWorking: part.setting.isWorking, context: context) }
        }
        .contextMenu { CopyMessage(part: part, context: context) }
    }
}

/// Who and when, with Copy beside it under the pointer.
private struct SenderLine: View {
    let text: String
    let part: ConversationPart
    let context: ConversationRowContext
    var isTrailing = false
    @State private var isHovered = false

    @ViewBuilder private var copy: some View {
        #if os(macOS)
        CopyMessage(part: part, context: context).buttonStyle(ConversationLinkStyle(context: context)).opacity(isHovered ? 1 : 0)
        #endif
    }

    var body: some View {
        HStack(spacing: ConversationMetrics.linkSpacing) {
            if isTrailing { copy }
            Text(text).conversationText(context.metrics.small).foregroundStyle(context.palette.quiet)
            if !isTrailing { copy }
        }
        .padding(.bottom, ConversationMetrics.spaceAfterName)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}

private struct CopyMessage: View {
    let part: ConversationPart
    let context: ConversationRowContext
    var body: some View {
        Button("Copy Message") { context.open.wholeText(of: part.place.rowID).map(ConversationClipboard.copy) }
    }
}

private struct UserMessage: View {
    let record: ConversationRecord
    let message: ConversationMessage
    let part: ConversationPart
    let context: ConversationRowContext

    var body: some View {
        let beginning = message.isHeld ? nil : ConversationOwnText.beginning(of: message.text), isOpen = context.open.ids.contains(part.id)
        VStack(alignment: .trailing, spacing: 0) {
            SenderLine(text: ConversationSpokenText.sender(record, in: part, agentName: context.agentName), part: part, context: context, isTrailing: true)
            ConversationBubble(context: context, isMarked: context.isMarked(part)) {
                let shown = isOpen ? message.text : beginning ?? message.text
                let text = Text(verbatim: shown).conversationText(context.metrics.body)
                if shown.isEmpty { EmptyView() } else if shown.utf16.count > ConversationMetrics.longestLine { text } else { text.textSelection(.enabled) }
                if beginning != nil {
                    Button(isOpen ? "Show less" : "Show more") { context.open.toggle(part.id, in: part.id) }
                        .buttonStyle(.plain)
                        .conversationText(context.metrics.small, weight: ConversationMetrics.strong)
                        .padding(.top, ConversationMetrics.spaceBeforeList)
                        .contentShape(Rectangle().inset(by: -ConversationMetrics.touchMargin))
                }
                AttachmentNames(names: message.attachments, context: context)
            }
            .contextMenu { CopyMessage(part: part, context: context) }
            DeliveryLine(record: record, message: message, isWorking: part.setting.isWorking, context: context)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private extension ConversationMessage {
    var isHeld: Bool { if case .held = delivery { true } else { false } }
}

private struct AttachmentNames: View {
    let names: [String]
    let context: ConversationRowContext

    var body: some View {
        ForEach(names.indices, id: \.self) { index in
            Label { Text(verbatim: names[index]) } icon: { Image(systemName: "paperclip").accessibilityHidden(true) }
                .conversationText(context.metrics.small)
                .padding(.top, ConversationMetrics.spaceBeforeList)
        }
    }
}

/// The user's own words.
struct ConversationBubble<Content: View>: View {
    let context: ConversationRowContext
    var isMarked = false
    @ViewBuilder let content: Content

    private var shape: UnevenRoundedRectangle {
        .init(topLeadingRadius: context.metrics.bubbleRadius, bottomLeadingRadius: context.metrics.bubbleRadius,
              bottomTrailingRadius: context.metrics.bubbleTailRadius, topTrailingRadius: context.metrics.bubbleRadius)
    }

    var body: some View {
        TrailingFraction(fraction: ConversationMetrics.bubbleWidthFraction) {
            VStack(alignment: .leading, spacing: 0) { content }
                // The palette keeps this color readable on the background, and so the other way round.
                .foregroundStyle(context.theme.background)
                .padding(ConversationMetrics.bubblePadding)
                .background(context.palette.yours, in: shape)
                .overlay { if isMarked { shape.stroke(context.palette.text, lineWidth: ConversationMetrics.markOutline) } }
        }
    }
}

private struct TrailingFraction: Layout {
    let fraction: CGFloat

    private func size(_ view: LayoutSubview, in width: CGFloat) -> CGSize { view.sizeThatFits(.init(width: width * fraction, height: nil)) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        return .init(width: width, height: subviews.first.map { size($0, in: width).height } ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        view.place(at: .init(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing, proposal: .init(size(view, in: bounds.width)))
    }
}

/// What became of a message.
enum ConversationDeliveryText {
    enum Action: Equatable { case edit, editCopy, takeBack, send, sendAgain, sendAsNew }

    /// Nil when there is nothing to say any more.
    static func words(_ message: ConversationMessage, isOwn: Bool = true, isWorking: Bool, now: Date = Date()) -> (text: String, actions: [Action])? {
        guard let delivery = message.delivery else { return nil }
        switch delivery {
        case .held(nil):
            let wait = message.waitsUntil.flatMap { $0 > now ? "Waits until \(ConversationTime.name($0, now: now))" : nil }
            return (wait ?? "Not sent yet", isOwn ? [.send, .takeBack] : [.takeBack])
        case .held(let reason?): return ("Not sent. \(reason)", [.takeBack])
        case .uncertain where !isOwn: return ("It’s not known whether this message arrived.", [])
        case .failed where !isOwn: return ("Not sent.", [])
        default: return isOwn ? ownWords(message, delivery, isWorking: isWorking) : nil
        }
    }

    private static func ownWords(_ message: ConversationMessage, _ delivery: ConversationMessage.Delivery, isWorking: Bool) -> (text: String, actions: [Action])? {
        switch delivery {
        case .sending: ("Sending…", [])
        case .queued: (message.startsNextTurn ? "Waits for the next turn" : "Queued", [.edit, .takeBack])
        case .sent: isWorking ? ("Sent", []) : nil
        case .seen: isWorking ? ("Seen", []) : nil
        case .failed(retrySafe: false): ("Not sent.", [])
        case .failed where !message.attachments.isEmpty: ("Not sent. Attach the files again to send it.", message.text.isEmpty ? [] : [.editCopy])
        case .failed: ("Not sent. It’s safe to send again.", [.sendAgain])
        case .uncertain where !message.attachments.isEmpty:
            ("It’s not known whether this message arrived. If you attach the files again and send it, it may arrive twice.", message.text.isEmpty ? [] : [.editCopy])
        case .uncertain: ("It’s not known whether this message arrived. If you send it again, it may arrive twice.", [.sendAsNew])
        case .held, .unknown: nil
        }
    }
}

private struct DeliveryLine: View {
    let record: ConversationRecord
    let message: ConversationMessage
    let isWorking: Bool
    let context: ConversationRowContext
    @State private var commands = ConversationRowCommands()
    @State private var warnsOfFiles = false
    @State private var wasSentAsNew = false
    @State private var clock = Date.distantPast

    private var isOwn: Bool { record.actor == .user }

    var body: some View {
        if let (text, actions) = ConversationDeliveryText.words(message, isOwn: isOwn, isWorking: isWorking, now: max(clock, Date())) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: ConversationMetrics.linkSpacing) { words(text); buttons(actions) }
                VStack(alignment: isOwn ? .trailing : .leading, spacing: ConversationMetrics.linkSpacing) {
                    words(text)
                    if warnsOfFiles || !actions.isEmpty { HStack(spacing: ConversationMetrics.linkSpacing) { buttons(actions) } }
                }
            }
            .multilineTextAlignment(isOwn ? .trailing : .leading)
            .buttonStyle(ConversationLinkStyle(context: context))
            .padding(.top, ConversationMetrics.spaceBeforeList)
            .task(id: message.waitsUntil) {
                guard let until = message.waitsUntil else { return }
                await ConversationTime.wait(until: until)
                clock = Date()
            }
            .onChange(of: message.delivery) { commands.forget(); warnsOfFiles = false; wasSentAsNew = false }
        }
    }

    private func words(_ text: String) -> some View {
        Text(warnsOfFiles ? "You’ll have to attach the files again." : commands.refusal ?? (wasSentAsNew ? "Sent again." : text))
            .conversationText(context.metrics.small).foregroundStyle(context.palette.quiet)
    }

    @ViewBuilder private func buttons(_ actions: [ConversationDeliveryText.Action]) -> some View {
        if warnsOfFiles {
            Button("Edit anyway") { warnsOfFiles = false; takeBack(toEdit: true) }
            Button("Cancel") { warnsOfFiles = false }
        } else if !wasSentAsNew {
            ForEach(actions.indices, id: \.self) { index in button(actions[index]) }
        }
    }

    @ViewBuilder private func button(_ action: ConversationDeliveryText.Action) -> some View {
        switch action {
        case .edit: Button("Edit") { if message.attachments.isEmpty { takeBack(toEdit: true) } else { warnsOfFiles = true } }
        case .editCopy: Button("Edit", action: putInDraft)
        case .takeBack: Button("Take back") { takeBack(toEdit: false) }
        case .send: Button("Send") { send(id: record.id) }
        case .sendAgain: Button("Send again") { send(id: record.id) }
        case .sendAsNew: Button("Send again") { send(id: record.idOfSecondSend) { wasSentAsNew = true } }
        }
    }

    private func send(id: String, then: @escaping @MainActor () -> Void = {}) {
        commands.perform(.send(id: id, text: message.text, files: [], images: [], afterThisTurn: message.startsNextTurn), for: record.id, in: context.model, then: then)
    }

    private func takeBack(toEdit: Bool) {
        commands.perform(.takeBack(id: record.id), for: record.id, in: context.model) { if toEdit { putInDraft() } }
    }

    private func putInDraft() {
        guard !(context.model.draft.text + "\n").hasPrefix(message.text + "\n") else { return }
        context.model.draft.text = [message.text, context.model.draft.text].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

private extension ConversationRecord {
    /// The same on every device, so the host delivers a second send only once. Claude accepts only a UUID.
    var idOfSecondSend: String {
        SHA256.hash(data: Data("send again \(id)".utf8)).withUnsafeBytes { hash in
            var bytes = Array(hash.prefix(16))
            bytes[6] = bytes[6] & 0x0F | 0x80
            bytes[8] = bytes[8] & 0x3F | 0x80
            return NSUUID(uuidBytes: bytes).uuidString.lowercased()
        }
    }
}
