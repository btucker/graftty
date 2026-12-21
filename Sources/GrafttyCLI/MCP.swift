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
                try SocketClient.sendExpectingResponse(message)
            }.value
        }
        return GrafttyMCPServer(
            callerIdentity: callerIdentity,
            dependencies: GrafttyMCPServer.Dependencies(send: socketSend)
        )
    }
}
