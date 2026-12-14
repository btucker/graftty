import Foundation
import GrafttyProtocol

// MARK: - ClientIdentityStore

/// Persists the client SSH identity across launches.
public typealias ClientIdentityStore = RemoteIdentityKeyStore<ClientIdentityFile>

public enum ClientIdentityFile: RemoteIdentityFileLocation {
    public static let fileName = "client-identity.json"
}
