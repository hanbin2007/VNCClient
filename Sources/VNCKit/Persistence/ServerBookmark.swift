import Foundation
import SwiftData

@Model
public final class ServerBookmark {
    @Attribute(.unique) public var id: UUID
    public var displayName: String
    public var host: String
    public var port: Int
    public var username: String?
    /// Stable Bonjour service name if this bookmark was auto-discovered;
    /// nil for manually added servers. Used to match a bookmark back to its
    /// re-appearance after the network drops.
    public var bonjourServiceName: String?
    public var lastConnectedAt: Date?
    public var createdAt: Date
    /// Scaling, color depth, forward shortcuts — stored inline rather than
    /// a separate model to keep the schema flat for iPad-local use.
    public var preferredColorDepth: Int
    public var isScalingEnabled: Bool
    public var forwardKeyboardShortcuts: Bool
    public var isClipboardRedirectionEnabled: Bool

    public init(
        id: UUID = UUID(),
        displayName: String,
        host: String,
        port: Int = 5900,
        username: String? = nil,
        bonjourServiceName: String? = nil,
        preferredColorDepth: Int = 24,
        isScalingEnabled: Bool = false,
        forwardKeyboardShortcuts: Bool = true,
        isClipboardRedirectionEnabled: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.host = host
        self.port = port
        self.username = username
        self.bonjourServiceName = bonjourServiceName
        self.createdAt = Date()
        self.lastConnectedAt = nil
        self.preferredColorDepth = preferredColorDepth
        self.isScalingEnabled = isScalingEnabled
        self.forwardKeyboardShortcuts = forwardKeyboardShortcuts
        self.isClipboardRedirectionEnabled = isClipboardRedirectionEnabled
    }
}
