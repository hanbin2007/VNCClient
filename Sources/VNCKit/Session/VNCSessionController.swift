import Foundation
import CoreGraphics
import Observation
import RoyalVNCKit

/// Main-actor Observable facade around `RoyalVNCKit.VNCConnection`.
///
/// One controller per active session. The underlying `VNCConnection`
/// expects a delegate; we are that delegate and forward state into
/// `@Observable` properties the UI subscribes to.
///
/// Concurrency: `VNCConnection` invokes delegate methods on an unspecified
/// queue, so every delegate method bounces to the main actor before
/// touching observable state.
@MainActor
@Observable
public final class VNCSessionController: NSObject {
    public enum Status: Sendable, Equatable {
        case idle
        case connecting
        case authenticating
        case connected(size: CGSize)
        case reconnecting(attempt: Int)
        case disconnected(error: String?)
    }

    public private(set) var status: Status = .idle
    public private(set) var latestFrame: CGImage?
    public private(set) var framebufferSize: CGSize = .zero
    public private(set) var cursorImage: CGImage?
    public private(set) var cursorHotspot: CGPoint = .zero
    /// Advances whenever a framebuffer update lands. Observers use this as
    /// a cheap invalidation signal without re-reading the full image.
    public private(set) var frameTick: UInt64 = 0

    public let bookmark: ServerBookmark
    private let credentialStore: CredentialStore
    private var connection: VNCConnection?
    private var cachedPassword: String?
    /// True when the user deliberately tore down the session. Used by the
    /// background coordinator to distinguish a voluntary disconnect from a
    /// network blip that should trigger auto-reconnect.
    public private(set) var isUserInitiatedDisconnect = false

    /// Set of modifier keys the user has locked on via the floating
    /// toolbar. Each held modifier emits key-down when first locked and
    /// key-up when released. Subsequent key events layer over these.
    public private(set) var heldModifiers: Set<VNCKeyCode> = []

    /// Task that force-fails the session if the handshake doesn't
    /// produce a framebuffer within `connectTimeout`. RoyalVNCKit can
    /// silently stall when the TCP socket is closed mid-handshake by a
    /// SOCKS proxy or firewall, never emitting a disconnected event.
    private var connectTimeoutTask: Task<Void, Never>?
    private let connectTimeout: Duration = .seconds(15)

    public init(bookmark: ServerBookmark, credentialStore: CredentialStore = .init()) {
        self.bookmark = bookmark
        self.credentialStore = credentialStore
        super.init()
    }

    // MARK: - Connect / Disconnect

    public func connect(resolvedHost: String? = nil, resolvedPort: Int? = nil) {
        switch status {
        case .connected, .connecting, .authenticating:
            VNCLog.session.notice("connect() ignored; status != idle/disconnected")
            return
        default:
            break
        }

        isUserInitiatedDisconnect = false
        let host = resolvedHost ?? bookmark.host
        let port = UInt16(clamping: resolvedPort ?? bookmark.port)

        do {
            cachedPassword = try credentialStore.loadPassword(for: bookmark.id)
        } catch {
            VNCLog.session.error("Keychain read failed: \(String(describing: error), privacy: .public)")
            cachedPassword = nil
        }

        let settings = VNCConnection.Settings(
            isDebugLoggingEnabled: false,
            hostname: host,
            port: port,
            isShared: true,
            isScalingEnabled: bookmark.isScalingEnabled,
            useDisplayLink: true,
            inputMode: bookmark.forwardKeyboardShortcuts
                ? .forwardKeyboardShortcutsEvenIfInUseLocally
                : .forwardKeyboardShortcutsIfNotInUseLocally,
            isClipboardRedirectionEnabled: bookmark.isClipboardRedirectionEnabled,
            colorDepth: Self.colorDepth(from: bookmark.preferredColorDepth),
            frameEncodings: VNCFrameEncodingType.defaultFrameEncodings
        )

        let connection = VNCConnection(settings: settings)
        connection.delegate = self
        self.connection = connection
        status = .connecting
        connection.connect()
        armConnectTimeout()

        // Route hardware keyboard events (via GameController) to this
        // session. The monitor's `activeSession` is weak, so we don't
        // need a symmetric unregister — teardown of this controller
        // automatically closes the gate.
        HardwareKeyboardMonitor.shared.start()
        HardwareKeyboardMonitor.shared.activeSession = self

        // Silent-audio keep-alive. Lets the socket survive iPad lock
        // screen / background without the OS suspending us. Tolerates
        // failure — a failed start logs but doesn't block the connect.
        BackgroundAudioKeepAlive.shared.start()
    }

