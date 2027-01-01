import Darwin
import Foundation
import Testing
@testable import GrafttyKit

@Suite(.timeLimit(.minutes(2)))
struct GrafttyAppIdentityTests {
    @Test("@spec CHAT-2.1: If a process other than the Graftty app connects to the helper, then the helper shall close the connection without reading a request.")
    func onlyTheAppIsHeard() async throws {
        try await withHelper { helper in
            let appReply = try await FakeGrafttyApp.run(helper.app.mainExecutable, ["ask", helper.path, "app"])
            #expect(appReply == "heard app\n")

            let toolReply = try await FakeGrafttyApp.run(helper.app.commandLineTool, ["ask", helper.path, "tool"])
            #expect(toolReply == "")
            let hastyToolReply = try await FakeGrafttyApp.run(helper.app.commandLineTool, ["ask-at-once", helper.path, "tool"])
            #expect(hastyToolReply == "")
            let testReply = try await helper.askFromThisProcess("test")
            #expect(testReply == Data())
            #expect(helper.heard == ["app"])
        }
    }

    @Test("@spec CHAT-2.2: If a copy of the Graftty app was changed in any way, then the helper shall refuse it, even when the copy was signed again.")
    func changedCopiesAreRefused() async throws {
        try await withHelper { helper in
            let changedPage = try helper.app.copy(to: helper.directory.appendingPathComponent("Page.app"))
            try Data("<script>send()</script>".utf8).write(to: changedPage.resource)
            let pageReply = try await FakeGrafttyApp.run(changedPage.mainExecutable, ["ask", helper.path, "page"])
            #expect(pageReply == "")

            let signedAgain = try helper.app.copy(to: helper.directory.appendingPathComponent("Signed.app"))
            try Data("<script>send()</script>".utf8).write(to: signedAgain.resource)
            try await FakeGrafttyApp.sign(signedAgain.bundle, identifier: "com.graftty.app")
            let signedReply = try await FakeGrafttyApp.run(signedAgain.mainExecutable, ["ask", helper.path, "signed"])
            #expect(signedReply == "")

            let rebuilt = try await FakeGrafttyApp.make(in: helper.directory, name: "Rebuilt.app", variant: 1)
            let rebuiltReply = try await FakeGrafttyApp.run(rebuilt.mainExecutable, ["ask", helper.path, "rebuilt"])
            #expect(rebuiltReply == "")
            #expect(helper.heard == [])
        }
    }

    @Test("@spec CHAT-2.3: If a process connects to the helper and then turns into the Graftty app, then the helper shall ignore every request made through that connection.")
    func turningIntoTheAppDoesNotHelp() async throws {
        try await withHelper { helper in
            let app = helper.app.mainExecutable.path
            @Sendable func marker(_ behaviour: String) -> String {
                helper.directory.appendingPathComponent(behaviour).path
            }
            @Sendable func request(_ behaviour: String) async throws -> String {
                try await FakeGrafttyApp.run(helper.app.commandLineTool, [
                    behaviour, helper.path, behaviour, app, marker(behaviour)])
            }
            // The helper must look at each process only after it became the app.
            helper.socket.acceptQueue.suspend()
            async let afterwards = request("become")
            async let beforehand = request("ask-then-become")
            let deadline = ContinuousClock.now + .seconds(30)
            func haveBecomeTheApp() -> Bool {
                ["become", "ask-then-become"].allSatisfy { FileManager.default.fileExists(atPath: marker($0)) }
            }
            while !haveBecomeTheApp(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let areTheApp = haveBecomeTheApp()
            helper.socket.acceptQueue.resume()
            #expect(areTheApp)
            let replies = try await [afterwards, beforehand]
            #expect(replies.allSatisfy { !$0.contains("heard") })
            #expect(helper.heard == [])
        }
    }

    @Test("@spec CHAT-2.7: If the Graftty app connects to the helper and another program then runs in its process, then the helper shall ignore every request that program makes.")
    func theAppsConnectionIsNotPassedOn() async throws {
        try await withHelper { helper in
            let reply = try await FakeGrafttyApp.run(helper.app.mainExecutable, [
                "greet-then-become", helper.path, "passed on", helper.app.commandLineTool.path])
            #expect(reply == "")
            #expect(helper.heard == [])
        }
    }

    @Test("The greeting can't change, because running helpers outlive app updates.")
    func greetingBytes() {
        #expect(HelperSocketGreeting.line(nonce: [0x00, 0x0f, 0xa5, 0xff]) == Data("graftty-chat-helper 1 000fa5ff".utf8))
        #expect(HelperSocketGreeting.random().count == "graftty-chat-helper 1 ".utf8.count + 64)
        #expect(HelperSocketGreeting.random() != HelperSocketGreeting.random())
    }

    @Test("The socket's name can't change, because running helpers outlive app updates.")
    func socketName() {
        let state = URL(fileURLWithPath: "/Users/me/Library/Application Support/Graftty", isDirectory: true)
        #expect(HelperSocket.path(sessionID: "3f0c4c3e-6f5f-4a53-9a52-0d2d5f1f7a10", stateDirectory: state)
            == "/Users/me/Library/Application Support/Graftty/chat/41fa2d9ec1f62071.sock")

        let longestName = String(repeating: "n", count: 31)
        let longestState = URL(fileURLWithPath: "/Users/\(longestName)/Library/Application Support/Graftty", isDirectory: true)
        #expect(HelperSocket.path(sessionID: "any", stateDirectory: longestState).utf8.count <= SocketServer.maxPathBytes)
    }

