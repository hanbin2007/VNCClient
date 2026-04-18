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
    /// IP string produced by `BonjourResolver`; when set it takes
    /// precedence over deriving a name from the endpoint. Bonjour service
    /// endpoints otherwise surface the service *instance* name (e.g.
    /// "John's Mac") which is not a valid DNS hostname and triggers a
    /// NoSuchRecord failure if fed into NWConnection.
    public var resolvedHost: String?
    public var resolvedPort: Int?

    public var displayHostName: String {
        if let resolvedHost { return resolvedHost }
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
        if let resolvedPort { return resolvedPort }
        if case let .hostPort(_, p) = endpoint {
            return Int(p.rawValue)
        }
        return 5900
    }

    public init(
        id: String,
        serviceName: String,
        endpoint: NWEndpoint,
        txtRecord: [String: String] = [:],
        resolvedHost: String? = nil,
        resolvedPort: Int? = nil
    ) {
        self.id = id
        self.serviceName = serviceName
        self.endpoint = endpoint
        self.txtRecord = txtRecord
        self.resolvedHost = resolvedHost
        self.resolvedPort = resolvedPort
    }
}