    /// Force-fail the session if we don't land in `.connected` within
    /// `connectTimeout`. Guards against the SOCKS/firewall silent-close
    /// path where RoyalVNCKit's socket closes without a state event.
    private func armConnectTimeout() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: connectTimeout)
            guard !Task.isCancelled else { return }
            switch self.status {
            case .connecting, .authenticating:
                VNCLog.session.error("Connect timeout after \(String(describing: self.connectTimeout), privacy: .public)")
                self.status = .disconnected(error: "Timed out — check host, port, and that no proxy is intercepting.")
                self.connection?.disconnect()
            default:
                break
            }
        }
    }

    private func cancelConnectTimeout() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
    }

    public func disconnect() {
        isUserInitiatedDisconnect = true
        connection?.disconnect()
        BackgroundAudioKeepAlive.shared.stop()
    }

    /// Called by the background coordinator to restart the session after a
    /// transparent reconnect, preserving user-intent semantics.
    public func connectForReconnect() {
        if case .disconnected = status { status = .idle }
        connect()
    }

    // MARK: - Input forwarding

    public func sendPointerMove(x: UInt16, y: UInt16) {
        guard let connection else {
            VNCLog.input.error("sendPointerMove DROPPED: connection nil at \(x, privacy: .public),\(y, privacy: .public)")
            return
        }
        VNCLog.input.debug("wire pointerMove at \(x, privacy: .public),\(y, privacy: .public)")
        connection.mouseMove(x: x, y: y)
    }

    public func sendMouse(button: MouseButton, down: Bool, x: UInt16, y: UInt16) {
        guard let connection else {
            VNCLog.input.error("wire sendMouse DROPPED: connection nil btn=\(String(describing: button), privacy: .public) \(down ? "down" : "up", privacy: .public) at \(x, privacy: .public),\(y, privacy: .public)")
            return
        }
        // Logged under input (not session) so drag traces correlate cleanly
        // with the gesture-side breadcrumbs in PointerOverlayView.
        VNCLog.input.debug("wire sendMouse \(String(describing: button), privacy: .public) \(down ? "DOWN" : "UP", privacy: .public) at \(x, privacy: .public),\(y, privacy: .public)")
        if down {
            connection.mouseButtonDown(button.rvnc, x: x, y: y)
        } else {
            connection.mouseButtonUp(button.rvnc, x: x, y: y)
        }
    }

    public func sendWheel(_ direction: WheelDirection, x: UInt16, y: UInt16, steps: UInt32 = 1) {
        connection?.mouseWheel(direction.rvnc, x: x, y: y, steps: steps)
    }

    public func sendKey(_ keyCode: VNCKeyCode, down: Bool) {
        guard let connection else {
            VNCLog.session.debug("sendKey keysym=0x\(String(keyCode.rawValue, radix: 16), privacy: .public) \(down ? "down" : "up", privacy: .public) DROPPED: connection nil (status=\(String(describing: self.status), privacy: .public))")
            return
        }
        VNCLog.session.debug("sendKey keysym=0x\(String(keyCode.rawValue, radix: 16), privacy: .public) \(down ? "down" : "up", privacy: .public)")
        if down { connection.keyDown(keyCode) } else { connection.keyUp(keyCode) }
    }

    public func sendText(_ text: String) {
        guard let connection else {
            VNCLog.session.debug("sendText '\(text, privacy: .public)' DROPPED: connection nil")
            return
        }
        let codes = VNCKeyCode.keyCodesFrom(characters: text)
        VNCLog.session.debug("sendText '\(text, privacy: .public)' → \(codes.count, privacy: .public) keysyms")
        for code in codes {
            connection.keyDown(code)
            connection.keyUp(code)
        }
    }

    // MARK: - Sticky modifier locks

    public func toggleModifierLock(_ keyCode: VNCKeyCode) {
        if heldModifiers.contains(keyCode) {
            releaseModifier(keyCode)
        } else {
            holdModifier(keyCode)
        }
    }

    public func holdModifier(_ keyCode: VNCKeyCode) {
        guard !heldModifiers.contains(keyCode) else { return }
        heldModifiers.insert(keyCode)
        connection?.keyDown(keyCode)
    }

    public func releaseModifier(_ keyCode: VNCKeyCode) {
        guard heldModifiers.contains(keyCode) else { return }
        heldModifiers.remove(keyCode)
        connection?.keyUp(keyCode)
    }

    public func releaseAllModifiers() {
        for m in heldModifiers { connection?.keyUp(m) }
        heldModifiers.removeAll()
    }

    /// Tap the given key once, layered on top of any currently-locked
    /// modifiers. Used by toolbar quick-keys (Esc, Tab, F-keys, etc.).
    public func tapKey(_ keyCode: VNCKeyCode) {
        guard let connection else { return }
        connection.keyDown(keyCode)
        connection.keyUp(keyCode)
    }

    // MARK: - Helpers

    private static func colorDepth(from bits: Int) -> VNCConnection.Settings.ColorDepth {
        switch bits {
        case 8: .depth8Bit
        case 16: .depth16Bit
        case 24: .depth24Bit
        default: .depth24Bit
        }
    }
}

