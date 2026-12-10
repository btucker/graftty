import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Single source of truth for how Graftty components resolve the
/// control-socket path. Both the CLI (for sending messages) and the
/// app (for exposing `GRAFTTY_SOCK` to spawned shells) should agree.
///
/// Policy:
///   - If `$GRAFTTY_SOCK` is set AND non-empty, use that value.
///   - Otherwise, fall back to `<ApplicationSupport>/Graftty/graftty.sock`.
///
/// The non-empty check matters because shells treat `export FOO=""` as
/// "FOO exists as empty string" — sourcing a `.env` with a blank
/// `GRAFTTY_SOCK=` line previously made the CLI try to `connect()` to
/// `""`, which fails with ENOENT and surfaces as the misleading
/// "Graftty is not running" message (per `ATTN-3.1`). Treating empty
/// as unset matches Andy's obvious intent.
public enum SocketPathResolver {
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaultDirectory: URL = AppState.defaultDirectory
    ) -> String {
        if let v = environment["GRAFTTY_SOCK"], !v.isEmpty {
            return v
        }
        #if os(Linux)
        if let runtime = environment["XDG_RUNTIME_DIR"], runtime.hasPrefix("/") {
            return URL(fileURLWithPath: runtime).appendingPathComponent("graftty/graftty.sock").path
        }
        #endif
        return defaultDirectory.appendingPathComponent("graftty.sock").path
    }
    #if canImport(Darwin)
    /// Existing Mac installations used the app state directory for the socket
    /// without giving the directory a private mode.
    public static func prepareMacDefaultDirectory() throws {
        let directory = AppState.defaultDirectory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            let fd = try LocalIPC.openOwnedDirectory(directory.path, disallowedMode: 0o022)
            defer { close(fd) }
            guard fchmod(fd, 0o700) == 0 else { throw LocalIPC.posixError() }
        } catch let error as POSIXError {
            throw SocketServerError.socketSetupFailed(errno: error.code.rawValue)
        } catch {
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            let code: Int32
            if let underlying, underlying.domain == NSPOSIXErrorDomain, let value = Int32(exactly: underlying.code) {
                code = value
            } else {
                code = EIO
            }
            throw SocketServerError.socketSetupFailed(errno: code)
        }
    }
    #endif
}
