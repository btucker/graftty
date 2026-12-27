import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import GrafttyKit

@Suite("@spec PERF-1.104: When WebServer accepts a client TCP connection, it shall enable TCP_NODELAY on the child socket so back-to-back WebSocket terminal and control frames do not stall behind Nagle and delayed ACK.")
@MainActor
struct WebServerTCPNoDelayTests {
    @Test func acceptedChildSocketEnablesTCPNoDelay() async throws {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let tcpNoDelayPromise = loop.makePromise(of: Int32.self)
        let acceptedChild = loop.makePromise(of: Channel.self)
        defer {
            tcpNoDelayPromise.fail(CancellationError())
            acceptedChild.fail(CancellationError())
        }
        let server = WebServer(
            config: .init(
                port: 0,
                zmxExecutable: URL(fileURLWithPath: "/dev/null"),
                zmxDir: URL(fileURLWithPath: "/tmp")
            ),
            auth: .init(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        server.onChildChannelAcceptedForTests = { child in
            acceptedChild.succeed(child)
            child.getOption(ChannelOptions.tcpOption(.tcp_nodelay)).whenComplete { result in
                switch result {
                case .success(let value):
                    tcpNoDelayPromise.succeed(Int32(value))
                case .failure(let error):
                    tcpNoDelayPromise.fail(error)
                }
            }
        }
        try await server.startAsync()
        do {
            guard case let .listening(_, port) = server.status else {
                Issue.record("WebServer did not enter listening state")
                await server.stopAsync()
                return
            }

            let client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connect(host: "127.0.0.1", port: port)
                .get()
            do {
                let tcpNoDelay = try await tcpNoDelayPromise.futureResult.get()
                // POSIX/Darwin boolean getsockopt returns non-zero (XNU returns TF_NODELAY = 4; Linux returns 1).
                #expect(tcpNoDelay != 0)
            } catch {
                try? await client.close().get()
                throw error
            }
            try? await client.close().get()
            let child = try await acceptedChild.futureResult.get()
            try? await child.close().get()
        } catch {
            await server.stopAsync()
            throw error
        }
        await server.stopAsync()
    }
}
