import Foundation
import Testing

struct WSLHostSetupTests {
    @Test("@spec REMOTE-32.19: When automatic WSLC updates are enabled, the updater shall replace an idle standard runner only on a changed stable image, reuse its home volume and attempt rollback if the replacement fails to restore the repository count or a previously available Tailcat listener.", .enabled(if: wslHasPowerShell, "PowerShell checks also run in Windows CI"))
    func containerUpdates() throws {
        try run(["pwsh", "-NoProfile", "-NonInteractive", "-File", "scripts/windows/test-wslc-update.ps1"])
    }

    private func run(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        process.currentDirectoryURL = root
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }
}

private var wslHasPowerShell: Bool {
    (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").contains {
        FileManager.default.isExecutableFile(atPath: "\($0)/pwsh")
    }
}
