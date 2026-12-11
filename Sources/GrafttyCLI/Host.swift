import ArgumentParser
import Foundation
import GrafttyKit
import GrafttyProtocol

struct Host: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Work with paired Graftty hosts", subcommands: [HostCopy.self])
}

struct HostCopy: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cp", abstract: "Copy a file over a paired Graftty connection",
        discussion: """
        Use [HOST:]PATH for each operand. HOST is an exact name or device ID from
        graftty remote hosts. Quote spaces. Use the device ID for names containing
        a slash or colon. Remote paths start at the
        host's home directory unless absolute. Use ./ for local names containing
        a colon. An existing directory receives the source basename. An existing
        regular file is replaced when the copy completes.

          graftty host cp report.pdf "Studio Mac:Downloads/"
          graftty host cp runner:build/output.zip .
          graftty host cp runner:build/output.zip "Studio Mac:Downloads/"
        """)
    @Argument var source: String
    @Argument var destination: String

    struct Operand {
        let host: String?
        let path: String

        init(_ value: String) throws {
            guard !value.isEmpty, !value.utf8.contains(0) else { throw ValidationError("Provide a file path.") }
            if let colon = value.firstIndex(of: ":"), !value[..<colon].contains("/") {
                guard colon != value.startIndex else { throw ValidationError("Provide a host name before ':'.") }
                host = String(value[..<colon])
                let suffix = value[value.index(after: colon)...]
                if suffix.isEmpty || suffix == "~" { path = "." }
                else if suffix.hasPrefix("~/") { path = "./" + suffix.dropFirst(2) }
                else { path = String(suffix) }
            } else {
                host = nil
                path = value
            }
        }
    }

    func validate() throws {
        let from = try Operand(source), to = try Operand(destination)
        guard from.host != nil || to.host != nil else {
            throw ValidationError("Use HOST:PATH for at least one endpoint.")
        }
    }

    typealias Send = (HostFileRequest) async throws -> HostFileReply

    func run() async throws {
        try await withCLIInterruptCancellation {
            try await run(hosts: RemoteHosts.fetch(), send: { try CLIEnv.sendRequest($0) })
        }
    }

    func run(hosts: [RemoteMacConnectionSummary], send: @escaping (NotificationMessage) async throws -> ResponseMessage) async throws {
        let from = try Operand(source), to = try Operand(destination)
        let local = HostFileSessions(baseDirectory: FileManager.default.currentDirectoryPath)

        func endpoint(_ operand: Operand) throws -> Send {
            guard let host = operand.host else { return { try await local.handle($0) } }
            let id = try RemotePlacementTarget.resolve(host, hosts: hosts)
            return { request in
                switch try await send(.hostFile(host: id, request: request)) {
                case .hostFile(let reply): return reply
                case .error(let message): throw ValidationError("\(host): \(message)")
                default: throw ValidationError("Update the running Graftty app and the paired host to copy files.")
                }
            }
        }

        try await Self.copy(source: from.path, destination: to.path, read: endpoint(from), write: endpoint(to))
    }

    static func copy(source: String, destination: String, read: Send, write: Send) async throws {
        let unexpected = HostFileError("Invalid file transfer reply.")
        try Task.checkCancellation()
        guard case let .source(input, size) = try await read(.openSource(path: source)), size >= 0 else { throw unexpected }
        do {
            try Task.checkCancellation()
            let filename = (source as NSString).lastPathComponent
            guard case let .destination(output) = try await write(.openDestination(path: destination, filename: filename, size: size)) else {
                throw unexpected
            }
            do {
                var offset: Int64 = 0
                while offset < size {
                    try Task.checkCancellation()
                    guard case let .bytes(bytes) = try await read(.read(input, offset: offset)),
                          !bytes.isEmpty, bytes.count <= HostFileRequest.chunkSize, Int64(bytes.count) <= size - offset else { throw unexpected }
                    try Task.checkCancellation()
                    guard try await write(.append(output, offset: offset, bytes: bytes)) == .ok else { throw unexpected }
                    offset += Int64(bytes.count)
                }
                try Task.checkCancellation()
                guard try await write(.commit(output)) == .ok else { throw unexpected }
            } catch {
                _ = try? await write(.close(output))
                throw error
            }
        } catch {
            _ = try? await read(.close(input))
            throw error
        }
        _ = try? await read(.close(input))
    }
}
