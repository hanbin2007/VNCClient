import Foundation

public enum SessionError: LocalizedError, Sendable {
    case missingPassword
    case resolveFailed(String)
    case connectionFailed(String)
    case authenticationFailed
    case disconnectedByServer(String?)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .missingPassword: "Password required."
        case let .resolveFailed(reason): "Could not resolve server: \(reason)"
        case let .connectionFailed(reason): "Connection failed: \(reason)"
        case .authenticationFailed: "Authentication failed."
        case let .disconnectedByServer(reason): reason.map { "Disconnected: \($0)" } ?? "Server closed the connection."
        case .cancelled: "Cancelled."
        }
    }
}
