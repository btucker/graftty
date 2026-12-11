import GrafttyProtocol

@MainActor
public protocol PanePreviewClienting: AnyObject {
    var sessionName: String { get }
    func start()
    func suspend()
    func resume()
    func stop()
    func setVisibility(_ visibility: TerminalVisibility)
}

public extension PanePreviewClienting {
    func setVisibility(_ visibility: TerminalVisibility) {}
}

@MainActor
public final class PanePreviewClientPool<Client: PanePreviewClienting> {
    public typealias Factory = (_ sessionName: String) -> Client

    public private(set) var clients: [String: Client] = [:]

    private let makeClient: Factory

    public init(makeClient: @escaping Factory) {
        self.makeClient = makeClient
    }

    public func update(layout: PaneLayoutNode, maxLivePreviews: Int = .max) {
        update(sessions: Array(layout.leaves.prefix(max(0, maxLivePreviews)).map(\.sessionName)))
    }

    /// Keeps exactly these sessions live, stopping the rest.
    public func update(sessions wantedSessionNames: [String]) {
        let wanted = Set(wantedSessionNames)

        let removed = clients.keys.filter { !wanted.contains($0) }
        for sessionName in removed {
            clients[sessionName]?.stop()
            clients.removeValue(forKey: sessionName)
        }

        for sessionName in wantedSessionNames where clients[sessionName] == nil {
            let client = makeClient(sessionName)
            clients[sessionName] = client
            client.setVisibility(.preview)
            client.start()
        }
    }

    public func stopAll() {
        for client in clients.values {
            client.stop()
        }
        clients.removeAll()
    }

    public func suspendAll() {
        for client in clients.values {
            client.setVisibility(.hidden)
            client.suspend()
        }
    }

    public func resumeAll() {
        for client in clients.values {
            client.setVisibility(.preview)
            client.resume()
        }
    }
}

#if canImport(UIKit)
extension SessionClient: PanePreviewClienting {}
#endif
