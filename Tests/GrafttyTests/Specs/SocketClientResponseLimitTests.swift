import Foundation
import struct GrafttyProtocol.RemoteMacConnectionSummary
import ArgumentParser
import Testing
@testable import GrafttyCLI
import enum GrafttyKit.NotificationMessage
import class GrafttyKit.SocketServer
import enum GrafttyKit.SocketIO

@Suite("SocketClient response limits")
struct SocketClientResponseLimitTests {
    @Test func productionResponseLimitIsSixteenMiB() {
        #expect(SocketClient.maxResponseBytes == 16 * 1024 * 1024)
    }

    @Test func oversizedReadMapsToSpecificCLIErrorBeforeDecoding() {
        do {
            _ = try SocketClient.decodeResponse(
                SocketIO.CappedRead(data: Data("partial json".utf8), exceededCap: true)
            )
            Issue.record("Expected responseTooLarge")
        } catch let error as CLIError {
            if case .responseTooLarge(let maxBytes) = error {
                #expect(maxBytes == SocketClient.maxResponseBytes)
            } else {
                Issue.record("Expected responseTooLarge, got \(error)")
            }
        } catch {
            Issue.record("Expected responseTooLarge, got \(error)")
        }
    }

    @Test("""
    @spec ATTN-3.3: If the host does not respond before the request deadline plus one second, then the CLI shall report the receive timeout duration and exit with code 1.
    """)
    func readDeadlineMapsToTimeout() throws {
        #expect(
            SocketClient.socketTimeoutSeconds
                == SocketServer.defaultRequestTimeoutSeconds + 1
        )
        #expect(SocketClient.socketTimeoutSeconds == 6)
        #expect(SocketClient.socketSendTimeoutSeconds == 2)
        var sockets: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer {
            close(sockets[0])
            close(sockets[1])
        }
        #expect(SocketClient.configureSocket(sockets[0]))
        var productionSendTimeout = timeval()
        var productionSendTimeoutSize = socklen_t(MemoryLayout<timeval>.size)
        #expect(getsockopt(
            sockets[0],
            SOL_SOCKET,
            SO_SNDTIMEO,
            &productionSendTimeout,
            &productionSendTimeoutSize
        ) == 0)
        #expect(productionSendTimeout.tv_sec == 2)
        var productionReceiveTimeout = timeval()
        var productionReceiveTimeoutSize = socklen_t(MemoryLayout<timeval>.size)
        #expect(getsockopt(
            sockets[0],
            SOL_SOCKET,
            SO_RCVTIMEO,
            &productionReceiveTimeout,
            &productionReceiveTimeoutSize
        ) == 0)
        #expect(productionReceiveTimeout.tv_sec == 6)

        #expect(SocketClient.configureSocket(
            sockets[0],
            sendTimeoutSeconds: 1,
            receiveTimeoutSeconds: 1
        ))
        var receiveTimeout = timeval()
        var receiveTimeoutSize = socklen_t(MemoryLayout<timeval>.size)
        #expect(getsockopt(
            sockets[0],
            SOL_SOCKET,
            SO_RCVTIMEO,
            &receiveTimeout,
            &receiveTimeoutSize
        ) == 0)
        #expect(receiveTimeout.tv_sec == 1)

        let timedOutRead = SocketIO.readCapped(
            fd: sockets[0],
            cap: SocketClient.maxResponseBytes
        )
        #expect(timedOutRead.data.isEmpty)
        #expect(
            timedOutRead.readError == EAGAIN
                || timedOutRead.readError == EWOULDBLOCK
        )
        do {
            _ = try SocketClient.decodeResponse(timedOutRead)
            Issue.record("Expected socketTimeout")
        } catch let error as CLIError {
            guard case .socketTimeout = error else {
                Issue.record("Expected socketTimeout, got \(error)")
                return
            }
        } catch {
            Issue.record("Expected socketTimeout, got \(error)")
        }

        let interactive = NotificationMessage.sendPane(path: "/tmp/worktree", index: 1, text: "test", pressEnter: false)
        #expect(interactive.hostConfirmationTimeoutSeconds == 75)
        let host = RemoteMacConnectionSummary.ID(deviceID: .init(value: "runner"),
            fingerprint: try .init(rawBytes: Data(repeating: 0, count: 32)))
        let read = NotificationMessage.hostFile(host: host, request: .read(UUID(), offset: 0))
        #expect(read.hostConfirmationTimeoutSeconds == nil)
        #expect(read.fileTransferTimeoutSeconds == 35)
        do {
            _ = try SocketClient.decodeResponse(timedOutRead, receiveTimeoutSeconds: 76)
            Issue.record("Expected the approval deadline to expire")
        } catch {
            #expect(String(describing: error) == "Socket error: Connection timed out after 76 seconds")
        }

        var errors: [String] = []
        do {
            _ = try CLIEnv.sendRequest(
                .teamList(callerWorktree: "/tmp/wt"),
                using: { _ in throw CLIError.socketTimeout },
                writeError: { errors.append($0) }
            )
            Issue.record("Expected ExitCode(1)")
        } catch let exitCode as ExitCode {
            #expect(exitCode.rawValue == 1)
        } catch {
            Issue.record("Expected ExitCode(1), got \(error)")
        }
        #expect(errors == ["Connection timed out after 6 seconds"])
    }

    @Test("""
    @spec ATTN-3.8: When the application closes a control-socket request without a response before the receive deadline, the CLI shall report the premature close rather than claim that the full receive deadline elapsed, and shall say that the request may still finish.
    """)
    func immediateEOFIsNotMisreportedAsTimeout() {
        do {
            _ = try SocketClient.decodeResponse(
                SocketIO.CappedRead(
                    data: Data(),
                    exceededCap: false,
                    readError: nil
                )
            )
            Issue.record("Expected socketClosedWithoutResponse")
        } catch let error as CLIError {
            guard case .socketClosedWithoutResponse = error else {
                Issue.record(
                    "Expected socketClosedWithoutResponse, got \(error)"
                )
                return
            }
            #expect(
                error.description
                    == "Graftty closed the control connection without a response. "
                    + "It may still finish the request, so check before repeating anything that makes a change."
            )
        } catch {
            Issue.record("Expected socketClosedWithoutResponse, got \(error)")
        }
    }

    @Test("@spec ATTN-2.41: When the application signals that a request waits for approval on the Mac, the CLI shall say so on standard error at once, before the response arrives, and shall print nothing extra for a request that needs no approval.")
    func approvalWaitIsAnnouncedBeforeTheResponse() throws {
        func exchange(_ lines: [String]) throws -> [String] {
            var sockets: [Int32] = [-1, -1]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
            defer { sockets.forEach { close($0) } }
            // Without the notice the reply never comes, so fail instead of waiting forever.
            var limit = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(sockets[0], SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            var pending = lines
            func sendNext() throws {
                guard !pending.isEmpty else { return }
                try SocketIO.writeAll(fd: sockets[1], string: pending.removeFirst() + "\n")
                if pending.isEmpty { shutdown(sockets[1], Int32(SHUT_WR)) }
            }
            try sendNext()
            var printed: [String] = []
            // The reply is only written once the notice has been printed.
            let response = try SocketClient.readResponse(fd: sockets[0]) {
                printed.append($0)
                try? sendNext()
            }
            #expect(response == .ok)
            return printed
        }
        #expect(try exchange(["", #"{"type":"ok"}"#]) == [SocketClient.approvalNotice])
        #expect(try exchange([#"{"type":"ok"}"#]) == [])
        #expect(SocketClient.approvalNotice.hasPrefix("Waiting for approval on this Mac"))
    }
}
