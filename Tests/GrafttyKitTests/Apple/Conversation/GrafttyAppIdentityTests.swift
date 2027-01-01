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
            #expect(helper.socketFiles.count == 1)
            #expect(helper.heard == ["app"])
            #expect(helper.connectionCount == 1)
        }
    }

    @Test("@spec CHAT-2.2: While the helper belongs to a release build, if the files of a copy of the Graftty app differ from the original when the copy connects, then the helper shall refuse it, even when the copy was signed again.")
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
            let replies = try await helper.turnIntoTheApp(["become", "ask-then-become"])
            #expect(replies.allSatisfy { !$0.contains("heard") })
            #expect(helper.heard == [])
            #expect(helper.connectionCount == 0)
        }
    }

    @Test("What the app writes to its log doesn't vouch for a process that shares the connection.")
    func theAppsLogVouchesForNobody() async throws {
        try await withHelper { helper in
            // The kernel names the last writer, so each attempt is a race.
            let replies = try await helper.turnIntoTheApp(Array(repeating: "become-and-log", count: 12))
            #expect(replies.allSatisfy { !$0.contains("heard") })
            #expect(helper.heard == [])
        }
    }

    @Test("A socket that was made before its process became the app doesn't let another process in.")
    func aSocketOlderThanTheAppVouchesForNobody() async throws {
        try await withHelper { helper in
            // The kernel names the last writer, so each attempt is a race.
            let replies = try await helper.turnIntoTheApp(Array(repeating: "become-and-log-to-the-second", count: 12))
            #expect(replies.allSatisfy { !$0.contains("heard") })
            #expect(helper.heard == [])
            #expect(helper.connectionCount == 0)
        }
    }

    @Test("@spec CHAT-2.7: If the Graftty app connects to the helper and another program then runs in its process, then the helper shall ignore every request that program makes.")
    func theAppsConnectionIsNotPassedOn() async throws {
        try await withHelper { helper in
            let reply = try await FakeGrafttyApp.run(helper.app.mainExecutable, [
                "greet-then-become", helper.path, "passed on", helper.app.commandLineTool.path])
            #expect(reply == "")
            #expect(helper.heard == [])
            #expect(await helper.hasConnected())
        }
    }

    @Test func theSecondSocketTakesOneConnectionFromTheSameProcess() async throws {
        try await withHelper { helper in
            let reply = try await FakeGrafttyApp.run(helper.app.mainExecutable, ["ask-after-child", helper.path, "from the app"])
            #expect(reply == "heard from the app\n")
            #expect(helper.heard == ["from the app"])
            #expect(helper.connectionCount == 1)
            #expect(helper.socketFilesWhileOpen == [1])
        }
    }

    @Test func anUnusedSecondSocketIsRemoved() async throws {
        try await withHelper { helper in
            let reply = try await FakeGrafttyApp.run(helper.app.mainExecutable, ["never-connect-again", helper.path, ""])
            #expect(reply == "there, gone")
            #expect(helper.connectionCount == 0)
        }
    }

    @Test(arguments: [
        "../000fa5ff00112233.sock", "/tmp/000fa5ff00112233.sock", "a/000fa5ff00112233.sock", ".000fa5ff00112233.sock", "000fa5ff00112233.sock/..",
        "000fa5ff00112233", "000fa5ff001122.sock", "000FA5FF00112233.sock", "000fa5ff00112233.sock ", "000fa5ff00112233.sock\n", "000fa5ff00112233\u{0}.sock", "",
    ])
    func theAppRefusesAnyOtherNameForTheSecondSocket(name: String) {
        #expect(HelperSocketGreeting.returnSocket(in: HelperSocketGreeting.line(returnSocket: name)) == nil)
    }

    @Test func aHelperThatNeverAnswersIsNotReportedAsARefusal() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("s.sock").path
        let listener = try LocalIPC.makeUnixListener(path: path, backlog: 1)
        defer { Darwin.close(listener) }
        #expect { try HelperSocketClient.connect(to: path, patience: .seconds(1)) } throws: { error in
            (error as? POSIXError)?.code == .ETIMEDOUT
        }
    }

    @Test func aProgramThatEitherSideStartsInheritsNoConnection() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = HelperSocketGreeting.randomReturnSocket()
        let paths = ["first.sock", name].map { directory.appendingPathComponent($0).path }
        let listeners = try paths.map { try LocalIPC.makeUnixListener(path: $0, backlog: 1) }
        defer { listeners.forEach { Darwin.close($0) } }
        let helperSide = DispatchQueue(label: "helper-side")
        let firstFlags = FlagsBox()
        helperSide.async {
            var arrival = pollfd(fd: listeners[0], events: Int16(POLLIN), revents: 0)
            guard poll(&arrival, 1, 10_000) == 1, let first = HelperSocketConnection.accept(from: listeners[0]) else { return }
            firstFlags.value = [fcntl(first, F_GETFD)] + openSockets(to: paths[0]).map { fcntl($0, F_GETFD) }
            try? SocketIO.writeAll(fd: first, string: String(decoding: HelperSocketGreeting.line(returnSocket: name), as: UTF8.self) + "\n")
            Darwin.close(first)
        }
        let connection = try HelperSocketClient.connect(to: paths[0])
        defer { Darwin.close(connection) }
        let returned = try #require(HelperSocketConnection.accept(from: listeners[1]))
        defer { Darwin.close(returned) }
        helperSide.sync {}
        #expect(firstFlags.value == [FD_CLOEXEC, FD_CLOEXEC])
        #expect(fcntl(connection, F_GETFD) == FD_CLOEXEC)
        #expect(fcntl(returned, F_GETFD) == FD_CLOEXEC)
    }

    @Test func onlyASocketThatTheProcessMadeItselfCounts() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("s.sock").path
        let listener = try LocalIPC.makeUnixListener(path: path, backlog: 1)
        defer { Darwin.close(listener) }
        var address = try LocalIPC.unixAddress(path)
        let own = try HelperSocketClient.unsharedSocket()
        defer { Darwin.close(own) }
        try #require(withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(own, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0)
        let accepted = try #require(HelperSocketConnection.accept(from: listener))
        defer { Darwin.close(accepted) }
        #expect(HelperSocketConnection.isOtherEnd(of: accepted, madeBy: getpid()))

        let bystander = Process()
        bystander.executableURL = URL(fileURLWithPath: "/bin/sleep")
        bystander.arguments = ["60"]
        try bystander.run()
        defer { bystander.terminate() }
        #expect(!HelperSocketConnection.isOtherEnd(of: accepted, madeBy: bystander.processIdentifier), "it doesn't hold the socket")
        let launchd: pid_t = 1
        #expect(!HelperSocketConnection.isOtherEnd(of: accepted, madeBy: launchd), "its details can't be read")

        let survivesExec = dup(own)
        defer { Darwin.close(survivesExec) }
        #expect(!HelperSocketConnection.isOtherEnd(of: accepted, madeBy: getpid()), "one of two descriptors isn't close-on-exec")
    }

    @Test func theAppConnectsNoSocketThatAnotherProgramInherited() throws {
        let inherited = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        let otherHolder = dup(inherited)
        defer { Darwin.close(otherHolder) }
        var sockets = [inherited]
        let socket = try HelperSocketClient.unsharedSocket { sockets.popLast() ?? Darwin.socket(AF_UNIX, SOCK_STREAM, 0) }
        defer { Darwin.close(socket) }
        func identity(_ fd: Int32) -> UInt64? { DarwinLibprocSocketScanner.socket(ofPID: getpid(), descriptor: fd)?.psi.soi_so }
        let connectable = try #require(identity(socket))
        #expect(connectable != identity(otherHolder))
        #expect(fcntl(socket, F_GETFD) == FD_CLOEXEC)
    }

    @Test("The greeting can't change, because running helpers outlive app updates.")
    func greetingBytes() {
        #expect(HelperSocketGreeting.line(returnSocket: "000fa5ff00112233.sock")
            == Data("graftty-chat-helper 1 000fa5ff00112233.sock".utf8))
        let name = HelperSocketGreeting.randomReturnSocket()
        #expect(HelperSocketGreeting.returnSocket(in: HelperSocketGreeting.line(returnSocket: name)) == name)
        #expect(name.utf8.count == (HelperSocket.path(sessionID: "any") as NSString).lastPathComponent.utf8.count)
        #expect(name != HelperSocketGreeting.randomReturnSocket())
    }

    @Test("The socket's name can't change, because running helpers outlive app updates.")
    func socketName() {
        let state = URL(fileURLWithPath: "/Users/me/Library/Application Support/Graftty", isDirectory: true)
        #expect(HelperSocket.path(sessionID: "3f0c4c3e-6f5f-4a53-9a52-0d2d5f1f7a10", stateDirectory: state)
            == "/Users/me/Library/Application Support/Graftty/chat/41fa2d9ec1f62071.sock")

        let longestName = String(repeating: "n", count: 31)
        let longestState = URL(fileURLWithPath: "/Users/\(longestName)/Library/Application Support/Graftty", isDirectory: true)
        let longestPath = HelperSocket.path(sessionID: "any", stateDirectory: longestState)
        #expect(longestPath.utf8.count <= SocketServer.maxPathBytes)
        let secondPath = (longestPath as NSString).deletingLastPathComponent + "/" + HelperSocketGreeting.randomReturnSocket()
        #expect(secondPath.utf8.count <= SocketServer.maxPathBytes)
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

    @Test("@spec CHAT-2.4: While the helper belongs to a release build, when it decides whether a process is the Graftty app, it shall use nothing that an agent receives through its environment, arguments or files.")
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
        let app = try await FakeGrafttyApp.make(in: FakeGrafttyApp.makeDirectory())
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

    @Test func aHelperCanExitAsSoonAsItHasStopped() async throws {
        try await withHelper { helper in
            let greeted = 8
            async let apps: Void = withThrowingTaskGroup(of: String.self) { group in
                for _ in 0..<greeted {
                    group.addTask { try await FakeGrafttyApp.run(helper.app.mainExecutable, ["never-connect-again", helper.path, ""]) }
                }
                try await group.waitForAll()
            }
            let deadline = ContinuousClock.now + .seconds(4)
            while helper.socketFiles.count <= greeted, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let folder = (helper.path as NSString).deletingLastPathComponent
            let files = helper.socketFiles.map { folder + "/" + $0 }
            #expect(files.count == greeted + 1)
            helper.socket.stop()
            let remaining = files.filter { access($0, F_OK) == 0 }
            #expect(remaining == [])
            try await apps
        }
    }

    @Test func aReplacedHelperLeavesTheNewSocket() async throws {
        try await withHelper { helper in
            let replacement = HelperSocket(
                sessionID: helper.sessionID, helperBundle: helper.app.bundle, stateDirectory: helper.state) { _ in }
            try replacement.start()
            helper.socket.stop()
            #expect(FileManager.default.fileExists(atPath: helper.path))
            replacement.stop()
            #expect(!FileManager.default.fileExists(atPath: helper.path))
        }
    }

    @Test func aHelperThatStopsWhileItsReplacementStartsLeavesTheNewSocket() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = HelperSocket.path(sessionID: "s", stateDirectory: directory)
        var lostSockets = 0
        for _ in 0..<500 {
            let sockets = (0..<2).map { _ in
                HelperSocket(sessionID: "s", helperBundle: directory, stateDirectory: directory, helperSignature: .noTeam) { _ in }
            }
            try sockets[0].start()
            DispatchQueue.concurrentPerform(iterations: 2) { index in
                if index == 0 { sockets[0].stop() } else { try? sockets[1].start() }
            }
            if !FileManager.default.fileExists(atPath: path) { lostSockets += 1 }
            sockets[1].stop()
        }
        #expect(lostSockets == 0)
    }

    @Test("@spec CHAT-2.9: If the helper cannot read its own code signature, then the helper shall report it instead of starting.")
    func anUnreadableSignatureIsReported() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = HelperSocket(
            sessionID: "s", helperBundle: directory, stateDirectory: directory, helperSignature: .unreadable) { _ in }
        defer { socket.stop() }
        #expect(throws: HelperSocketError.signatureUnreadable) { try socket.start() }
    }

    private func withHelper(_ body: (RunningHelper) async throws -> Void) async throws {
        let state = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: state) }
        let helper = try await RunningHelper(state: state)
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

