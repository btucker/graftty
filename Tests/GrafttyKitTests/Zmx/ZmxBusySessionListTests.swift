import Foundation
import Testing
@testable import GrafttyKit

@Suite("@spec ZMX-7.8: When a zmx daemon does not answer the list probe in time, the application shall keep its session among the live sessions, and shall treat a session as gone only when it is not listed or its socket refused the connection.")
struct ZmxBusySessionListTests {
    /// Formats sessions as zmx does: `--short` leaves out every session whose probe failed.
    private static func launcher(in directory: URL) throws -> ZmxLauncher {
        try launcher(in: directory, script: """
        #!/bin/sh
        if [ "$2" = --short ]; then echo graftty-aaaa1111; exit 0; fi
        printf 'name=graftty-aaaa1111\\tpid=11\\tclients=1\\n'
        printf 'name=graftty-bbbb2222\\terr=Timeout\\tstatus=unreachable\\n'
        printf 'name=graftty-cccc3333\\terr=ConnectionRefused\\tstatus=cleaning up\\n'
        """)
    }

    private static func launcher(in directory: URL, script: String) throws -> ZmxLauncher {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appendingPathComponent("zmx")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return ZmxLauncher(executable: executable, zmxDir: directory)
    }

    @Test func aBusyDaemonIsStillLive() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zmx-busy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = try Self.launcher(in: directory)
        let expected: Set<String> = ["graftty-aaaa1111", "graftty-bbbb2222"]
        #expect(try launcher.listSessions() == expected)
        #expect(try await launcher.liveSessionNames() == expected)
        #expect(try launcher.listSessionInventory().sessions == expected)
        #expect(!launcher.isSessionMissing("graftty-bbbb2222"))
        #expect(launcher.isSessionMissing("graftty-cccc3333"))
    }

    /// zmx cuts a session's directory at 256 bytes, which can fall inside a character.
    @Test func aDirectoryCutInsideACharacterKeepsEverySession() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zmx-cut-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = try Self.launcher(in: directory, script: """
        #!/bin/sh
        printf 'name=graftty-aaaa1111\\tpid=11\\tcwd=kitty-shell-cwd://host/caf\\303\\n'
        printf 'name=graftty-bbbb2222\\tpid=22\\n'
        """)
        #expect(try launcher.listSessions() == ["graftty-aaaa1111", "graftty-bbbb2222"])
        #expect(try await launcher.confirmedSessionNames() == ["graftty-aaaa1111", "graftty-bbbb2222"])
        #expect(!launcher.isSessionMissing("graftty-bbbb2222"))
    }
}
