import ArgumentParser
import Foundation
import GrafttyKit

struct Open: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Open a file or URL on the device controlling this pane",
        discussion: """
        Links and files open on the device controlling the pane: a phone, a tablet, or a Mac, including a Mac \
        controlling it from another Mac. Otherwise, or if that Mac's Graftty is older or it connects \
        through another Mac, they open on this host.

        localhost always means this host, whichever device opens the link. Other devices can't open addresses \
        such as 0.0.0.0, so use localhost.

        A Mac opens links and files on arrival. A phone or tablet opens a link while its pane is in front, and \
        lists links and files under Browser. Open on <host> is the viewer's own choice to open a link on the host.

        Success means sent, not opened. Another device has 15 minutes to open it. A file opened on another Mac \
        is a temporary copy, so edits don't reach the original.
        """
    )

    @Argument(help: "File path or HTTP(S) URL. Files for another device are limited to 20 MB; HTML includes only that file.")
    var target: String

    func run() throws {
        let resource = try OpenResourceTarget.resolve(target)
        let path = resource.isFileURL ? resource.path : resource.absoluteString
        let environment = ProcessInfo.processInfo.environment
        let worktree = try Self.worktreePath(environment: environment, resolve: CLIEnv.resolveWorktree)
        try CLIEnv.expectOk(CLIEnv.sendRequest(Self.request(
            path: worktree, target: path, environment: environment
        )), for: "open")
        // Enqueue acknowledgment is not browser or authentication completion.
    }

    // The host resolves registered pane membership, even after the shell changes cwd.
    static func worktreePath(environment: [String: String], resolve: () throws -> String) rethrows -> String {
        if let session = environment["ZMX_SESSION"], !session.isEmpty { return "" }
        return try resolve()
    }

    static func request(path: String, target: String, environment: [String: String]) -> NotificationMessage {
        .offerResource(path: path, target: target, paneSessionName: environment["ZMX_SESSION"])
    }
}
