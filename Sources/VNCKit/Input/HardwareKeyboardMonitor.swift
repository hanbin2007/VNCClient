@preconcurrency import GameController
import Foundation
import UIKit
import RoyalVNCKit

/// Receives hardware-keyboard events via the GameController framework and
/// forwards them to the currently active VNC session.
///
/// Why GameController, not UIPress / SwiftUI `.onKeyPress`: both of those
/// require the target view to hold first responder. In this app's
/// architecture (SwiftUI host + nested UIViewRepresentable scroll / Metal
/// / gesture stack) focus lands somewhere unexpected and the handlers
/// never fire. `GCKeyboard` is independent of the responder chain — it
/// surfaces the raw HID stream as long as the app is foreground, which is
/// exactly what a remote-desktop client wants.
///
/// Gating: the monitor forwards only when `activeSession` is non-nil AND
/// its status is `.connected`. `VNCSessionController` sets this on
/// `connect()`; the weak reference clears itself when the controller is
/// deallocated — so leaving the session view implicitly silences the
/// monitor without extra plumbing.
@MainActor
public final class HardwareKeyboardMonitor: NSObject {
    public static let shared = HardwareKeyboardMonitor()

    /// Currently active session. Weak so a torn-down controller silently
    /// closes the gate.
    public weak var activeSession: VNCSessionController?

    private var boundKeyboards: Set<ObjectIdentifier> = []
    private var started = false

    private override init() { super.init() }

    /// Idempotent. First call installs notification observers and binds
    /// to any already-connected keyboard. Subsequent calls no-op.
    public func start() {
        guard !started else { return }
        started = true

        if let kb = GCKeyboard.coalesced {
            bind(kb)
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardDidConnect(_:)),
            name: .GCKeyboardDidConnect, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardDidDisconnect(_:)),
            name: .GCKeyboardDidDisconnect, object: nil
        )
        let present = GCKeyboard.coalesced != nil ? "yes" : "no"
        VNCLog.input.notice("GCKeyboard monitor started (coalescedKeyboard present: \(present, privacy: .public))")
    }

    @objc private func keyboardDidConnect(_ note: Notification) {
        guard let kb = note.object as? GCKeyboard else { return }
        bind(kb)
    }

    @objc private func keyboardDidDisconnect(_ note: Notification) {
        guard let kb = note.object as? GCKeyboard else { return }
        unbind(kb)
    }

    private func bind(_ kb: GCKeyboard) {
        let id = ObjectIdentifier(kb)
        guard !boundKeyboards.contains(id) else { return }
        boundKeyboards.insert(id)
        VNCLog.input.notice("GCKeyboard connected: \(kb.vendorName ?? "(unknown)", privacy: .public)")
        guard let input = kb.keyboardInput else {
            VNCLog.input.error("GCKeyboard has no keyboardInput; handler not installed")
            return
        }
        input.keyChangedHandler = { [weak self] _, _, keyCode, pressed in
            // Handler fires on a GameController internal queue.
            // VNCSessionController state is MainActor-isolated, so hop
            // to main before touching it.
            Task { @MainActor [weak self] in
                self?.handle(keyCode: keyCode, pressed: pressed)
            }
        }
    }

    private func unbind(_ kb: GCKeyboard) {
        let id = ObjectIdentifier(kb)
        guard boundKeyboards.remove(id) != nil else { return }
        kb.keyboardInput?.keyChangedHandler = nil
        VNCLog.input.notice("GCKeyboard disconnected: \(kb.vendorName ?? "(unknown)", privacy: .public)")
    }

    private func handle(keyCode: GCKeyCode, pressed: Bool) {
        let rawHID = Int(keyCode.rawValue)
        let phase = pressed ? "down" : "up"

        guard let session = activeSession else {
            VNCLog.input.debug("GCKb hid=\(rawHID, privacy: .public) \(phase, privacy: .public) DROPPED: no active session")
            return
        }
        guard case .connected = session.status else {
            VNCLog.input.debug("GCKb hid=\(rawHID, privacy: .public) \(phase, privacy: .public) DROPPED: session.status=\(String(describing: session.status), privacy: .public)")
            return
        }
        guard let keysym = VNCKeyMapping.keysym(forHIDUsage: rawHID) else {
            VNCLog.input.debug("GCKb hid=\(rawHID, privacy: .public) \(phase, privacy: .public) UNMAPPED")
            return
        }
        VNCLog.input.debug("GCKb hid=\(rawHID, privacy: .public) \(phase, privacy: .public) → keysym=0x\(String(keysym.rawValue, radix: 16), privacy: .public)")
        session.sendKey(keysym, down: pressed)
    }
}
