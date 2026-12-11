import Foundation
import GrafttyProtocol
import GrafttyRemoteClient

struct RemoteMacPaneEnvironment: Sendable {
    let worktreePanesStore: WorktreePanesStore?
    let paneControlClient: PaneControlClient?

    static let empty = RemoteMacPaneEnvironment(
        worktreePanesStore: nil,
        paneControlClient: nil
    )

    var isEmpty: Bool {
        worktreePanesStore == nil && paneControlClient == nil
    }

    func close() async {
        await worktreePanesStore?.unsubscribe()
        await paneControlClient?.close()
    }

    static func build(
        remoteHost: any RemoteHostLink,
        resumeSeed: (@Sendable () async -> PanesStateResumeSeed?)? = nil,
        directDeviceIDs: (@Sendable () async -> [RemoteDeviceID])? = nil,
        onSnapshot: @escaping @Sendable ([WorktreePanes]) async -> Void = { _ in },
        onClosed: @escaping @Sendable (String) async -> Void = { _ in }
    ) async -> RemoteMacPaneEnvironment {
        enum ChannelResult: Sendable {
            case panes(Result<WorktreePanesStore, Error>)
            case control(Result<PaneControlClient, Error>)
        }
        return await withTaskGroup(of: ChannelResult.self) { group in
            group.addTask {
                do {
                    let store = try await PanesStateSubscription.open(
                        on: remoteHost,
                        resumeSeed: resumeSeed,
                        directDeviceIDs: directDeviceIDs,
                        onSnapshot: onSnapshot,
                        onClosed: onClosed
                    )
                    return .panes(.success(store))
                } catch {
                    return .panes(.failure(error))
                }
            }
            group.addTask {
                do {
                    let controlDriver = try await remoteHost.makePaneControlDriver()
                    let client = PaneControlClient(driver: controlDriver)
                    do {
                        try await client.open()
                        return .control(.success(client))
                    } catch {
                        await client.close()
                        throw error
                    }
                } catch {
                    return .control(.failure(error))
                }
            }

            var worktreePanesStore: WorktreePanesStore?
            var paneControlClient: PaneControlClient?
            var failed = false
            for await result in group {
                switch result {
                case .panes(.success(let store)):
                    worktreePanesStore = store
                case .control(.success(let client)):
                    paneControlClient = client
                case .panes(.failure), .control(.failure):
                    failed = true
                    group.cancelAll()
                }
            }

            if !failed, let worktreePanesStore, let paneControlClient {
                return RemoteMacPaneEnvironment(
                    worktreePanesStore: worktreePanesStore,
                    paneControlClient: paneControlClient
                )
            }
            await worktreePanesStore?.unsubscribe()
            await paneControlClient?.close()
            return .empty
        }
    }
}
