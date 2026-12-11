import Testing
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import GrafttyKit

@Suite("GitOriginHost.parse")
struct GitOriginHostParseTests {
    @Test("@spec PR-4.6: When detecting hosting from an SCP-style Git origin, the application shall accept only RFC 1123 hostname labels.",
          arguments: ["github.-example.com", "github.example-.com", "github..example.com", "github.example_name.com", "github." + String(repeating: "a", count: 64)])
    func rejectsInvalidSCPHostnames(host: String) {
        #expect(GitOriginHost.parse(remoteURL: "git@\(host):team/project.git") == nil)
    }

    @Test func parsesGitHubSSHURL() {
        let origin = GitOriginHost.parse(remoteURL: "git@github.com:btucker/graftty.git")
        #expect(origin == HostingOrigin(provider: .github, host: "github.com", owner: "btucker", repo: "graftty"))
    }

    @Test func parsesGitHubHTTPSURL() {
        let origin = GitOriginHost.parse(remoteURL: "https://github.com/btucker/graftty.git")
        #expect(origin == HostingOrigin(provider: .github, host: "github.com", owner: "btucker", repo: "graftty"))
    }

    @Test func parsesGitHubHTTPSWithoutDotGit() {
        let origin = GitOriginHost.parse(remoteURL: "https://github.com/btucker/graftty")
        #expect(origin == HostingOrigin(provider: .github, host: "github.com", owner: "btucker", repo: "graftty"))
    }

    @Test func parsesGitLabSSHURL() {
        let origin = GitOriginHost.parse(remoteURL: "git@gitlab.com:foo/bar.git")
        #expect(origin == HostingOrigin(provider: .gitlab, host: "gitlab.com", owner: "foo", repo: "bar"))
    }

    @Test func enterpriseGitHubMatchesByHostSubstring() {
        let origin = GitOriginHost.parse(remoteURL: "git@github.acme.com:team/proj.git")
        #expect(origin == HostingOrigin(provider: .github, host: "github.acme.com", owner: "team", repo: "proj"))
    }

    @Test func enterpriseGitLabMatchesByHostSubstring() {
        let origin = GitOriginHost.parse(remoteURL: "git@gitlab.acme.com:team/proj.git")
        #expect(origin == HostingOrigin(provider: .gitlab, host: "gitlab.acme.com", owner: "team", repo: "proj"))
    }

    @Test func unrecognizedHostIsUnsupported() {
        let origin = GitOriginHost.parse(remoteURL: "git@bitbucket.org:foo/bar.git")
        #expect(origin?.provider == .unsupported)
    }

    @Test func localPathReturnsNil() {
        #expect(GitOriginHost.parse(remoteURL: "/some/local/path") == nil)
        #expect(GitOriginHost.parse(remoteURL: "file:///some/path") == nil)
    }

    @Test func emptyReturnsNil() {
        #expect(GitOriginHost.parse(remoteURL: "") == nil)
    }

    @Test func gitProtocolReturnsNil() {
        #expect(GitOriginHost.parse(remoteURL: "git://example.com/foo/bar.git") == nil)
    }

    @Test func parsesSSHURLWithExplicitPort() {
        let origin = GitOriginHost.parse(remoteURL: "ssh://git@github.com:22/btucker/graftty.git")
        #expect(origin == HostingOrigin(provider: .github, host: "github.com", owner: "btucker", repo: "graftty"))
    }

    @Test func lowercasesHostForProviderMatching() {
        let origin = GitOriginHost.parse(remoteURL: "https://GitHub.Com/btucker/graftty.git")
        #expect(origin?.provider == .github)
    }

    @Test func rejectsFalsePositiveGithubSubstring() {
        // "github-mirror.example.com" is NOT GitHub — rejects substring match.
        let origin = GitOriginHost.parse(remoteURL: "git@github-mirror.example.com:x/y.git")
        #expect(origin?.provider == .unsupported)
    }

    @Test func parsesGitLabSubgroupURL() {
        // GitLab allows nested subgroups — repo path contains slashes.
        let origin = GitOriginHost.parse(remoteURL: "git@gitlab.com:group/subgroup/proj.git")
        #expect(origin?.slug == "group/subgroup/proj")
        #expect(origin?.provider == .gitlab)
    }

