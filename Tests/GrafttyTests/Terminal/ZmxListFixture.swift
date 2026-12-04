import Foundation
import Testing
@testable import GrafttyKit

struct ZmxListFixture {
    let directory: URL
    let listing: URL
    let started: URL
    let release: URL
    let calls: URL
    let launcher: ZmxLauncher

    init(blocked: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        listing = directory.appendingPathComponent("listing")
        started = directory.appendingPathComponent("started")
        release = directory.appendingPathComponent("release")
        calls = directory.appendingPathComponent("calls")
        let executable = directory.appendingPathComponent("zmx")
        let wait = blocked ? "while [ ! -f '\(release.path)' ]; do /bin/sleep 0.01; done\n" : ""
        try """
        #!/bin/sh
        [ "$1" = list ] || exit 0
        printf x >> '\(calls.path)'
        /bin/cat '\(listing.path)' > '\(directory.path)/snapshot'
        : > '\(started.path)'
        \(wait)/bin/cat '\(directory.path)/snapshot'
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        launcher = ZmxLauncher(executable: executable, zmxDir: directory)
    }

    func setListing(_ sessions: [PaneSessionID: Int32]) throws {
        try sessions.map { "name=\(ZmxLauncher.sessionName(for: $0.key))\tpid=\($0.value)\n" }
            .joined().write(to: listing, atomically: true, encoding: .utf8)
    }

    func waitUntilStarted() async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !FileManager.default.fileExists(atPath: started.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(FileManager.default.fileExists(atPath: started.path))
    }

    func unblock() throws { try Data().write(to: release) }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
