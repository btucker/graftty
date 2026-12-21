import Foundation

public enum GitOriginDefaultBranch {

    /// Outcome of resolving a repository's origin default branch.
    public enum Resolution: Equatable, Sendable {
        /// Confirmed origin default branch name (e.g. `"main"`).
        case resolved(String)
        /// Confirmed absence: `refs/remotes/origin/HEAD` is not a symbolic ref
        /// and none of `origin/main`, `origin/master`, or `origin/develop` exist.
        case absent
        /// Transient or unexpected Git error (timeout, launch failure, missing
        /// binary, or fatal repository error). Retryable — callers must not
        /// cache this as known absence.
        case failed
    }

    /// An existing Git ref for a repository's default branch, unambiguous for
    /// `git rev-list` and `git merge-base` comparisons.
    public struct QualifiedDefaultBranchRef: Equatable, Sendable {
        /// Full ref path (`refs/remotes/origin/<name>` or `refs/heads/<name>`).
        public let fullRef: String
        /// Short display label (`origin/<name>` or `<name>`).
        public let displayName: String
        /// Bare branch name (`<name>`).
        public let branchName: String
        /// True when resolved from `refs/remotes/origin/<name>`.
        public let isRemoteTracking: Bool

        public init(fullRef: String, displayName: String, branchName: String, isRemoteTracking: Bool) {
            self.fullRef = fullRef
            self.displayName = displayName
            self.branchName = branchName
            self.isRemoteTracking = isRemoteTracking
        }
    }

    /// Resolves the repository's default branch to an existing qualified Git ref.
    /// Prefers `refs/remotes/origin/<name>` when present and falls back to
    /// `refs/heads/<name>` for local-only repositories. When `defaultBranchHint`
    /// is nil or does not match an existing ref, probes `refs/remotes/origin/HEAD`
    /// and then `main`, `master`, `develop` (remote-tracking first, then local heads).
    public static func resolveQualifiedRef(
        repoPath: String,
        defaultBranchHint: String? = nil,
        timeout: Duration = .seconds(3)
    ) async -> QualifiedDefaultBranchRef? {
        let deadline = GitCommandDeadline(timeout: timeout)
        return await resolveQualifiedRef(repoPath: repoPath, defaultBranchHint: defaultBranchHint, deadline: deadline)
    }

    static func resolveQualifiedRef(
        repoPath: String,
        defaultBranchHint: String? = nil,
        deadline: GitCommandDeadline?,
        using executor: CLIExecutor? = nil
    ) async -> QualifiedDefaultBranchRef? {
        func verifyRef(_ fullRef: String) async -> Bool {
            guard let timeout = try? deadline?.remaining() else { return false }
            guard let captured = try? await GitRunner.captureAll(
                args: ["show-ref", "--verify", "--quiet", fullRef],
                at: repoPath,
                timeout: timeout,
                using: executor
            ) else { return false }
            return captured.exitCode == 0
        }

        func resolveCandidate(name raw: String, preferRemote: Bool = true) async -> QualifiedDefaultBranchRef? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.first != 0x2D else { return nil }
            if trimmed.hasPrefix("refs/remotes/origin/") {
                let name = String(trimmed.dropFirst("refs/remotes/origin/".count))
                guard !name.isEmpty, name.utf8.first != 0x2D else { return nil }
                if await verifyRef(trimmed) {
                    return QualifiedDefaultBranchRef(fullRef: trimmed, displayName: "origin/\(name)", branchName: name, isRemoteTracking: true)
                }
                let localRef = "refs/heads/\(name)"
                if await verifyRef(localRef) {
                    return QualifiedDefaultBranchRef(fullRef: localRef, displayName: name, branchName: name, isRemoteTracking: false)
                }
                return nil
            }
            if trimmed.hasPrefix("refs/heads/") {
                let name = String(trimmed.dropFirst("refs/heads/".count))
                guard !name.isEmpty, name.utf8.first != 0x2D else { return nil }
                if preferRemote {
                    let remoteRef = "refs/remotes/origin/\(name)"
                    if await verifyRef(remoteRef) {
                        return QualifiedDefaultBranchRef(fullRef: remoteRef, displayName: "origin/\(name)", branchName: name, isRemoteTracking: true)
                    }
                }
                if await verifyRef(trimmed) {
                    return QualifiedDefaultBranchRef(fullRef: trimmed, displayName: name, branchName: name, isRemoteTracking: false)
                }
                return nil
            }
            let bare: String
            if trimmed.hasPrefix("origin/") {
                bare = String(trimmed.dropFirst("origin/".count))
            } else {
                bare = trimmed
            }
            guard !bare.isEmpty, bare.utf8.first != 0x2D else { return nil }
            let remoteRef = "refs/remotes/origin/\(bare)"
            if preferRemote, await verifyRef(remoteRef) {
                return QualifiedDefaultBranchRef(fullRef: remoteRef, displayName: "origin/\(bare)", branchName: bare, isRemoteTracking: true)
            }
            let localRef = "refs/heads/\(bare)"
            if await verifyRef(localRef) {
                return QualifiedDefaultBranchRef(fullRef: localRef, displayName: bare, branchName: bare, isRemoteTracking: false)
            }
            return nil
        }

