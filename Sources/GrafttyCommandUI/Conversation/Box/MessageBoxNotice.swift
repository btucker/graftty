import Foundation
import GrafttyProtocol
import SwiftUI

/// The one line above the message box: what is wrong, and the next step.
struct MessageBoxNotice: Equatable {
    enum Action: Equatable {
        case forceStop, connect, openTerminal, restart
        case continueAfterLimit(resetsAt: Date), cancelContinuing
    }

    let title: String
    var text: String?
    var isBad = false
    var action: Action?
    /// A limit is red on iPhone and has no warning sign on the Mac.
    var isLimit = false
    /// Typing hides the others on iPhone, where space is short.
    var staysWhileTyping = false

    init(title: String, text: String? = nil, isBad: Bool = false, action: Action? = nil, staysWhileTyping: Bool = false) {
        self.title = title
        self.text = text
        self.isBad = isBad
        self.action = action
        self.staysWhileTyping = staysWhileTyping
    }

    /// The most urgent thing to say.
    init?(connection: ConversationModel.Connection, buttons: MessageBoxButtons, isForcing: Bool, refusal: String?, planRefusal: String?,
          newest: ConversationRequest?, isWorking: Bool, settings: ConversationSettings, now: Date, agentName: String, canOpenTerminal: Bool, canRestart: Bool) {
        switch connection {
        case .lost:
            self.init(title: "Connection lost", text: "You’re reading what was saved. Messages wait here until it’s back.", isBad: true, action: .connect)
            return
        case .unavailable(let reason):
            self.init(title: "Chat can’t connect", text: reason, isBad: true, action: .connect)
            return
        case .connecting, .live, .olderHost: break
        }
        if buttons == .forceStop {
            self.init(title: "\(agentName) hasn’t stopped yet",
                      text: isForcing ? "Stopping it now…" : "Force stop also ends the command it’s running. Your files and messages are kept.",
                      action: isForcing ? nil : .forceStop, staysWhileTyping: true)
        } else if let refusal {
            self.init(title: "That didn’t work", text: refusal, isBad: true, staysWhileTyping: true)
        } else {
            let reason: String?
            switch newest?.state {
            case .failed(let words): reason = words
            case .stopped where !isWorking: reason = nil
            default: return nil
            }
            switch newest?.failureCause {
            case .usageLimit(let date): self.init(limitUntil: date, reason: reason, refusal: planRefusal, settings: settings, now: now, agentName: agentName)
            case .signedOut:
                self.init(title: "\(agentName) is signed out", text: "Sign in in the terminal, then send your message again.", isBad: true, action: canOpenTerminal ? .openTerminal : nil)
            case .notResponding:
                self.init(title: "\(agentName) isn’t responding", text: canRestart ? "The conversation and your files are kept." : "Send a message to try again.",
                          isBad: true, action: canRestart ? .restart : nil)
            // The name of an unknown cause comes from a newer host and is no text for the user.
            case .unknown, nil: self.init(reason: reason, agentName: agentName)
            }
        }
    }

    static func moment(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDateInToday(date) ? "at \(time)" : "on \(date.formatted(.dateTime.month().day())) at \(time)"
    }

    private init(limitUntil date: Date?, reason: String?, refusal: String?, settings: ConversationSettings, now: Date, agentName: String) {
        if let continuesAt = settings.continuesAt {
            self.init(title: "\(agentName) continues \(Self.moment(continuesAt))", text: refusal ?? "The usage limit resets then.", isBad: refusal != nil, action: .cancelContinuing)
        } else if let date, date <= now {
            self.init(title: "The usage limit has reset", text: "Send a message to go on.")
        } else {
            let canContinue = settings.capabilities.contains(ConversationSettings.continueAfterLimit)
            // Without a reset time, waiting may not end it, and only the agent's words say what does.
            let wayOut = date.map { "It resets \(Self.moment($0))." } ?? reason.flatMap(Self.sentence) ?? "Send your message again after it resets."
            self.init(title: "Usage limit reached", text: refusal ?? wayOut + " Nothing is lost.",
                      isBad: refusal != nil, action: canContinue ? date.map { .continueAfterLimit(resetsAt: $0) } : nil)
            isLimit = true
        }
    }

    private init(reason: String?, agentName: String) {
        guard let reason else {
            self.init(title: "\(agentName) is stopped", text: "Send a message to start it again.")
            return
        }
        self.init(title: "\(agentName) couldn’t finish", text: [Self.sentence(reason), "Send a message to try again."].compactMap { $0 }.joined(separator: " "), isBad: true)
    }

    private static func sentence(_ words: String) -> String? {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = words.last else { return nil }
        return ".!?…".contains(last) ? words : words + "."
    }
}

struct MessageBoxNoticeView: View {
    let notice: MessageBoxNotice
    let agentName: String
    let style: MessageBoxStyle
    let act: (MessageBoxNotice.Action) -> Void

    var body: some View {
        Group { if style.isPhone { stacked } else { line } }
            .padding(style.noticeInsets)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("conversation.box.notice")
    }

    private var line: some View {
        HStack(spacing: style.noticeGap) {
            HStack(alignment: .firstTextBaseline, spacing: style.warningGap) {
                if notice.isBad {
                    Image(systemName: "exclamationmark.circle").font(.system(size: style.warning, weight: .medium)).foregroundStyle(style.palette.failed).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(notice.title).conversationText(style.metrics.body, weight: ConversationMetrics.strong).foregroundStyle(style.palette.text)
                    if let text = notice.text { Text(text).conversationText(style.metrics.small).foregroundStyle(style.palette.quiet) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            button
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: style.pillSpace) {
            (Text(notice.title + (notice.text == nil ? "" : ". ")).fontWeight(ConversationMetrics.strong).foregroundColor(notice.isBad || notice.isLimit ? style.palette.failed : style.palette.text)
                + Text(notice.text ?? "").foregroundColor(style.palette.text))
                .conversationText(style.metrics.small)
                .fixedSize(horizontal: false, vertical: true)
            button
        }
    }

    @ViewBuilder private var button: some View {
        if let action = notice.action {
            MessageBoxOutlinedButton(title: title(action), style: style) { act(action) }
                .accessibilityIdentifier("conversation.box.notice.action")
        }
    }

    private func title(_ action: MessageBoxNotice.Action) -> String {
        switch action {
        case .forceStop: "Force stop"
        case .connect: "Try now"
        case .openTerminal: "Open terminal"
        case .restart: "Restart \(agentName)"
        case .continueAfterLimit(let date): "Continue \(MessageBoxNotice.moment(date))"
        case .cancelContinuing: "Cancel"
        }
    }
}
