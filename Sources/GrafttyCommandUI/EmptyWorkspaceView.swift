#if os(macOS)
import SwiftUI

/// The Mac's main area while no worktree is selected, which is also the first screen of a new install.
public struct EmptyWorkspaceView: View {
    private let hasProjects: Bool
    private let onAddProject: () -> Void
    private let onAddPath: (String) -> Void
    @State private var isTargeted = false

    public init(hasProjects: Bool, onAddProject: @escaping () -> Void, onAddPath: @escaping (String) -> Void) {
        self.hasProjects = hasProjects
        self.onAddProject = onAddProject
        self.onAddPath = onAddPath
    }

    static func folders(in urls: [URL]) -> [String] {
        urls.filter(\.isFileURL)
            .map { $0.path(percentEncoded: false) }
            .map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
            .filter { path in
                // Follows a symbolic link, as the folder panel and the sidebar do.
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
            }
    }

    public var body: some View {
        ContentUnavailableView {
            Label(hasProjects ? "No Worktree Selected" : "Add your first project",
                  systemImage: hasProjects ? "terminal" : "folder.badge.plus")
        } description: {
            Text(hasProjects
                 ? "Select a worktree from the sidebar, or add a project."
                 : "Choose a folder on this Mac or drop one here. Each task then gets a worktree, a separate copy of the project on its own branch.")
        } actions: {
            Button("\(ProjectActionLabels.addProject)…", action: onAddProject)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("workspace.empty.addProject")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .overlay {
            if isTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.tint, lineWidth: 2)
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let folders = Self.folders(in: urls)
            // Adding can open an alert, which must not hold up the end of the drag.
            Task { @MainActor in folders.forEach(onAddPath) }
            return !folders.isEmpty
        } isTargeted: { isTargeted = $0 }
    }
}
#endif
