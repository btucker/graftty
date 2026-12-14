import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Zero-subprocess metadata snapshots of a repository's local Git state used by
/// `WorktreeStatsStore` to invalidate cached default-branch results and
/// deduplicate fetch-induced origin-ref watcher notifications without spawning
/// `git` or triggering iCloud dataless file materialization.
enum OriginMetadataInspector {

    /// Maximum size of tiny Git pointer files (`HEAD`) read when already
    /// materialized on disk.
    private static let maxPointerFileBytes: Int64 = 4096

    /// Upper bound on entries scanned under `refs/remotes/origin` or
    /// `logs/refs/remotes/origin`. Larger repositories fail open (return `nil`)
    /// rather than suppressing watcher notifications or stalling I/O.
    private static let maxEnumeratedEntries = 4096

    /// Dedicated utility queue for recursive origin-ref metadata scans so they
    /// never block `@MainActor` or contend with `OffMainIO`'s serial inbox queue.
    private static let ioQueue = DispatchQueue(
        label: "com.graftty.origin-metadata",
        qos: .utility,
        attributes: .concurrent
    )

    /// A local remote edit changes the common config even when no refs change.
    static func configSignature(repoPath: String) async -> TeamFileSignature? {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                let directory = GitdirResolver.resolveCommonGitDirectory(repoPath: repoPath)
                continuation.resume(returning: directory.flatMap { TeamFileSignature(path: $0 + "/config") })
            }
        }
    }

    /// Captures metadata that can change the answer of
    /// `GitOriginDefaultBranch.resolveResult(repoPath:)`.
    ///
    /// Tracks only existence (not mtime/inode) for `origin/{main,master,develop}`
    /// when `refs/remotes/origin/HEAD` is absent or non-symbolic, so ordinary
    /// `git fetch` updates advancing an existing default ref do not spuriously
    /// invalidate the cache while adding/removing `origin`, changing
    /// `origin/HEAD`, or creating/deleting fallback refs always do.
    struct DefaultBranchFingerprint: Equatable, Sendable {
        let config: TeamFileSignature?
        let originHeadSignature: TeamFileSignature?
        let originHeadContents: String?
        let packedRefs: TeamFileSignature?
        let reftableList: TeamFileSignature?
        let hasOriginMain: Bool
        let hasOriginMaster: Bool
        let hasOriginDevelop: Bool

        static func capture(repoPath: String) -> Self? {
            guard let commonDir = GitdirResolver.resolveCommonGitDirectory(repoPath: repoPath) else {
                return nil
            }
            let originDir = commonDir + "/refs/remotes/origin"
            let originHeadPath = originDir + "/HEAD"
            let (headSignature, headContents) = statAndReadSmallFile(path: originHeadPath)
            // When `refs/remotes/origin/HEAD` is a symbolic origin ref,
            // `GitOriginDefaultBranch` resolves directly from it and never
            // probes fallback refs. Skipping fallback existence flags avoids a
            // spurious one-time invalidation when the first `git fetch`
            // materializes a previously packed `origin/main` as a loose ref.
            let checkFallbacks = headContents?.hasPrefix("ref: refs/remotes/origin/") != true
            return Self(
                config: TeamFileSignature(path: commonDir + "/config"),
                originHeadSignature: headSignature,
                originHeadContents: headContents,
                packedRefs: TeamFileSignature(path: commonDir + "/packed-refs"),
                reftableList: TeamFileSignature(path: commonDir + "/reftable/tables.list"),
                hasOriginMain: checkFallbacks && pathExists(originDir + "/main"),
                hasOriginMaster: checkFallbacks && pathExists(originDir + "/master"),
                hasOriginDevelop: checkFallbacks && pathExists(originDir + "/develop")
            )
        }
    }

    /// Compact 32-byte digest of a repository's on-disk `origin` remote-tracking
    /// refs and reflogs. Used to recognize delayed watcher events (macOS FSEvents
    /// or Linux metadata polling) caused by Graftty's own `performRepoFetch`,
    /// while ensuring any ref update after fetch (including during an in-flight
    /// stats compute) produces a different digest and runs a trailing refresh.
    struct OriginRefStateFingerprint: Equatable, Sendable {
        let digest: Data

        static func captureOffMain(repoPath: String) async -> Self? {
            await withCheckedContinuation { continuation in
                ioQueue.async {
                    continuation.resume(returning: capture(repoPath: repoPath))
                }
            }
        }

        static func capture(repoPath: String) -> Self? {
            guard let commonDir = GitdirResolver.resolveCommonGitDirectory(repoPath: repoPath) else {
                return nil
            }
            let originRefsDir = commonDir + "/refs/remotes/origin"
            let originLogsDir = commonDir + "/logs/refs/remotes/origin"
            guard let refs = enumerateSignatures(under: originRefsDir),
                  let logs = enumerateSignatures(under: originLogsDir) else {
                return nil
            }
            let (headSignature, headContents) = statAndReadSmallFile(path: originRefsDir + "/HEAD")
            var hasher = SHA256()
            updateHash(&hasher, tag: "packed", signature: TeamFileSignature(path: commonDir + "/packed-refs"))
            updateHash(&hasher, tag: "reftable", signature: TeamFileSignature(path: commonDir + "/reftable/tables.list"))
            updateHash(&hasher, tag: "headSig", signature: headSignature)
            updateHash(&hasher, tag: "headBody", string: headContents)
            updateHash(&hasher, tag: "refs", entries: refs)
            updateHash(&hasher, tag: "logs", entries: logs)
            return Self(digest: Data(hasher.finalize()))
        }
    }

    /// Zero-subprocess check for whether a repository is shallow, matching
    /// `git rev-parse --is-shallow-repository` by inspecting
    /// `<gitCommonDir>/shallow` via `stat(2)`.
    ///
    /// Returns `nil` (deferring to Git) when `GIT_SHALLOW_FILE` is set in the
    /// environment, the repository's common Git directory cannot be resolved
    /// safely without materializing iCloud placeholders, or `shallow` cannot
    /// be stated as a materialized regular file.
    static func isShallowRepository(repoPath: String) -> Bool? {
        guard ProcessInfo.processInfo.environment["GIT_SHALLOW_FILE"] == nil else {
            return nil
        }
        guard let commonDir = GitdirResolver.resolveCommonGitDirectory(repoPath: repoPath) else {
            return nil
        }
        var st = stat()
        if stat(commonDir + "/shallow", &st) != 0 {
            return errno == ENOENT ? false : nil
        }
        guard MaterializedFilesystemEntry.isRegularFile(st) else {
            return nil
        }
        return st.st_size > 0
    }

    private struct Entry {
        let relativePath: String
        let signature: TeamFileSignature
    }

    private static func pathExists(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0
    }

    private static func statAndReadSmallFile(path: String) -> (TeamFileSignature?, String?) {
        var st = stat()
        guard stat(path, &st) == 0 else { return (nil, nil) }
        let signature = TeamFileSignature(st)
        guard MaterializedFilesystemEntry.isRegularFile(st),
              Int64(st.st_size) <= maxPointerFileBytes,
              let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            return (signature, nil)
        }
        return (signature, contents)
    }

    /// Bounded POSIX directory walk that never descends into iCloud `SF_DATALESS`
    /// directories and fails open (`nil`) on any non-`ENOENT` error, transient
    /// `.lock` file, or entry-count overflow.
    private static func enumerateSignatures(under directory: String) -> [Entry]? {
        var dirStat = stat()
        if stat(directory, &dirStat) != 0 {
            return (errno == ENOENT || errno == ENOTDIR) ? [] : nil
        }
        guard MaterializedFilesystemEntry.isDirectory(dirStat) else {
            return nil
        }
        var entries: [Entry] = []
        guard walkDirectory(basePath: directory, relativePrefix: "", into: &entries) else {
            return nil
        }
        entries.sort { $0.relativePath < $1.relativePath }
        return entries
    }

    private static func walkDirectory(
        basePath: String,
        relativePrefix: String,
        into entries: inout [Entry]
    ) -> Bool {
        guard let dir = opendir(basePath) else { return false }
        defer { closedir(dir) }

        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                return errno == 0
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { buffer in
                String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            if entries.count >= maxEnumeratedEntries || name.hasSuffix(".lock") {
                return false
            }
            let fullPath = basePath + "/" + name
            let relativePath = relativePrefix.isEmpty ? name : relativePrefix + "/" + name
            var st = stat()
            guard stat(fullPath, &st) == 0 else { return false }
            entries.append(Entry(relativePath: relativePath, signature: TeamFileSignature(st)))
            if (st.st_mode & S_IFMT) == S_IFDIR {
                // Fail open on dataless subdirectories rather than opening them
                // and triggering iCloud materialization.
                guard MaterializedFilesystemEntry.isDirectory(st) else { return false }
                guard walkDirectory(basePath: fullPath, relativePrefix: relativePath, into: &entries) else {
                    return false
                }
            }
        }
    }

    private static func updateHash(_ hasher: inout SHA256, tag: String, string: String?) {
        hasher.update(data: Data(tag.utf8))
        hasher.update(data: Data([0]))
        if let string {
            hasher.update(data: Data([1]))
            hasher.update(data: Data(string.utf8))
        } else {
            hasher.update(data: Data([0]))
        }
        hasher.update(data: Data([0]))
    }

    private static func updateHash(_ hasher: inout SHA256, tag: String, signature: TeamFileSignature?) {
        hasher.update(data: Data(tag.utf8))
        hasher.update(data: Data([0]))
        if let sig = signature {
            hasher.update(data: Data([1]))
            updateSignature(&hasher, sig)
        } else {
            hasher.update(data: Data([0]))
        }
        hasher.update(data: Data([0]))
    }

    private static func updateHash(_ hasher: inout SHA256, tag: String, entries: [Entry]) {
        hasher.update(data: Data(tag.utf8))
        hasher.update(data: Data([0]))
        for entry in entries {
            hasher.update(data: Data(entry.relativePath.utf8))
            hasher.update(data: Data([0]))
            updateSignature(&hasher, entry.signature)
            hasher.update(data: Data([0]))
        }
        hasher.update(data: Data([0]))
    }

    private static func updateSignature(_ hasher: inout SHA256, _ sig: TeamFileSignature) {
        withUnsafeBytes(of: sig.device.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.fileNumber.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.size.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.modificationSeconds.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.modificationNanoseconds.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.changeSeconds.littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: sig.changeNanoseconds.littleEndian) { hasher.update(bufferPointer: $0) }
    }
}