public enum MouseButton: Sendable {
    case left, middle, right

    var rvnc: VNCMouseButton {
        switch self {
        case .left: .left
        case .middle: .middle
        case .right: .right
        }
    }
}

public enum WheelDirection: Sendable {
    case up, down, left, right

    var rvnc: VNCMouseWheel {
        switch self {
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        }
    }
}

/// Opaque Sendable wrapper for values that can't be proven Sendable at
/// the type level (e.g. @objc enums, non-@Sendable escaping closures).
/// Callers must uphold the "accessed from one actor at a time" contract
/// themselves.
struct UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

// MARK: - VNCConnectionDelegate

extension VNCSessionController: VNCConnectionDelegate {
    public nonisolated func connection(
        _ connection: VNCConnection,
        stateDidChange connectionState: VNCConnection.ConnectionState
    ) {
        let newStatus = connectionState.status
        let errText = connectionState.error?.localizedDescription
        Task { @MainActor in
            self.applyStateChange(newStatus, errorText: errText)
        }
    }

    public nonisolated func connection(
        _ connection: VNCConnection,
        credentialFor authenticationType: VNCAuthenticationType,
        completion: @escaping (VNCCredential?) -> Void
    ) {
        // Neither the ObjC-bridged enum nor the @escaping closure are
        // marked Sendable by RoyalVNCKit, so crossing the @MainActor
        // boundary requires @unchecked boxing. The VNC delegate contract
        // calls the completion exactly once, so there's no real race.
        let authRaw = authenticationType.rawValue
        let boxedCompletion = UncheckedSendableBox(completion)
        Task { @MainActor in
            guard let authType = VNCAuthenticationType(rawValue: authRaw) else {
                boxedCompletion.value(nil)
                return
            }
            let credential = self.provideCredential(for: authType)
            boxedCompletion.value(credential)
        }
    }

    public nonisolated func connection(
        _ connection: VNCConnection,
        didCreateFramebuffer framebuffer: VNCFramebuffer
    ) {
        let size = framebuffer.cgSize
        let image = framebuffer.cgImage
        Task { @MainActor in
            self.cancelConnectTimeout()
            self.framebufferSize = size
            self.status = .connected(size: size)
            self.latestFrame = image
            self.frameTick &+= 1
        }
    }

    public nonisolated func connection(
        _ connection: VNCConnection,
        didResizeFramebuffer framebuffer: VNCFramebuffer
    ) {
        let size = framebuffer.cgSize
        let image = framebuffer.cgImage
        Task { @MainActor in
            self.framebufferSize = size
            self.latestFrame = image
            self.frameTick &+= 1
        }
    }

    public nonisolated func connection(
        _ connection: VNCConnection,
        didUpdateFramebuffer framebuffer: VNCFramebuffer,
        x: UInt16, y: UInt16,
        width: UInt16, height: UInt16
    ) {
        let image = framebuffer.cgImage
        Task { @MainActor in
            self.latestFrame = image
            self.frameTick &+= 1
        }
    }

    public nonisolated func connection(
        _ connection: VNCConnection,
        didUpdateCursor cursor: VNCCursor
    ) {
        let image = cursor.cgImage
        let hotspot = CGPoint(x: Int(cursor.hotspot.x), y: Int(cursor.hotspot.y))
        Task { @MainActor in
            self.cursorImage = image
            self.cursorHotspot = hotspot
        }
    }

    @MainActor
    private func applyStateChange(_ status: VNCConnection.Status, errorText: String?) {
        switch status {
        case .connecting:
            self.status = .connecting
        case .connected:
            // .connected(size:) is driven by didCreateFramebuffer so we don't
            // flash a zero-sized intermediate state.
            break
        case .disconnecting:
            break
        case .disconnected:
            self.cancelConnectTimeout()
            self.status = .disconnected(error: errorText)
            self.heldModifiers.removeAll()
            self.connection?.delegate = nil
            self.connection = nil
            // Tear down silent-audio keep-alive whenever the session ends —
            // the lifecycle coordinator may re-start it on a reconnect, and
            // a lingering audio session burns battery for nothing.
            BackgroundAudioKeepAlive.shared.stop()
            VNCLog.session.notice("Disconnected: \(errorText ?? "clean", privacy: .public)")
        @unknown default:
            break
        }
    }

    @MainActor
    private func provideCredential(for authType: VNCAuthenticationType) -> VNCCredential? {
        status = .authenticating
        if authType.requiresUsername {
            return VNCUsernamePasswordCredential(
                username: bookmark.username ?? "",
                password: cachedPassword ?? ""
            )
        } else if authType.requiresPassword {
            return VNCPasswordCredential(password: cachedPassword ?? "")
        } else {
            return nil
        }
    }
}
