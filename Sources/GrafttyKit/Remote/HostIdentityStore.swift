import Foundation
import GrafttyProtocol

// MARK: - HostIdentityStore

/// @spec REMOTE-1.1
/// When a host starts remote access for the first time, the application shall generate and persist a host identity key before accepting pairing requests.
public typealias HostIdentityStore = RemoteIdentityKeyStore<HostIdentityFile>

public enum HostIdentityFile: RemoteIdentityFileLocation {
    public static let fileName = "host-identity.json"

    public static var defaultDirectory: URL {
        AppState.defaultDirectory
            .appendingPathComponent("Remote")
    }
}
