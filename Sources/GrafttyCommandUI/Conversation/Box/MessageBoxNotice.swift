import Foundation
import GrafttyProtocol
import SwiftUI

/// The one line above the message box: what is wrong, and the next step.
struct MessageBoxNotice: Equatable {
    enum Action: Equatable {
        case forceStop, connect, openTerminal, restart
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
    init?(connection: ConversationModel.Connection, buttons: MessageBoxButtons, isForcing: Bool, refusal: String?,
          newest: ConversationRequest?, failure: MessageBoxFailure?, agentName: String, canOpenTerminal: Bool, canRestart: Bool) {
        switch connection {
        case .lost:
            self.init(title: "Connection lost", text: "Messages you send wait here until it’s back. \(agentName) may still be working.", isBad: true, action: .connect, staysWhileTyping: true)
            return
        case .unavailable(let reason):
            self.init(title: "Chat can’t connect", text: reason, isBad: true, action: .connect, staysWhileTyping: true)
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
            let cause: MessageBoxFailure
            switch newest?.state {
            case .failed(let reason): cause = failure ?? .unknown(reason)
            case .stopped:
                // A turn that the agent's silence cut off is stopped, and has a cause.
                guard let failure else {
                    self.init(title: "\(agentName) is stopped", text: "Send a message to start it again.")
                    return
                }
                cause = failure
            default: return nil
            }
            self.init(cause, agentName: agentName, canOpenTerminal: canOpenTerminal, canRestart: canRestart)
        }
    }

    static func moment(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDateInToday(date) ? "at \(time)" : "on \(date.formatted(.dateTime.month().day())) at \(time)"
    }

    private init(_ failure: MessageBoxFailure, agentName: String, canOpenTerminal: Bool, canRestart: Bool) {
        switch failure {
        case .usageLimit(let date):
            self.init(title: "Usage limit reached", text: "\(date.map { "It resets \(Self.moment($0))." } ?? "Send your message again after it resets.") Nothing is lost.")
            isLimit = true
        case .signedOut:
            self.init(title: "\(agentName) is signed out", text: "Sign in in the terminal, then send your message again.", isBad: true, action: canOpenTerminal ? .openTerminal : nil)
        case .notResponding:
            self.init(title: "\(agentName) isn’t responding", text: canRestart ? "The conversation and your files are kept." : "Send a message to try again.",
                      isBad: true, action: canRestart ? .restart : nil)
        case .unknown(let words):
            let reason = words.trimmingCharacters(in: .whitespacesAndNewlines)
            let ends = reason.last.map { ".!?…".contains($0) } ?? true
            self.init(title: "\(agentName) couldn’t finish", text: [reason.isEmpty ? nil : ends ? reason : reason + ".", "Send a message to try again."].compactMap { $0 }.joined(separator: " "), isBad: true)
        }
    }
}

/// Why the newest request failed or broke off, when that has a next step of its own.
public enum MessageBoxFailure: Equatable, Sendable {
    case usageLimit(resetsAt: Date?)
    case signedOut, notResponding
    case unknown(String)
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
        }
    }
}
