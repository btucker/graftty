import ArgumentParser
import Foundation
import GrafttyKit
import GrafttyProtocol

/// Requests a native preview on the pane leader without terminal drawing.
struct Image: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "preview", abstract: "Preview files and web pages on the device leading this pane", aliases: ["image"])
    @Argument(help: "Local files or HTTP(S) URLs. Up to 20 files, 20 MB per file and 50 MB total.")
    var paths: [String]
    @Option(name: .long, help: "Legacy option, accepted but ignored by the native preview.")
    var width: Int?
    @Option(name: .long, help: "Legacy option, accepted but ignored by the native preview.")
    var pad: Int = 12

    func validate() throws {
        guard (1...FilePreviewLoader.maximumFiles).contains(paths.count) else {
            throw ValidationError("Choose between 1 and 20 files to preview.")
        }
    }

    func run() throws {
        let environment = ProcessInfo.processInfo.environment
        let worktree = try Open.worktreePath(environment: environment, resolve: CLIEnv.resolveWorktree)
        let urls = paths.map { WorktreePreviewItem.webURL($0) ?? URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
        try CLIEnv.expectOk(CLIEnv.sendRequest(.previewFiles(
            path: worktree, targets: urls.map { $0.isFileURL ? $0.path : $0.absoluteString }, paneSessionName: environment["ZMX_SESSION"]
        )), for: "preview")
        // Acknowledges a preview request, not that the user viewed it.
    }
}
