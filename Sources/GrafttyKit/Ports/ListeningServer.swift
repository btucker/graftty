import Foundation
import GrafttyProtocol

/// The process that answers on a port.
public struct ListeningServer: Equatable, Sendable {
    public let binding: PortBinding
    let startTime: Int64
    let arguments: [String]
    let folder: String?

    init(binding: PortBinding, startTime: Int64, arguments: [String], folder: String?) {
        self.binding = binding
        self.startTime = startTime
        self.arguments = arguments
        self.folder = folder
    }

    /// Development servers often restart themselves when a file changes.
    func isRestart(of earlier: Self) -> Bool {
        guard !arguments.isEmpty, folder != nil else { return false }
        return command == earlier.command && folder == earlier.folder
            && binding.processName == earlier.binding.processName
    }

    /// `go run` starts the program from a new build folder each time.
    private var command: [String] {
        guard let program = arguments.first, program.contains("/go-build") else { return arguments }
        return [URL(fileURLWithPath: program).lastPathComponent] + arguments.dropFirst()
    }

    func isSameProcess(as other: Self) -> Bool {
        binding.pid == other.binding.pid && startTime == other.startTime
    }
}

struct ListeningServerReader: Sendable {
    var read: @Sendable (PortBinding) -> ListeningServer?
    var isListening: @Sendable (ListeningServer) async -> Bool
    /// The programs that listen on exactly this loopback address. macOS lets them share the port with a server that
    /// listens on every address, and local connections then reach them instead of that server.
    var exactListeners: @Sendable (PortBinding) async -> Set<Int32> = { _ in [] }

    static let live = Self(
        read: { binding in
            guard let startTime = ProcessIdentityReader.startTimeMicroseconds(ofPID: binding.pid) else { return nil }
            return ListeningServer(binding: binding, startTime: startTime,
                                   arguments: ProcessArguments.read(pid: binding.pid)?.arguments ?? [],
                                   folder: PIDCwdReader.cwd(ofPID: binding.pid))
        },
        isListening: { server in
            let binding = server.binding
            guard ProcessIdentityReader.startTimeMicroseconds(ofPID: binding.pid) == server.startTime else { return false }
            let sockets = await PortScanner.platformSocketScanner().listeningSockets(pids: [binding.pid]) ?? []
            let listeners = sockets.map(PortScanner.listenerBinding).filter { $0.port == binding.port }
            // A server can start accepting network connections without a new process, and that needs the host's approval.
            return listeners.contains { $0.host == binding.host }
                && (binding.scope == .lan || listeners.allSatisfy { $0.scope == .loopback })
        },
        exactListeners: { binding in
            #if canImport(Darwin)
            let everyProcess = Set(ProcessTreeWalker().children().values.joined())
            let sockets = await PortScanner.platformSocketScanner().listeningSockets(pids: everyProcess) ?? []
            return Set(sockets.filter { $0.port == binding.port && $0.address == binding.host }.map(\.pid))
            #else
            return []
            #endif
        }
    )
}