private final class FlagsBox: @unchecked Sendable { var value: [Int32] = [] }

/// This process's connections to the socket at a path.
private func openSockets(to path: String) -> [Int32] {
    let open = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []
    return open.compactMap { Int32($0) }.filter { fd in
        var address = sockaddr_un()
        var size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let isConnected = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &size) }
        } == 0
        guard isConnected, address.sun_family == sa_family_t(AF_UNIX) else { return false }
        return withUnsafeBytes(of: address.sun_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == path
    }
}

private final class RunningHelper: Sendable {
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []
        private var connections = 0
        private var fileCounts: [Int] = []
        var socketFilesWhileOpen: [Int] { lock.withLock { fileCounts } }
        func countFiles(_ count: Int) { lock.withLock { fileCounts.append(count) } }
        var all: [String] { lock.withLock { texts } }
        var connectionCount: Int { lock.withLock { connections } }
        func countConnection() { lock.withLock { connections += 1 } }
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
    var connectionCount: Int { requests.connectionCount }
    var socketFilesWhileOpen: [Int] { requests.socketFilesWhileOpen }
    var socketFiles: [String] { Self.files(beside: path) }

    private static func files(beside path: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: (path as NSString).deletingLastPathComponent)) ?? []
    }

    init(state: URL) async throws {
        self.state = state
        directory = try FakeGrafttyApp.makeDirectory()
        app = try await FakeGrafttyApp.make(in: directory)
        let path = HelperSocket.path(sessionID: sessionID, stateDirectory: state)
        socket = HelperSocket(sessionID: sessionID, helperBundle: app.bundle, stateDirectory: state) { [requests] connection in
            requests.countConnection()
            let deadline = ContinuousClock.now + .seconds(2)
            while Self.files(beside: path).count > 1, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            requests.countFiles(Self.files(beside: path).count)
            for await request in connection.requests {
                let text = String(decoding: request, as: UTF8.self)
                requests.append(text)
                connection.send(Data("heard \(text)".utf8))
                connection.close()
            }
        }
        try socket.start()
    }

    func hasConnected() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(30)
        while connectionCount == 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return connectionCount == 1
    }

    /// The helper looks at each process only after it became the app.
    func turnIntoTheApp(_ behaviours: [String]) async throws -> [String] {
        let markers = behaviours.indices.map { directory.appendingPathComponent("app-\($0)").path }
        socket.acceptQueue.suspend()
        async let replies = withThrowingTaskGroup(of: String.self) { group in
            for (behaviour, marker) in zip(behaviours, markers) {
                group.addTask {
                    try await FakeGrafttyApp.run(self.app.commandLineTool, [
                        behaviour, self.path, behaviour, self.app.mainExecutable.path, marker])
                }
            }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        func haveBecomeTheApp() -> Bool { markers.allSatisfy(FileManager.default.fileExists(atPath:)) }
        let deadline = ContinuousClock.now + .seconds(30)
        while !haveBecomeTheApp(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        let areTheApp = haveBecomeTheApp()
        socket.acceptQueue.resume()
        #expect(areTheApp)
        return try await replies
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