    @Test("""
    @spec PR-5.6: When `GitOriginHost.parse` normalises a remote URL, it shall strip trailing `/` characters from the repo path segment before stripping the `.git` suffix. Scp-style URLs (`git@host:owner/repo.git/`) don't go through `URL`'s path normalisation, so a configured remote with a stray trailing slash — common on copy-paste from a browser address bar into `git remote set-url` — would otherwise retain `repo.git` as the repo slug. The downstream `gh pr list --repo <owner>/<repo.git>` returns no results and the sidebar silently shows no PR badge for the whole session.
    """)
    func stripsDotGitSuffixWhenScpUrlHasTrailingSlash() {
        // `.git` strip previously ran before the trailing-slash strip,
        // so scp-style inputs like `git@github.com:owner/repo.git/`
        // (URL's auto-normalisation doesn't apply to the manual scp
        // parse path) ended with repo="repo.git". The resulting
        // `gh pr list --repo owner/repo.git` returned an empty list
        // and the sidebar showed no PR badge.
        let origin = GitOriginHost.parse(remoteURL: "git@github.com:btucker/graftty.git/")
        #expect(origin == HostingOrigin(provider: .github, host: "github.com", owner: "btucker", repo: "graftty"))
    }

    @Test func stripsTrailingSlashOnScpUrlWithoutDotGit() {
        let origin = GitOriginHost.parse(remoteURL: "git@github.com:btucker/graftty/")
        #expect(origin == HostingOrigin(provider: .github, host: "github.com", owner: "btucker", repo: "graftty"))
    }
}

@Suite("GitOriginHost.detect")
struct GitOriginHostDetectTests {
    @Test(
        "Blocked repository metadata is terminated during origin detection.",
        .timeLimit(.minutes(1))
    )
    func blockedMetadataReadIsTerminated() async throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-blocked-origin-\(UUID().uuidString)")
        let gitDirectory = repo.appendingPathComponent(".git")
        try FileManager.default.createDirectory(
            at: gitDirectory.appendingPathComponent("objects"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: gitDirectory.appendingPathComponent("refs"),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: repo) }

        let headPath = gitDirectory.appendingPathComponent("HEAD").path
        guard mkfifo(headPath, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fifoRelease = BlockedFIFOTestSupport.scheduleRelease(of: headPath)
        defer { fifoRelease.cancel() }

        do {
            _ = try await GitOriginHost.detect(
                repoPath: repo.path,
                timeout: .milliseconds(100),
                using: CLIRunner()
            )
            Issue.record("blocked origin detection should have timed out")
        } catch CLIError.timedOut(let command, _) {
            #expect(command == "git")
        }
    }

    @Test func detectsGitHubOrigin() async throws {
        let fake = FakeCLIExecutor()
        fake.stub(
            command: "git",
            args: ["remote", "get-url", "origin"],
            output: CLIOutput(stdout: "git@github.com:btucker/graftty.git\n", stderr: "", exitCode: 0)
        )

        let origin = try await GitOriginHost.detect(repoPath: "/tmp/repo", using: fake)
        #expect(origin?.provider == .github)
        #expect(origin?.slug == "btucker/graftty")
    }

    @Test func returnsNilWhenRemoteMissing() async throws {
        let fake = FakeCLIExecutor()
        fake.stub(
            command: "git",
            args: ["remote", "get-url", "origin"],
            error: .nonZeroExit(command: "git", exitCode: 128, stderr: "no such remote")
        )

        let origin = try await GitOriginHost.detect(repoPath: "/tmp/repo", using: fake)
        #expect(origin == nil)
    }

    @Test("""
    @spec PR-4.4: `GitOriginHost.detect` shall treat a `git remote get-url origin` nonZeroExit as a legitimate "no origin remote" answer (returning nil, cacheable per `PR-7.11`) only when stderr contains "no such remote" (case-insensitive). Every other nonZeroExit shall rethrow so the store's caller-side don't-cache-on-throw safeguard prevents a transient failure — e.g. `.git/config` being rewritten during a concurrent `git worktree add`, brief lock contention under load, an FSEvents-driven re-read mid-pack-operation — from poisoning `hostByRepo` with nil for the remainder of the session. Without this discrimination, a single transient git error at first-poll turns a repo's PR status off until Espalier is relaunched; the symptom is silent (no logs, no badge) because `tick()` skips cached-nil repos and `performFetch` treats the cache as authoritative. `LC_ALL=C` (`TECH-5`) keeps the stderr match locale-stable.
    """)
    func throwsOnTransientGitFailure() async throws {
        // PR-4.4: any `git remote get-url origin` failure OTHER than
        // "no such remote" is transient (e.g., `.git/config` being
        // rewritten during a concurrent `git worktree add`, a `.git`
        // lock held briefly under load, an FSEvents-driven re-read
        // mid-pack-operation). `detect` must throw so PR-7.11's caller
        // safeguard can skip caching — otherwise the transient nil
        // poisons `hostByRepo` for the whole session and the repo's
        // PR status never resolves until Espalier is relaunched.
        let fake = FakeCLIExecutor()
        fake.stub(
            command: "git",
            args: ["remote", "get-url", "origin"],
            error: .nonZeroExit(command: "git", exitCode: 128, stderr: "fatal: unable to read tree")
        )

        await #expect(throws: (any Error).self) {
            _ = try await GitOriginHost.detect(repoPath: "/tmp/repo", using: fake)
        }
    }
}
