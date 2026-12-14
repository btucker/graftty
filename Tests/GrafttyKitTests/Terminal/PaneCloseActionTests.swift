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

    @Test("@spec TERM-5.20: When zmx reports a shell launch error or signal exit, the Mac shall retain output and offer Close and Restart without replaying startup input.")
    func shellExitStatus() {
        for code: Int32 in [0, 1, 42] { #expect(!requiresShellRecovery(status: code)) }
        for code: Int32 in [126, 127, 137, 139] { #expect(requiresShellRecovery(status: code)) }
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
