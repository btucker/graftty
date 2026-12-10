import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Finds the loopback server of an agy process launched through Graftty's wrapper.
public struct AntigravityServerBinder: Sendable {
    let tokenDirectory: URL
    let listeningPorts: @Sendable (Int32) -> [Int]
    let servesConversation: @Sendable (_ conversationID: String, _ port: Int, _ token: String) -> Bool
    let isAlive: @Sendable (Int32) -> Bool

    public init(
        tokenDirectory: URL = Self.defaultTokenDirectory(),
        listeningPorts: @escaping @Sendable (Int32) -> [Int] = {
            ProcessListeningPortReader.listeningLoopbackTCPPorts(ofPID: $0)
        },
        servesConversation: @escaping @Sendable (String, Int, String) -> Bool = {
            AntigravityAgentClient.servesConversation($0, port: $1, token: $2)
        },
        isAlive: @escaping @Sendable (Int32) -> Bool = { TeamPresenceMonitor.kernelIsAlive($0) }
    ) {
        self.tokenDirectory = tokenDirectory
        self.listeningPorts = listeningPorts
        self.servesConversation = servesConversation
        self.isAlive = isAlive
    }

    public static func defaultTokenDirectory(stateDirectory: URL = AppState.defaultDirectory) -> URL {
        stateDirectory.appendingPathComponent("antigravity-servers", isDirectory: true)
    }

    /// @spec AGENT-6.175
    public func bind(pid: Int32, conversationID: String) -> TeamAgentTransport? {
        guard pid > 0, isAlive(pid) else { return nil }
        let path = tokenDirectory.appendingPathComponent("\(pid).token").path
        guard let token = readToken(path),
              let port = listeningPorts(pid).first(where: { servesConversation(conversationID, $0, token) })
        else { return nil }
        removeExitedCredentials(except: pid)
        return .antigravity(port: port, conversationID: conversationID, tokenPath: path)
    }

    public static func readToken(atPath path: String) -> String? {
        AntigravityServerBinder().readToken(path)
    }

    func readToken(_ path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        guard name.hasSuffix(".token"), let pid = Int32(name.dropLast(".token".count)), pid > 0,
              path == tokenDirectory.appendingPathComponent("\(pid).token").path,
              let directory = try? LocalIPC.openOwnedDirectory(tokenDirectory.path) else { return nil }
        defer { close(directory) }
        guard let data = try? LocalIPC.readRegularFile(directoryFD: directory, name: name, limit: 256, privateMode: true),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return token
    }

    public static func ownsLoopbackPort(_ port: Int, pid: Int32, start: Int64?) -> Bool {
        guard pid > 0, let start, (1...65535).contains(port),
              ProcessIdentityReader.startTimeMicroseconds(ofPID: pid) == start,
              ProcessListeningPortReader.listeningLoopbackTCPPorts(ofPID: pid).contains(port)
        else { return false }
        return ProcessIdentityReader.startTimeMicroseconds(ofPID: pid) == start
    }

    private func removeExitedCredentials(except pid: Int32) {
        guard let directory = try? LocalIPC.openOwnedDirectory(tokenDirectory.path) else { return }
        defer { close(directory) }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: tokenDirectory.path)) ?? [] {
            guard name.hasSuffix(".token"), let owner = Int32(name.dropLast(".token".count)),
                  owner > 0, owner != pid, !isAlive(owner) else { continue }
            unlinkat(directory, name, 0)
        }
    }
}
