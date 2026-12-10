import Testing
import Foundation
@testable import GrafttyKit
import GrafttyTestSupport

@Suite("GitOriginDefaultBranch", .serialized)
struct GitOriginDefaultBranchTests {

    @Test(arguments: ["origin/-topic\n", "-topic\n"])
    func rejectsLeadingDashInDefaultBranch(symbolicRef: String) async {
        let fake = FakeCLIExecutor()
        fake.stub(command: "git", args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
                  output: .init(stdout: symbolicRef, stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["show-ref", "--verify", "--quiet", "refs/remotes/origin/main"],
                  output: .init(stdout: "", stderr: "", exitCode: 0))
        #expect(await GitOriginDefaultBranch.resolve(repoPath: "/repo", deadline: nil, using: fake) == "main")
    }

    @Test func returnsNilWhenNoRemote() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try shellInRepo("git init -b main && git commit --allow-empty -m init", at: dir) == 0)

        let result = await GitOriginDefaultBranch.resolve(repoPath: dir.path)
        #expect(result == nil)
    }

    @Test func resolvesViaSymbolicRefWhenOriginHeadIsSet() async throws {
        // The clone has refs/remotes/origin/HEAD pointing to origin/main.
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        let result = await GitOriginDefaultBranch.resolve(repoPath: clone.path)
        #expect(result == "main")
    }

    @Test func fallsBackToProbingMainWhenSymbolicRefMissing() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        // Remove the symbolic ref so only the probe fallback can succeed.
        #expect(try shellInRepo("git remote set-head origin --delete", at: clone) == 0)

        let result = await GitOriginDefaultBranch.resolve(repoPath: clone.path)
        #expect(result == "main")
    }

    @Test func fallsBackToMasterIfNoMain() async throws {
        let (root, clone, _) = try makeClonedRepo(defaultBranch: "master")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try shellInRepo("git remote set-head origin --delete", at: clone) == 0)

        let result = await GitOriginDefaultBranch.resolve(repoPath: clone.path)
        #expect(result == "master")
    }

    @Test func resolveResultDistinguishesConfirmedAbsenceFromTransientErrors() async throws {
        let dir = try makeTempDir(prefix: "graftty-resolve-absent")
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try shellInRepo("git init -b main && git commit --allow-empty -m init", at: dir) == 0)

        let absent = await GitOriginDefaultBranch.resolveResult(repoPath: dir.path)
        #expect(absent == .absent)

        let timeoutExec = FakeCLIExecutor()
        timeoutExec.stub(
            command: "git",
            args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
            error: .timedOut(command: "git", seconds: 1)
        )
        let timedOut = await GitOriginDefaultBranch.resolveResult(
            repoPath: "/repo",
            deadline: nil,
            using: timeoutExec
        )
        #expect(timedOut == .failed)
        #expect(timeoutExec.invocations.count == 1, "transient symbolic-ref error must not run show-ref probes")

        let fatalSymbolicExec = FakeCLIExecutor()
        fatalSymbolicExec.stub(
            command: "git",
            args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
            output: CLIOutput(stdout: "", stderr: "fatal: unable to read tree", exitCode: 128)
        )
        let fatalSymbolic = await GitOriginDefaultBranch.resolveResult(
            repoPath: "/repo",
            deadline: nil,
            using: fatalSymbolicExec
        )
        #expect(fatalSymbolic == .failed)
        #expect(fatalSymbolicExec.invocations.count == 1)

        let fatalProbeExec = FakeCLIExecutor()
        fatalProbeExec.stub(
            command: "git",
            args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
            output: CLIOutput(stdout: "", stderr: "fatal: ref refs/remotes/origin/HEAD is not a symbolic ref\n", exitCode: 128)
        )
        fatalProbeExec.stub(
            command: "git",
            args: ["show-ref", "--verify", "--quiet", "refs/remotes/origin/main"],
            output: CLIOutput(stdout: "", stderr: "", exitCode: 1)
        )
        fatalProbeExec.stub(
            command: "git",
            args: ["show-ref", "--verify", "--quiet", "refs/remotes/origin/master"],
            output: CLIOutput(stdout: "", stderr: "fatal: bad object", exitCode: 128)
        )
        let fatalProbe = await GitOriginDefaultBranch.resolveResult(
            repoPath: "/repo",
            deadline: nil,
            using: fatalProbeExec
        )
        #expect(fatalProbe == .failed)
        #expect(fatalProbeExec.invocations.count == 3)

        // Repo with an origin remote whose only branch is non-default (not HEAD/main/master/develop).
        let customRoot = try makeTempDir(prefix: "graftty-resolve-custom-origin")
        defer { try? FileManager.default.removeItem(at: customRoot) }
        let customBare = customRoot.appendingPathComponent("origin.git")
        let customLocal = customRoot.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: customBare, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customLocal, withIntermediateDirectories: true)
        #expect(try shellInRepo("git init --bare -b release", at: customBare) == 0)
        #expect(try shellInRepo("git init -b release && git commit --allow-empty -m init && git remote add origin \(customBare.path) && git push -u origin release", at: customLocal) == 0)
        let customAbsent = await GitOriginDefaultBranch.resolveResult(repoPath: customLocal.path)
        #expect(customAbsent == .absent)

        // Throwing show-ref probe must return .failed rather than .absent.
        let throwingProbeExec = FakeCLIExecutor()
        throwingProbeExec.stub(
            command: "git",
            args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
            output: CLIOutput(stdout: "", stderr: "fatal: ref refs/remotes/origin/HEAD is not a symbolic ref\n", exitCode: 128)
        )
        throwingProbeExec.stub(
            command: "git",
            args: ["show-ref", "--verify", "--quiet", "refs/remotes/origin/main"],
            error: .launchFailed(command: "git", message: "EAGAIN")
        )
        let throwingProbe = await GitOriginDefaultBranch.resolveResult(
            repoPath: "/repo",
            deadline: nil,
            using: throwingProbeExec
        )
        #expect(throwingProbe == .failed)

        // Expired deadline must return .failed without running probes.
        let expiredExec = FakeCLIExecutor()
        let expired = await GitOriginDefaultBranch.resolveResult(
            repoPath: "/repo",
            deadline: GitCommandDeadline(timeout: .zero),
            using: expiredExec
        )
        #expect(expired == .failed)
        #expect(expiredExec.invocations.isEmpty)

        // Non-git directory returns .failed (fatal: not a git repository), not .absent.
        let nonGitDir = try makeTempDir(prefix: "graftty-resolve-nongit")
        defer { try? FileManager.default.removeItem(at: nonGitDir) }
        let nonGit = await GitOriginDefaultBranch.resolveResult(repoPath: nonGitDir.path)
        #expect(nonGit == .failed)
    }
}
