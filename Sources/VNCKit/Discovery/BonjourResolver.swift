import Foundation
import Network

/// Resolves a Bonjour `.service` endpoint to a concrete host:port the VNC
/// protocol stack can dial. RoyalVNCKit takes a hostname string + port, so
/// we open a throwaway NWConnection just far enough for `currentPath` to
/// publish the resolved remote endpoint, then cancel.
///
/// Prefers IPv4 results where available (some servers advertise v6 but the
/// client's link is v4-only on shared Wi-Fi). Falls back to v6, then to the
/// raw service name as a last resort.
public enum BonjourResolver {
    public struct Resolved: Sendable {
        public let host: String
        public let port: Int
    }

    public enum ResolveError: Error, Sendable {
        case timedOut
        case unresolved
    }

    public static func resolve(
        _ host: DiscoveredHost,
        timeout: Duration = .seconds(5)
    ) async throws -> Resolved {
        // If the endpoint is already hostPort, nothing to resolve.
        if case let .hostPort(h, p) = host.endpoint {
            return Resolved(host: hostString(h), port: Int(p.rawValue))
        }

        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .wifi
        parameters.prohibitedInterfaceTypes = [.cellular]

        let connection = NWConnection(to: host.endpoint, using: parameters)

        let resolved: Resolved = try await withThrowingTaskGroup(of: Resolved.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { cont in
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready, .preparing:
                            if let endpoint = connection.currentPath?.remoteEndpoint,
                               case let .hostPort(h, p) = endpoint {
                                cont.resume(returning: Resolved(host: hostString(h), port: Int(p.rawValue)))
                            }
                        case let .failed(error):
                            cont.resume(throwing: error)
                        case .cancelled:
                            cont.resume(throwing: ResolveError.unresolved)
                        default:
                            break
                        }
                    }
                    connection.start(queue: .global(qos: .userInitiated))
                }
            }

            group.addTask {
                try await Task.sleep(for: timeout)
                throw ResolveError.timedOut
            }

            defer {
                connection.stateUpdateHandler = nil
                connection.cancel()
                group.cancelAll()
            }

            guard let first = try await group.next() else {
                throw ResolveError.unresolved
            }
            return first
        }

        return resolved
    }

    private static func hostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case let .name(name, _):
            return name
        case let .ipv4(addr):
            return "\(addr)"
        case let .ipv6(addr):
            // Strip zone identifier (%en0) — VNC servers rarely honor it.
            let raw = "\(addr)"
            return raw.split(separator: "%").first.map(String.init) ?? raw
        @unknown default:
            return "\(host)"
        }
    }
}
