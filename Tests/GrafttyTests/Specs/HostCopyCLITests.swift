import Foundation
import Testing
@testable import GrafttyCLI
import GrafttyKit
import GrafttyProtocol

struct HostCopyCLITests {
    @Test func commandAcceptsCopyOperands() throws {
        for operands in [["./local:file", "Build Mac:/tmp/out"], ["runner:logs/test.bin", "."],
                         ["runner:logs/test.bin", "Build Mac:Downloads/"]] {
            _ = try GrafttyCLI.parseAsRoot(["host", "cp"] + operands)
        }
        #expect(throws: (any Error).self) {
            _ = try GrafttyCLI.parseAsRoot(["host", "cp", "one", "two"])
        }
    }

    @Test("@spec REMOTE-13.81: When a user runs graftty host cp with a paired host as either or both endpoints, the CLI shall copy one regular file through the selected connections and publish the destination only after receiving the complete file.")
    func copyAcrossLocalAndPairedEndpoints() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func host(_ label: String, _ byte: UInt8) throws -> RemoteMacConnectionSummary {
            try .init(deviceID: .init(value: "id-\(byte)"), fingerprint: .init(rawBytes: Data(repeating: byte, count: 32)),
                      label: label, lastKnownHost: nil, state: .connected)
        }
        let first = try host("Build Mac", 1), second = try host("runner", 2)
        var sessions: [RemoteMacConnectionSummary.ID: HostFileSessions] = [:]
        for peer in [first, second] {
            let home = root.appendingPathComponent(peer.label)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            sessions[peer.id] = HostFileSessions(baseDirectory: home.path)
        }
        let name = "artifact: data.bin"
        let source = root.appendingPathComponent(name), result = root.appendingPathComponent("result")
        let bytes = Data((0..<(HostFileRequest.chunkSize * 2 + 31)).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: source)
        for (from, to) in [(source.path, "Build Mac:"), ("id-1:" + name, "runner:copy"), ("runner:copy", result.path)] {
            let cmd = try #require(try GrafttyCLI.parseAsRoot(["host", "cp", from, to]) as? HostCopy)
            try await cmd.run(hosts: [first, second]) { request in
                let frame = try JSONEncoder().encode(request)
                #expect(frame.count < 1 << 20)
                guard case let .hostFile(host, action) = try JSONDecoder().decode(NotificationMessage.self, from: frame),
                      let receiver = sessions[host] else { throw HostFileError("Unexpected host") }
                let reply = ResponseMessage.hostFile(try await receiver.handle(action))
                return try JSONDecoder().decode(ResponseMessage.self, from: JSONEncoder().encode(reply))
            }
        }
        #expect(try Data(contentsOf: result) == bytes)
    }

    @Test(arguments: [true, false])
    func concurrentDestinationChangeSurvivesCommit(existing: Bool) async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("result")
        if existing { try Data().write(to: output) }
        let files = HostFileSessions(baseDirectory: root.path)
        guard case let .destination(id) = try await files.handle(.openDestination(path: "result", filename: "src", size: 0)) else {
            throw HostFileError("No destination handle")
        }
        let other = Data("concurrent edit".utf8)
        try other.write(to: output)
        await #expect(throws: HostFileError.self) { try await files.handle(.commit(id)) }
        #expect(try Data(contentsOf: output) == other)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["result"])
    }

    @Test func interruptedCopyPreservesDestinationAndRemovesStagedBytes() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source"), output = root.appendingPathComponent("output")
        try Data(repeating: 9, count: HostFileRequest.chunkSize + 1).write(to: source)
        let original = Data("previous contents".utf8)
        try original.write(to: output)
        let files = HostFileSessions(baseDirectory: root.path)
        await #expect(throws: (any Error).self) {
            try await HostCopy.copy(source: "source", destination: "output", read: { request in
                if case .read(_, let offset) = request, offset > 0 { throw HostFileError("Connection lost") }
                return try await files.handle(request)
            }, write: { try await files.handle($0) })
        }
        #expect(try Data(contentsOf: output) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["output", "source"])
        try Data().write(to: source)
        try await HostCopy.copy(source: "source", destination: "output", read: { try await files.handle($0) },
                                write: { try await files.handle($0) })
        #expect(try Data(contentsOf: output).isEmpty)
    }
}
