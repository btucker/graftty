import ArgumentParser
import Foundation
import GrafttyKit

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Run the Graftty MCP stdio JSON-RPC server"
    )

    func run() async throws {
        let server = Self.makeServer()
        try await withCLIInterruptCancellation {
            try await server.run()
        }
    }

    static func makeServer(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        workingDirectory: String = FileManager.default.currentDirectoryPath,
        send: (@Sendable (NotificationMessage) async throws -> ResponseMessage)? = nil
    ) -> GrafttyMCPServer {
        let callerIdentity = GrafttyMCPServer.CallerIdentity.capture(
            environment: environment,
            workingDirectory: workingDirectory
        )
        let socketSend: @Sendable (NotificationMessage) async throws -> ResponseMessage = send ?? { message in
            try await Task.detached {
                try sendRetainingRemoteLaunch(message) { try SocketClient.sendExpectingResponse($0) }
            }.value
        }
        return GrafttyMCPServer(
            callerIdentity: callerIdentity,
            dependencies: GrafttyMCPServer.Dependencies(send: socketSend)
        )
    }

    /// The app may have accepted a remote launch whose reply was lost. Resending it by operation ID is safe.
    static func sendRetainingRemoteLaunch(
        _ message: NotificationMessage, send: (NotificationMessage) throws -> ResponseMessage
    ) throws -> ResponseMessage {
        do {
            return try send(message)
        } catch let error as CLIError {
            guard case .remoteWorktree(_, let request) = message else { throw error }
            switch error {
            // A launch waits longer than other requests for approval, so its timeout is a `socketError`.
            case .socketTimeout, .socketClosedWithoutResponse, .socketError, .socketBusy:
                return .worktreeCreateRetry(operationID: request.operationID)
            default:
                throw error
            }
        }
    }
}
