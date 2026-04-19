import Foundation
import Observation

/// Global, user-tunable app preferences that aren't bookmark-specific.
///
/// Backed by `UserDefaults` with a single shared instance so SwiftUI views
/// can observe changes without a DI plumbing pass. Writes persist on the
/// property's `didSet`.
@MainActor
@Observable
public final class AppSettings {
    public static let shared = AppSettings()

    /// How the canvas should respond when the soft keyboard is raised.
    /// Persisted across launches.
    public var keyboardAvoidMode: KeyboardAvoidMode {
        didSet {
            guard keyboardAvoidMode != oldValue else { return }
            UserDefaults.standard.set(keyboardAvoidMode.rawValue, forKey: Keys.keyboardAvoidMode)
        }
    }

    private init() {
        let raw = UserDefaults.standard.string(forKey: Keys.keyboardAvoidMode) ?? ""
        self.keyboardAvoidMode = KeyboardAvoidMode(rawValue: raw) ?? .overlay
    }

    private enum Keys {
        static let keyboardAvoidMode = "settings.keyboardAvoidMode"
    }
}

/// Strategy for the canvas when the iOS soft keyboard animates on-screen.
/// Each mode is a different tradeoff between "keep the remote picture
/// stable" and "let me see what's under the keyboard."
public enum KeyboardAvoidMode: String, CaseIterable, Identifiable, Sendable {
    /// Default. Keyboard floats over the canvas; the canvas does not move.
    /// Matches what remote desktop apps on macOS do — the underlying pixel
    /// grid doesn't lie about where windows are, you just lose some bottom
    /// rows while typing.
    case overlay

    /// Pan the canvas up so the area directly above the keyboard stays in
    /// view. The remote framebuffer is unchanged — this is a local
    /// translation only, so absolute click targets keep their protocol
    /// coordinates but their on-screen position shifts.
    case shift

    /// Scale the canvas down so the entire framebuffer fits above the
    /// keyboard. Nothing is hidden, but the remote picture gets smaller.
    case scale

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .overlay: "Overlay"
        case .shift:   "Shift"
        case .scale:   "Scale"
        }
    }

    public var symbolName: String {
        switch self {
        case .overlay: "rectangle.on.rectangle"
        case .shift:   "rectangle.compress.vertical"
        case .scale:   "rectangle.arrowtriangle.2.inward"
        }
    }

    public var summary: String {
        switch self {
        case .overlay:
            "Keyboard floats over the canvas. Nothing moves."
        case .shift:
            "Canvas slides up so the typing target stays visible."
        case .scale:
            "Canvas shrinks to fit above the keyboard."
        }
    }
}
