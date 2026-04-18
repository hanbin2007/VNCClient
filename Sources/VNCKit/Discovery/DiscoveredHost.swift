import Foundation
import Network

/// A VNC server seen on the local network via Bonjour `_rfb._tcp`.
///
/// `serviceName` is the stable Bonjour instance name — we dedupe on this
/// rather than resolved IP so the same Mac advertising on IPv4 and IPv6
/// shows up once.
public struct DiscoveredHost: Identifiable, Hashable, Sendable {
    public let id: String
    public let serviceName: String
    public let endpoint: NWEndpoint
    public let txtRecord: [String: String]

    public var displayHostName: String {
        switch endpoint {
        case let .hostPort(host, _):
            switch host {
            case let .name(name, _):
                return name
            case let .ipv4(addr):
                return "\(addr)"
            case let .ipv6(addr):
                return "\(addr)"
            @unknown default:
                return "\(host)"
            }
        case let .service(name, _, _, _):
            return name
        default:
            return "\(endpoint)"
        }
    }

    public var port: Int {
        if case let .hostPort(_, p) = endpoint {
            return Int(p.rawValue)
        }
        return 5900
    }

    public init(
        id: String,
        serviceName: String,
        endpoint: NWEndpoint,
        txtRecord: [String: String] = [:]
    ) {
        self.id = id
        self.serviceName = serviceName
        self.endpoint = endpoint
        self.txtRecord = txtRecord
    }
}
