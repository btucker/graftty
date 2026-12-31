import Foundation

/// The parenthesized comm field can itself contain spaces and parentheses.
/// Fields following its final closing parenthesis have fixed procfs positions.
struct LinuxProcessStat {
    let pid: Int32
    let commandName: String
    let parentPID: Int32
    let processGroup: Int32
    /// The terminal's foreground process group, or -1 without a terminal.
    let foregroundGroup: Int32
    let terminalDevice: UInt32
    let startTicks: UInt64
    /// Exited but not yet reaped by its parent.
    let hasExited: Bool

    init?(_ text: String) {
        guard let open = text.firstIndex(of: "("), let end = text.lastIndex(of: ")"),
              open < end,
              let pid = Int32(text[..<open].trimmingCharacters(in: .whitespaces)), pid > 0
        else { return nil }
        let fields = text[text.index(after: end)...].split(whereSeparator: \.isWhitespace)
        guard fields.count >= 20, fields[0].count == 1,
              let parent = Int32(fields[1]), parent >= 0,
              let group = Int32(fields[2]), let foreground = Int32(fields[5]),
              let tty = Int32(fields[4]),
              let start = UInt64(fields[19]) else { return nil }
        self.pid = pid
        commandName = String(text[text.index(after: open)..<end])
        parentPID = parent
        processGroup = group
        foregroundGroup = foreground
        terminalDevice = UInt32(bitPattern: tty)
        startTicks = start
        hasExited = fields[0] == "Z" || fields[0] == "X"
    }

    static func read(pid: Int32) -> Self? {
        guard pid > 0, let text = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let value = Self(text), value.pid == pid else { return nil }
        return value
    }
}
