import Foundation
import Testing
@testable import GrafttyKit
import GrafttyTestSupport

@Suite("OriginMetadataInspector — OriginRefStateFingerprint")
struct OriginMetadataFingerprintTests {
    @Test("""
    @spec PERF-1.93: When capturing an OriginRefStateFingerprint, the application shall hash refs/remotes/origin (using nested directory traversal), packed-refs, and reftable metadata without walking logs/refs/remotes/origin, and shall fail open (return nil) on transient .lock files or when loose origin refs exceed the fail-open entry threshold.
    """)
    func capturesNestedRefsSkipsReflogWalkAndFailsOpenOnLocksOrThreshold() throws {
        let root = try makeTempDir(prefix: "graftty-origin-fp")
        defer { try? FileManager.default.removeItem(at: root) }

        let repo = root.appendingPathComponent("repo")
        let gitDir = repo.appendingPathComponent(".git")
        let refsOrigin = gitDir.appendingPathComponent("refs/remotes/origin")
        let nestedFeatureDir = refsOrigin.appendingPathComponent("feature")
        let logsOrigin = gitDir.appendingPathComponent("logs/refs/remotes/origin")
        try FileManager.default.createDirectory(at: nestedFeatureDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logsOrigin, withIntermediateDirectories: true)

        let mainRef = refsOrigin.appendingPathComponent("main")
        let nestedRef = nestedFeatureDir.appendingPathComponent("branch-a")
        let headRef = refsOrigin.appendingPathComponent("HEAD")
        try Data("0123456789abcdef0123456789abcdef01234567\n".utf8).write(to: mainRef)
        try Data("fedcba9876543210fedcba9876543210fedcba98\n".utf8).write(to: nestedRef)
        try Data("ref: refs/remotes/origin/main\n".utf8).write(to: headRef)

        let baseline = try #require(OriginMetadataInspector.OriginRefStateFingerprint.capture(repoPath: repo.path))
        let repeated = try #require(OriginMetadataInspector.OriginRefStateFingerprint.capture(repoPath: repo.path))
        #expect(baseline == repeated)

        // Appending or adding files under logs/refs/remotes/origin alone does not alter the fingerprint
        // (we skip walking the parallel reflog tree).
        try Data("0000 1111 fetch\n".utf8).write(to: logsOrigin.appendingPathComponent("main"))
        try Data("0000 2222 fetch\n".utf8).write(to: logsOrigin.appendingPathComponent("extra-log"))
        let afterLogsOnly = try #require(OriginMetadataInspector.OriginRefStateFingerprint.capture(repoPath: repo.path))
        #expect(afterLogsOnly == baseline)

        // Updating a nested ref under refs/remotes/origin/feature/ MUST change the fingerprint.
        let nestedRef2 = nestedFeatureDir.appendingPathComponent("branch-b")
        try Data("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n".utf8).write(to: nestedRef2)
        let afterNestedAdd = try #require(OriginMetadataInspector.OriginRefStateFingerprint.capture(repoPath: repo.path))
        #expect(afterNestedAdd != baseline)

        // Updating packed-refs MUST change the fingerprint.
        try Data("# pack-refs with: peeled\n".utf8).write(to: gitDir.appendingPathComponent("packed-refs"))
        let afterPacked = try #require(OriginMetadataInspector.OriginRefStateFingerprint.capture(repoPath: repo.path))
        #expect(afterPacked != afterNestedAdd)

        // A transient .lock file under refs/remotes/origin fails open (returns nil).
        let lockFile = refsOrigin.appendingPathComponent("main.lock")
        try Data().write(to: lockFile)
        #expect(OriginMetadataInspector.OriginRefStateFingerprint.capture(repoPath: repo.path) == nil)
        try FileManager.default.removeItem(at: lockFile)
        #expect(OriginMetadataInspector.OriginRefStateFingerprint.capture(repoPath: repo.path) != nil)

        // Exceeding the entry threshold fails open (returns nil).
        #expect(OriginMetadataInspector.defaultMaxEnumeratedEntries == 512)
        #expect(OriginMetadataInspector.OriginRefStateFingerprint.capture(repoPath: repo.path, maxEnumeratedEntries: 2) == nil)
        #expect(OriginMetadataInspector.OriginRefStateFingerprint.capture(repoPath: repo.path, maxEnumeratedEntries: 10) != nil)
    }
}
