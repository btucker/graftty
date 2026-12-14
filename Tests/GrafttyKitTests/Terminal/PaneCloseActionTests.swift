import Foundation
import Testing
@testable import GrafttyKit

@Suite("paneCloseAction")
struct PaneCloseActionTests {

    @Test("@spec TERM-5.19: When a new local shell is unavailable, the host shall reject the launch before spawning zmx without blocking attachment to an existing session or checking a container path locally.")
    func missingShell() {
        var config = ZmxSpawnConfiguration(sessionName: "fixture", argv: ["/bin/true"],
            env: ["SHELL": "/nonexistent/graftty-no-shell"], workingDirectory: URL(fileURLWithPath: "/tmp"),
            shellReadySignalAvailable: false)
        #expect(config.shellLaunchFailure?.contains("graftty-no-shell") == true)
        config.sharesHostFileSystem = false
        #expect(config.shellLaunchFailure == nil)
    }

    @Test("A viewer creating the first shell gets the host preflight failure")
    func remotePreflight() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = URL(fileURLWithPath: "/usr/bin/true")
        let config = ZmxSpawnConfiguration(sessionName: "fixture", argv: [executable.path, "attach", "fixture"],
            env: ["SHELL": root.appendingPathComponent("missing").path], workingDirectory: root,
            shellReadySignalAvailable: false)
        let engine = ZmxAttachEngine(config: .init(zmxExecutable: executable, zmxDir: root,
            sessionName: "fixture", spawnConfiguration: config))
        #expect(throws: ZmxAttachEngine.Error.self) { try engine.start() }
        await engine.close()
    }

    @Test("@spec TERM-5.20: When zmx confirms signal termination of a shell, the Mac shall retain output and offer Close and Restart without replaying startup input.")
    func shellExitStatus() {
        for code: Int32 in 0...255 { #expect(!requiresShellRecovery(status: code)) }
        for code: Int32 in [-9, -11] { #expect(requiresShellRecovery(status: code)) }
    }

    /// TERM-5.3 regression guard for commit `0a553d1` (ZMX-7.2).
    ///
    /// When the user types `exit` in a pane, shell exit ends the zmx
    /// daemon; `isSessionMissing` flips true; Graftty never marked the
    /// close as intentional. The decision function must still route to
    /// `.closePane` — rebuilding the surface would leave a ghost pane.
    /// See the file-level doc on `paneCloseAction()` for why there is no
    /// distinguishing signal today.
    @Test("""
    @spec TERM-5.3: When an interactive shell exits normally, the application shall automatically remove the pane from the split tree and free its surface without requiring user action.
    """)
    func closeSurfaceCallbackRoutesToClosePane() {
        #expect(paneCloseAction() == .closePane)
    }
}
