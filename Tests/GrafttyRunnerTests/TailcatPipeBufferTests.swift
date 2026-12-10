#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
@testable import GrafttyTailcat
import Testing

@Suite("TailcatPipe socketpair buffers")
struct TailcatPipeBufferTests {
    @Test("""
    @spec REMOTE-36.20: When TailcatPipe creates its internal AF_UNIX socketpair, the application shall configure SO_SNDBUF and SO_RCVBUF to 262,144 bytes on both ends and use at least a 64 KiB SocketBridge staging buffer.
    """)
    func configuresSocketPairBuffersAndBridgeStaging() throws {
        #expect(TailcatPipe.socketBufferSize == 262_144)
        #expect(TailcatPipe.bridgeStagingBufferSize >= 64 * 1024)
        #expect(TailcatPipe.bridgeStagingBufferSize <= 128 * 1024)

        let sockets = try TailcatPipe.makeSocketPair()
        defer {
            for fd in sockets {
                #if canImport(Darwin)
                _ = Darwin.close(fd)
                #else
                _ = Glibc.close(fd)
                #endif
            }
        }

        let expectedSendFloor = Self.expectedSocketBufferFloor(sysctlPath: "/proc/sys/net/core/wmem_max")
        let expectedRecvFloor = Self.expectedSocketBufferFloor(sysctlPath: "/proc/sys/net/core/rmem_max")

        for fd in sockets {
            var sendBuf: Int32 = 0
            var sendLen = socklen_t(MemoryLayout<Int32>.size)
            #expect(getsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBuf, &sendLen) == 0)
            #expect(sendBuf >= expectedSendFloor)

            var recvBuf: Int32 = 0
            var recvLen = socklen_t(MemoryLayout<Int32>.size)
            #expect(getsockopt(fd, SOL_SOCKET, SO_RCVBUF, &recvBuf, &recvLen) == 0)
            #expect(recvBuf >= expectedRecvFloor)

            let flags = fcntl(fd, F_GETFD)
            #expect((flags & FD_CLOEXEC) != 0)

            #if canImport(Darwin)
            var noSigPipe: Int32 = 0
            var noSigPipeLen = socklen_t(MemoryLayout<Int32>.size)
            #expect(getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, &noSigPipeLen) == 0)
            #expect(noSigPipe != 0)
            #endif
        }
    }

    private static func expectedSocketBufferFloor(sysctlPath: String) -> Int32 {
        #if os(Linux)
        if let raw = try? String(contentsOfFile: sysctlPath, encoding: .utf8),
           let limit = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           limit > 0 {
            let doubled = limit > Int32.max / 2 ? Int32.max : limit * 2
            return min(TailcatPipe.socketBufferSize, doubled)
        }
        #endif
        return TailcatPipe.socketBufferSize
    }
}
