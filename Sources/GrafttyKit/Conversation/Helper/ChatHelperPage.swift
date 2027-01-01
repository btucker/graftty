#if os(macOS)
import Darwin
import Foundation

/// What the pane shows while Claude runs in Chat. It takes what is typed there, so that no shell gets it later.
final class ChatHelperPage: @unchecked Sendable {
    private static let text = "\r\n  Claude is running in Chat\r\n\r\n  Everything it says and asks is in Chat.\r\n"
    private static let clear = "\u{1B}[2J\u{1B}[H", hideCursor = "\u{1B}[?25l", showCursor = "\u{1B}[?25h"

    /// Ends what a program that was stopped can have left on: its own screen, the mouse, and the keyboard's reports.
    private static let reset = "\u{1B}[?1049l\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l\u{1B}[?1004l\u{1B}[?2004l\u{1B}[<u\u{1B}[>4;0m\u{1B}[0m"

    let input: Int32
    let output: Int32
    /// Nil when it is no terminal. It has settings of its own, so that a pane that nobody reads can't hold the helper.
    private let screen: FileHandle?
    private var original: termios?
    private var typing: DispatchSourceRead?
    private let typingQueue = DispatchQueue(label: "com.graftty.chat-helper.typing")
    private var isOpen = false

    init(input: Int32, output: Int32) {
        self.input = input
        self.output = output
        let screen = ttyname(output).map { Darwin.open($0, O_WRONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC) } ?? -1
        self.screen = screen < 0 ? nil : FileHandle(fileDescriptor: screen, closeOnDealloc: true)
    }

    func open() {
        var settings = termios()
        guard tcgetattr(input, &settings) == 0 else { return }
        // Later it can have what Claude's terminal left.
        original = original ?? settings
        settings = original ?? settings
        settings.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG | IEXTEN)
        tcsetattr(input, TCSANOW, &settings)
        let typing = DispatchSource.makeReadSource(fileDescriptor: input, queue: typingQueue)
        typing.setEventHandler { [input] in
            var typed = [UInt8](repeating: 0, count: 4096)
            _ = Darwin.read(input, &typed, typed.count)
        }
        typing.resume()
        self.typing = typing
        isOpen = true
        show(Self.reset + Self.hideCursor + Self.clear + Self.text)
    }

    func close() {
        typing?.cancel()
        typing = nil
        // A read that finds nothing after the flush below would take what is typed for Claude.
        typingQueue.sync {}
        guard isOpen, var settings = original else { return }
        isOpen = false
        show(Self.clear + Self.showCursor)
        // TCSAFLUSH would also drop what was typed, but it waits until the pane's output is read.
        tcflush(input, TCIFLUSH)
        tcsetattr(input, TCSANOW, &settings)
    }

    var isTerminal: Bool { isatty(input) == 1 && isatty(output) == 1 }

    /// Lets a process group read what is typed in the pane.
    func give(to group: pid_t) {
        // Only the group in front can do this without being stopped for it.
        let former = signal(SIGTTOU, SIG_IGN)
        tcsetpgrp(input, group)
        signal(SIGTTOU, former)
        // It can have tried to read too early.
        if group != getpgrp() { killpg(group, SIGCONT) }
    }

    private func show(_ text: String) {
        guard let screen else { return }
        _ = text.withCString { Darwin.write(screen.fileDescriptor, $0, strlen($0)) }
    }
}
#endif
