#if os(macOS)
import Darwin
import Foundation

/// What the pane shows while Claude runs in Chat. It takes what is typed there, so that no shell gets it later.
final class ChatHelperPage {
    private static let text = "\r\n  Claude is running in Chat\r\n\r\n  Everything it says and asks is in Chat.\r\n"
    private static let clear = "\u{1B}[2J\u{1B}[H", hideCursor = "\u{1B}[?25l", showCursor = "\u{1B}[?25h"

    private let input: Int32
    /// Nil when it is no terminal. It has settings of its own, so that a pane that nobody reads can't hold the helper.
    private let screen: FileHandle?
    private var original: termios?
    private var typing: DispatchSourceRead?

    init(input: Int32, output: Int32) {
        self.input = input
        let screen = ttyname(output).map { Darwin.open($0, O_WRONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC) } ?? -1
        self.screen = screen < 0 ? nil : FileHandle(fileDescriptor: screen, closeOnDealloc: true)
    }

    func open() {
        var settings = termios()
        guard tcgetattr(input, &settings) == 0 else { return }
        original = settings
        settings.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG | IEXTEN)
        tcsetattr(input, TCSANOW, &settings)
        let typing = DispatchSource.makeReadSource(fileDescriptor: input)
        typing.setEventHandler { [input] in
            var typed = [UInt8](repeating: 0, count: 4096)
            _ = Darwin.read(input, &typed, typed.count)
        }
        typing.resume()
        self.typing = typing
        show(Self.hideCursor + Self.clear + Self.text)
    }

    func close() {
        typing?.cancel()
        typing = nil
        guard var settings = original else { return }
        show(Self.clear + Self.showCursor)
        // TCSAFLUSH would also drop what was typed, but it waits until the pane's output is read.
        tcflush(input, TCIFLUSH)
        tcsetattr(input, TCSANOW, &settings)
        original = nil
    }

    private func show(_ text: String) {
        guard let screen else { return }
        _ = text.withCString { Darwin.write(screen.fileDescriptor, $0, strlen($0)) }
    }
}
#endif