        if let defaultBranchHint, let resolved = await resolveCandidate(name: defaultBranchHint) {
            return resolved
        }
        if case .resolved(let originName) = await resolveResult(repoPath: repoPath, deadline: deadline, using: executor),
           let resolved = await resolveCandidate(name: originName) {
            return resolved
        }
        for candidate in ["main", "master", "develop"] {
            let localRef = "refs/heads/\(candidate)"
            if await verifyRef(localRef) {
                return QualifiedDefaultBranchRef(fullRef: localRef, displayName: candidate, branchName: candidate, isRemoteTracking: false)
            }
        }
        return nil
    }

    /// Resolves the origin default branch **name** for a repository — e.g.
    /// `"main"`, `"master"`, `"trunk"`. Callers construct the ref they
    /// need (`origin/<name>` for remote-tracking comparison, `<name>` for
    /// local-branch comparison) since different worktrees want different
    /// bases: the main checkout compares against `origin/<name>` to show
    /// unpushed work, while linked worktrees compare against the local
    /// `<name>` branch to show feature-branch divergence.
    ///
    /// Returns `nil` if there is no origin remote, no default branch can
    /// be identified, or resolution failed. Local only — never hits the
    /// network. First tries `git symbolic-ref --short refs/remotes/origin/HEAD`
    /// and strips the `origin/` prefix; on failure, probes `main`, `master`,
    /// `develop` in order via `git show-ref --verify`.
    public static func resolve(
        repoPath: String,
        timeout: Duration? = nil
    ) async -> String? {
        let deadline = timeout.map(GitCommandDeadline.init(timeout:))
        return await resolve(repoPath: repoPath, deadline: deadline)
    }

    static func resolve(
        repoPath: String,
        deadline: GitCommandDeadline?,
        using executor: CLIExecutor? = nil
    ) async -> String? {
        if case .resolved(let name) = await resolveResult(
            repoPath: repoPath,
            deadline: deadline,
            using: executor
        ) {
            return name
        }
        return nil
    }

    public static func resolveResult(
        repoPath: String,
        timeout: Duration? = nil
    ) async -> Resolution {
        let deadline = timeout.map(GitCommandDeadline.init(timeout:))
        return await resolveResult(repoPath: repoPath, deadline: deadline)
    }

    static func resolveResult(
        repoPath: String,
        deadline: GitCommandDeadline?,
        using executor: CLIExecutor? = nil
    ) async -> Resolution {
        let symbolicTimeout: Duration?
        do {
            symbolicTimeout = try deadline?.remaining()
        } catch {
            return .failed
        }
        let symbolic: CLIOutput
        do {
            symbolic = try await GitRunner.captureAll(
                args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
                at: repoPath,
                timeout: symbolicTimeout,
                using: executor
            )
        } catch {
            return .failed
        }
        if symbolic.exitCode == 0 {
            let trimmed = symbolic.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("origin/") {
                let name = String(trimmed.dropFirst("origin/".count))
                if !name.isEmpty, name.utf8.first != 0x2D { return .resolved(name) }
            } else if !trimmed.isEmpty, trimmed.utf8.first != 0x2D {
                // Defensive: git returned an unexpected shape. Use the raw
                // value rather than failing outright.
                return .resolved(trimmed)
            }
        } else if !isMissingSymbolicRef(symbolic) {
            return .failed
        }

        // Probe fallback. show-ref --verify exits 0 if the ref exists, 1 if
        // absent, and >1 (e.g. 128) on repository or I/O errors. We check
        // `refs/remotes/origin/<name>` directly so a local branch of the same
        // name doesn't false-positive.
        for candidate in ["main", "master", "develop"] {
            let candidateTimeout: Duration?
            do {
                candidateTimeout = try deadline?.remaining()
            } catch {
                return .failed
            }
            let captured: CLIOutput
            do {
                captured = try await GitRunner.captureAll(
                    args: ["show-ref", "--verify", "--quiet", "refs/remotes/origin/\(candidate)"],
                    at: repoPath,
                    timeout: candidateTimeout,
                    using: executor
                )
            } catch {
                return .failed
            }
            if captured.exitCode == 0 { return .resolved(candidate) }
            if captured.exitCode != 1 { return .failed }
        }

        return .absent
    }

    /// Distinguishes a clean missing/non-symbolic `refs/remotes/origin/HEAD`
    /// from a fatal repository, lock, or I/O error. Under `TECH-5` (`LC_ALL=C`),
    /// Git exits 128 with `"is not a symbolic ref"` when the ref is absent;
    /// exit 1 covers `--quiet` and test stubs.
    private static func isMissingSymbolicRef(_ output: CLIOutput) -> Bool {
        if output.exitCode == 1 { return true }
        return output.exitCode == 128 && output.stderr.contains("is not a symbolic ref")
    }
}
