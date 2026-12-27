import GrafttyProtocol

public typealias PortBinding = GrafttyProtocol.PortBinding
public typealias BindScope = GrafttyProtocol.BindScope

extension PortBinding {
    public static func worktreePorts(from bindings: [PortBinding], requestedHost: String? = nil) -> [WorktreePort] {
        // Address selection must not narrow the consent required by a
        // multi-interface server on the same port (REMOTE-4.6).
        var lanPorts = Set<UInt16>()
        var grouped: [UInt16: PortBinding] = [:]
        for binding in bindings where binding.port > 0 {
            if binding.scope == .lan { lanPorts.insert(binding.port) }
            if let requestedHost {
                guard let address = BrowserDestination(host: binding.host, port: Int(binding.port)),
                      AgentLink.accepts(address, for: requestedHost) else { continue }
            }
            if let existing = grouped[binding.port],
               (existing.pid, existing.host) <= (binding.pid, binding.host) { continue }
            grouped[binding.port] = binding
        }
        return grouped.values.sorted { $0.port < $1.port }.map {
            WorktreePort(port: $0.port, scope: lanPorts.contains($0.port) ? .lan : .loopback, processName: $0.processName, host: $0.host)
        }
    }
}
