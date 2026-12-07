import Foundation

/// Reads and writes the zmx session that runs a Claude tab. Writes always go
/// through `zmx send`: a Mac-surface write is dropped while a phone owns the
/// display.
public struct ClaudePaneIO: Sendable {
    /// The visible screen as VT text, from `zmx history --vt --screen`.
    public var readScreen: @Sendable () async throws -> String
    public var send: @Sendable (String) async throws -> Void

    public init(
        readScreen: @escaping @Sendable () async throws -> String,
        send: @escaping @Sendable (String) async throws -> Void
    ) {
        self.readScreen = readScreen
        self.send = send
    }

    public static func zmx(launcher: ZmxLauncher, sessionName: String) -> ClaudePaneIO {
        ClaudePaneIO(
            readScreen: {
                try await ZmxRunner.offload {
                    try ZmxRunner.run(
                        executable: launcher.executable, args: ["history", sessionName, "--vt", "--screen"],
                        env: launcher.subprocessEnv(from: ProcessInfo.processInfo.environment), timeout: 2
                    )
                }
            },
            send: { text in
                try await ZmxRunner.offload { try launcher.send(sessionName: sessionName, text: text) }
            }
        )
    }
}
