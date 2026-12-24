import Foundation

/// One project in the web client's project column, already merged across hosts
/// and in the shared order, so a browser shows what the Mac's column shows.
public struct WebProject: Codable, Sendable, Equatable {
    /// Where to ask for the icon (`WorktreeManagementRequest.projectIcon`).
    public struct Icon: Codable, Sendable, Equatable {
        public let repositoryID: String
        public let revision: String

        public init(repositoryID: String, revision: String) {
            self.repositoryID = repositoryID
            self.revision = revision
        }
    }

    public let id: String
    public let name: String
    public let initials: String
    public let accentHex: String?
    public let colorIndex: Int
    public let icon: Icon?
    /// The `projectID` values of the worktree rows that belong to this project.
    public let memberIDs: [String]
    public let isOnSeveralHosts: Bool
    /// Why its worktrees may be missing, such as an owning Mac that is offline.
    public let status: String?

    public init(_ project: MergedProject) {
        let shown = project.representative
        id = project.id
        name = project.name
        initials = shown.displayInitials
        accentHex = shown.accentHex
        colorIndex = shown.colorIndex
        icon = shown.iconRevision.map { Icon(repositoryID: shown.repositoryID, revision: $0) }
        memberIDs = project.members.map(\.id)
        isOnSeveralHosts = project.isOnSeveralHosts
        status = shown.ownerSubtitle(localDeviceID: nil)
    }
}
