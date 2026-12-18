import Foundation
import Testing

@Suite("Renderer build compatibility")
struct RendererBuildTests {
    @Test("@spec DIST-1.6: When Graftty builds its terminal dependency, development, CI, and release builds shall build libghostty from the pinned Ghostty commit and the patch series in deps/ghostty, reuse a cached build only when every input matches its key, and report the first patch that no longer applies.")
    func rendererSelection() throws {
        try run(["scripts/test-deps.sh"])
    }

    @Test("@spec DIST-1.7: When the shared wrapper, bundle script, or CI builds with a changed renderer or headers, the build shall apply a distinct Clang module signature to application and dependency targets.")
    func rendererModuleIdentity() throws {
        try run(["python3", "-B", "scripts/ghostty-paging/test-renderer-identity.py"])
    }

    @Test("@spec DIST-1.10: When Xcode Cloud clones the repository for GrafttyMobile, its post-clone script shall install Go if needed and prepare SwiftNIO SSH, libghostty, and Tailcat for iOS before Xcode resolves the package.", arguments: [false, true])
    func xcodeCloudPreparesNativeDependencies(goInstalled: Bool) throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let clone = FileManager.default.temporaryDirectory.appendingPathComponent("xcode-cloud-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: clone) }
        let scripts = clone.appendingPathComponent("scripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let log = clone.appendingPathComponent("calls.log")
        for command in goInstalled ? ["deps", "brew", "go"] : ["deps", "brew"] {
            let stub = scripts.appendingPathComponent(command)
            try "#!/bin/sh\necho \"\(command) $*\" >> \"\(log.path)\"\n".write(to: stub, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        }

        let process = Process()
        process.executableURL = root.appendingPathComponent("Apps/GrafttyMobile/ci_scripts/ci_post_clone.sh")
        process.environment = ["CI_PRIMARY_REPOSITORY_PATH": clone.path, "PATH": scripts.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let calls = try String(contentsOf: log, encoding: .utf8)
        let setup = goInstalled ? "" : "brew install go\n"
        #expect(calls == setup + """
        deps prepare ssh
        deps prepare ghostty --platforms ios
        deps prepare tailcat --platforms ios

        """)
    }

    @Test("@spec DIST-1.12: When a same-repository pull request misses the native archive during a matching main build, CI shall wait on Linux for a bounded time, recheck the exact cache key before building, and run both native gates on a persistent miss.")
    func nativeArchiveSharing() throws {
        try run(["python3", "-B", "scripts/ci/test_native_wait.py"])
    }

    @Test("@spec DIST-1.13: When reporting CI timings, the report shall count each run once, separate workflow variants and canceled runs, and distinguish queue, dependency, build and test time.")
    func ciTimingReport() throws {
        try run(["python3", "-B", "scripts/ci/test_ci_timings.py"])
    }

    @Test("@spec DIST-1.14: When CI restores compiled dependencies without a verified archive, the native job shall check the build inputs and run the Ghostty and zmx gates before saving a verified archive.")
    func nativeCompileReuse() throws {
        try run(["python3", "-B", "scripts/ci/test_native_compile.py"])
    }

    @Test("@spec DIST-1.15: When a zmx compatibility test starts a daemon, the harness shall wait for the first attach to acknowledge readiness before listing the session.")
    func zmxStartupOrdering() throws {
        try run(["python3", "-B", "scripts/test_zmx_compatibility.py"])
    }

    private func run(_ arguments: [String]) throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.currentDirectoryURL = root
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }
}