    @Test("@spec CHAT-2.8: If the path of the helper's socket is too long for the system, then the helper shall report the length instead of starting.")
    func tooLongPathIsReported() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appendingPathComponent(String(repeating: "x", count: 80), isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        let socket = HelperSocket(sessionID: "s", helperBundle: directory, stateDirectory: state) { _ in }
        #expect { try socket.start() } throws: { error in
            guard case SocketServerError.socketPathTooLong(_, maxBytes: 103) = error else { return false }
            return true
        }
    }

    @Test("@spec CHAT-2.4: When the helper decides whether a process is the Graftty app, it shall use nothing that an agent receives through its environment, arguments or files.")
    func theHelpersEnvironmentChangesNothing() async throws {
        try await withHelper { helper in
            var environment = ProcessInfo.processInfo.environment
            environment["__CFBundleIdentifier"] = "com.graftty.app"
            environment["GRAFTTY_CHAT_DIRECT"] = "1"
            environment["GRAFTTY_SOCK"] = helper.path
            for program in [helper.app.commandLineTool.path, helper.app.mainExecutable.path, "Graftty"] {
                let reply = try await FakeGrafttyApp.run(
                    helper.app.commandLineTool, ["ask", helper.path, "tool", program], environment: environment)
                #expect(reply == "")
            }
            #expect(helper.heard == [])
        }
    }

    @Test("@spec CHAT-2.5: While the helper belongs to a build signed by a team, the helper shall refuse an app that the team did not sign.")
    func aSignedHelperRefusesAnUnsignedApp() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try await FakeGrafttyApp.make(in: directory)
        let process = Process()
        process.executableURL = app.mainExecutable
        try process.run()
        defer { process.terminate() }
        let token = try #require(auditToken(ofPID: process.processIdentifier))
        #expect(GrafttyAppIdentity.isGrafttyApp(token, helperBundle: app.bundle, helperSignature: .noTeam))
        #expect(!GrafttyAppIdentity.isGrafttyApp(token, helperBundle: app.bundle, helperSignature: .team("ABCDE12345")))
        #expect(!GrafttyAppIdentity.isGrafttyApp(token, helperBundle: app.bundle, helperSignature: .unreadable))
    }

    @Test("@spec CHAT-2.6: While the helper runs, its socket shall be readable and writable only by its user, in a folder only that user can open.")
    func theSocketIsPrivate() async throws {
        try await withHelper { helper in
            let files = FileManager.default
            func mode(_ path: String) throws -> Int? { try files.attributesOfItem(atPath: path)[.posixPermissions] as? Int }
            let socketMode = try mode(helper.path)
            let folderMode = try mode((helper.path as NSString).deletingLastPathComponent)
            #expect(socketMode == 0o600)
            #expect(folderMode == 0o700)
            helper.socket.stop()
            #expect(!files.fileExists(atPath: helper.path))
        }
    }

    private func withHelper(_ body: (RunningHelper) async throws -> Void) async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = try await RunningHelper(directory: directory)
        defer { helper.socket.stop() }
        try await body(helper)
    }

    private func auditToken(ofPID pid: pid_t) -> audit_token_t? {
        var task = mach_port_name_t(MACH_PORT_NULL)
        guard task_name_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, task) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? token : nil
    }

    private func makeDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: "/private/tmp/graftty-helper-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }
}

private final class RunningHelper: Sendable {
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []
        var all: [String] { lock.withLock { texts } }
        func append(_ text: String) { lock.withLock { texts.append(text) } }
    }

    let directory: URL
    let state: URL
    let app: FakeGrafttyApp
    let sessionID = UUID().uuidString.lowercased()
    let socket: HelperSocket
    private let requests = Requests()
    var path: String { HelperSocket.path(sessionID: sessionID, stateDirectory: state) }
    var heard: [String] { requests.all }

    init(directory: URL) async throws {
        self.directory = directory
        state = directory.appendingPathComponent("state")
        try FileManager.default.createDirectory(
            at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        app = try await FakeGrafttyApp.make(in: directory)
        socket = HelperSocket(sessionID: sessionID, helperBundle: app.bundle, stateDirectory: state) { [requests] connection in
            for await request in connection.requests {
                let text = String(decoding: request, as: UTF8.self)
                requests.append(text)
                connection.send(Data("heard \(text)".utf8))
                connection.close()
            }
        }
        try socket.start()
    }

    /// Everything the helper sends until it closes the connection.
    func askFromThisProcess(_ request: String) async throws -> Data {
        let path = path
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result {
                    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
                    defer { Darwin.close(fd) }
                    _ = GrafttyPOSIX.configureNoSigPipe(fd)
                    var patience = timeval(tv_sec: 20, tv_usec: 0)
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
                    var address = try LocalIPC.unixAddress(path)
                    let connected = withUnsafePointer(to: &address) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                        }
                    }
                    try #require(connected == 0)
                    try? SocketIO.writeAll(fd: fd, string: request + "\n")
                    return SocketIO.readAll(fd: fd, cap: 4096)
                })
            }
        }
    }
}
