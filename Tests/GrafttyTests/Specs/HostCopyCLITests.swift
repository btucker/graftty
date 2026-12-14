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
        let endpoints = sessions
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
                      let receiver = endpoints[host] else { throw HostFileError("Unexpected host") }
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

    @Test func cancelledSourceOpenClosesWithoutOpeningDestination() async throws {
        let id = UUID()
        let operation = Task {
            let (closed, signal) = AsyncStream<Void>.makeStream()
            do {
                try await HostCopy.copy(source: "source", destination: "dest", read: { request in
                    if case .openSource = request {
                        withUnsafeCurrentTask { $0?.cancel() }
                        return .source(id, size: 1)
                    }
                    #expect(request == .close(id))
                    signal.yield()
                    return .ok
                }, write: { _ in
                    Issue.record("Cancelled copy contacted the destination")
                    throw HostFileError("Unexpected destination request")
                })
                Issue.record("Expected cancellation")
            } catch is CancellationError {}
            signal.finish()
            var iterator = closed.makeAsyncIterator()
            #expect(await iterator.next() != nil)
        }
        try await operation.value
    }

    @Test func replacingSharedFileUsesPrivatePermissions() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("shared").path
        try Data().write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        let files = HostFileSessions(baseDirectory: root.path)
        guard case let .destination(id) = try await files.handle(.openDestination(path: path, filename: "src", size: 0)) else {
            throw HostFileError("No destination handle")
        }
        #expect(try await files.handle(.commit(id)) == .ok)
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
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

    @Test("@spec REMOTE-36.25: When copying between paired file endpoints, the CLI shall overlap one next read with the pending append and commit only after the last acknowledgement.", .timeLimit(.minutes(1)))
    func overlapsReadButSerializesAppends() async throws {
        let input = UUID(), output = UUID()
        let (events, signal) = AsyncStream<Void>.makeStream()
        var writes = [Int64]()
        try await HostCopy.copy(source: "a", destination: "b", read: { request in
            switch request {
            case .openSource: return .source(input, size: 3)
            case .read(input, 0): return .bytes(Data([1]))
            case .read(input, 1):
                signal.yield()
                return .bytes(Data([2, 3]))
            case .close(input): return .ok
            default: throw HostFileError("Unexpected read")
            }
        }, write: { request in
            switch request {
            case .openDestination: return .destination(output)
            case .append(output, 0, Data([1])):
                var iterator = events.makeAsyncIterator()
                #expect(await iterator.next() != nil)
                writes.append(0)
            case .append(output, 1, Data([2, 3])): writes.append(1)
            case .commit(output): #expect(writes == [0, 1])
            default: throw HostFileError("Unexpected write")
            }
            return .ok
        })
        #expect(writes == [0, 1])
    }
}
