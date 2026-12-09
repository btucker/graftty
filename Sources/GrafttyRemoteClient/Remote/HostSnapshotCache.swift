import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers

/// A host's last report, kept so its rows stay on screen while it sleeps
/// and so `panes-state-v3` reconnects can resume from `lastRevision` with
/// 0 worktree bytes when state is unchanged.
/// Local only: rows read from here are never relayed to other clients.
public struct HostSnapshotCache: Sendable {
    public struct Snapshot: Codable, Sendable, Equatable {
        public var projects: [SidebarProject]
        public var rows: [WorktreePanes]
        /// Optional `panes-state-v3` revision resume seed (retained for
        /// backwards-compatible decoding; new writes store the seed in a
        /// dedicated `<hostID>.resume.json` sibling file).
        public var resumeState: PanesStateResumeSeed?

        public init(
            projects: [SidebarProject],
            rows: [WorktreePanes],
            resumeState: PanesStateResumeSeed? = nil
        ) {
            self.projects = projects
            self.rows = rows
            self.resumeState = resumeState
        }
    }

    /// Process-wide write lock so concurrent `save` / `saveResumeState` calls
    /// from different `HostSnapshotCache` instances pointing at the same
    /// directory never interleave or clobber each other's files.
    private static let writeLock = NIOLock()

    public let directory: URL

    public init(directory: URL = PinnedHostStore.defaultDirectory.appendingPathComponent("HostSnapshots")) {
        self.directory = directory
    }

    public func url(for hostID: RemoteDeviceID) -> URL {
        let name = hostID.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "host"
        return directory.appendingPathComponent(name + ".json")
    }

    public func resumeURL(for hostID: RemoteDeviceID) -> URL {
        let name = hostID.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "host"
        return directory.appendingPathComponent(name + ".resume.json")
    }

    public func save(
        hostID: RemoteDeviceID,
        projects: [SidebarProject],
        rows: [WorktreePanes],
        resumeState: PanesStateResumeSeed? = nil
    ) throws {
        try Self.writeLock.withLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder.shared.encode(
                Snapshot(projects: projects, rows: rows, resumeState: nil)
            ).write(to: url(for: hostID), options: .atomic)
            if let resumeState {
                try JSONEncoder.shared.encode(resumeState).write(to: resumeURL(for: hostID), options: .atomic)
            }
        }
    }

    /// Persists only the v3 resume seed in its dedicated sibling file without
    /// touching or racing with sleeping-host display snapshots.
    public func saveResumeState(_ resumeState: PanesStateResumeSeed, for hostID: RemoteDeviceID) throws {
        try Self.writeLock.withLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder.shared.encode(resumeState).write(to: resumeURL(for: hostID), options: .atomic)
        }
    }

    public func load(hostID: RemoteDeviceID) -> Snapshot? {
        guard let data = try? Data(contentsOf: url(for: hostID)),
              var snapshot = try? JSONDecoder.shared.decode(Snapshot.self, from: data) else {
            return nil
        }
        if snapshot.resumeState == nil {
            snapshot.resumeState = loadResumeStateFromSibling(for: hostID)
        }
        return snapshot
    }

    public func loadResumeState(for hostID: RemoteDeviceID) -> PanesStateResumeSeed? {
        if let sibling = loadResumeStateFromSibling(for: hostID) {
            return sibling
        }
        guard let data = try? Data(contentsOf: url(for: hostID)),
              let snapshot = try? JSONDecoder.shared.decode(Snapshot.self, from: data) else {
            return nil
        }
        return snapshot.resumeState
    }

    public func remove(hostID: RemoteDeviceID) {
        Self.writeLock.withLock {
            try? FileManager.default.removeItem(at: url(for: hostID))
            try? FileManager.default.removeItem(at: resumeURL(for: hostID))
        }
    }

    private func loadResumeStateFromSibling(for hostID: RemoteDeviceID) -> PanesStateResumeSeed? {
        guard let data = try? Data(contentsOf: resumeURL(for: hostID)) else { return nil }
        return try? JSONDecoder.shared.decode(PanesStateResumeSeed.self, from: data)
    }
}
