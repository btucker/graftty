import Darwin
import Foundation
import SystemConfiguration

struct WebAddress: Identifiable {
    enum Network { case local, tailscale }

    let id: String
    let label: String
    let network: Network

    static func network(_ address: String) -> Network? {
        var bytes = [UInt8](repeating: 0, count: 16)
        if inet_pton(AF_INET, address, &bytes) == 1 {
            switch (bytes[0], bytes[1]) {
            case (100, 64...127): return .tailscale
            case (10, _), (127, _), (172, 16...31), (192, 168): return .local
            default: return nil
            }
        }
        guard inet_pton(AF_INET6, address, &bytes) == 1 else { return nil }
        if bytes.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) { return .tailscale }
        if bytes[0] & 0xfe == 0xfc || address == "::1" { return .local }
        return nil
    }

    static func available() -> [Self] {
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        var labels: [String: String] = [:]
        for interface in interfaces {
            if let name = SCNetworkInterfaceGetBSDName(interface) {
                labels[name as String] = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String?
            }
        }
        return LANAddress.interfaces().compactMap { name, address in
            guard let type = network(address) else { return nil }
            let label = type == .tailscale ? "Tailscale" : name == "lo0" ? "This Mac" : labels[name] ?? name
            return Self(id: address, label: label, network: type)
        }.sorted { $0.label == $1.label ? $0.id < $1.id : $0.label < $1.label }
    }
}
