import UIKit
import SwiftUI
import RoyalVNCKit

/// Maps iPadOS hardware keyboard events to VNC keysyms.
///
/// Two parallel APIs feed in:
/// - SwiftUI `.onKeyPress` (iOS 17+) — preferred, gets key phases
/// - `UIPress` from a responder — fallback for press events not caught
///   by SwiftUI (e.g. modifier-only presses)
///
/// Note on unmapped keys: `VNCKeyCode.keyCodesFrom(characters:)` handles
/// the bulk of printable input. For non-printable named keys we explicitly
/// translate; a miss returns nil and the event is swallowed.
@MainActor
public enum VNCKeyMapping {
    // MARK: - UIPress path (physical keyboard via UIResponder)

    public static func map(_ press: UIPress) -> VNCKeyCode? {
        guard let key = press.key else { return nil }

        if let named = mapNamed(key.keyCode) { return named }

        let chars = key.characters
        if !chars.isEmpty, let first = VNCKeyCode.keyCodesFrom(characters: chars).first {
            return first
        }
        return nil
    }

    private static func mapNamed(_ code: UIKeyboardHIDUsage) -> VNCKeyCode? {
        switch code {
        case .keyboardReturnOrEnter: return .return
        case .keyboardDeleteOrBackspace: return .delete
        case .keyboardDeleteForward: return .forwardDelete
        case .keyboardTab: return .tab
        case .keyboardEscape: return .escape
        case .keyboardUpArrow: return .upArrow
        case .keyboardDownArrow: return .downArrow
        case .keyboardLeftArrow: return .leftArrow
        case .keyboardRightArrow: return .rightArrow
        case .keyboardHome: return .home
        case .keyboardEnd: return .end
        case .keyboardPageUp: return .pageUp
        case .keyboardPageDown: return .pageDown
        case .keyboardInsert: return .insert
        case .keyboardLeftShift: return .shift
        case .keyboardRightShift: return .rightShift
        case .keyboardLeftControl: return .control
        case .keyboardRightControl: return .rightControl
        case .keyboardLeftAlt: return .option
        case .keyboardRightAlt: return .rightOption
        case .keyboardLeftGUI: return .command
        case .keyboardRightGUI: return .rightCommand
        case .keyboardSpacebar: return .space
        case .keyboardF1: return .f1
        case .keyboardF2: return .f2
        case .keyboardF3: return .f3
        case .keyboardF4: return .f4
        case .keyboardF5: return .f5
        case .keyboardF6: return .f6
        case .keyboardF7: return .f7
        case .keyboardF8: return .f8
        case .keyboardF9: return .f9
        case .keyboardF10: return .f10
        case .keyboardF11: return .f11
        case .keyboardF12: return .f12
        default: return nil
        }
    }
}

/// SwiftUI view modifier that forwards hardware keyboard events to the
/// current session. Attach to the root session view.
public struct VNCKeyboardForwarding: ViewModifier {
    @Environment(VNCSessionController.self) private var session
    @FocusState private var isFocused: Bool

    public init() {}

    public func body(content: Content) -> some View {
        content
            .focusable()
            .focused($isFocused)
            .onAppear { isFocused = true }
            .onKeyPress(phases: [.down, .up, .repeat]) { keyPress in
                guard let code = Self.mapKeyPress(keyPress) else {
                    return .ignored
                }
                switch keyPress.phase {
                case .down:
                    session.sendKey(code, down: true)
                case .up:
                    session.sendKey(code, down: false)
                case .repeat:
                    // SwiftUI collapses repeats — we emulate by firing an
                    // up/down pair so keyboard-accelerator use (Cmd-W
                    // spam in a terminal) behaves.
                    session.sendKey(code, down: false)
                    session.sendKey(code, down: true)
                default: break
                }
                return .handled
            }
    }

    private static func mapKeyPress(_ keyPress: KeyPress) -> VNCKeyCode? {
        switch keyPress.key {
        case .return: return .return
        case .delete: return .delete
        case .deleteForward: return .forwardDelete
        case .tab: return .tab
        case .escape: return .escape
        case .upArrow: return .upArrow
        case .downArrow: return .downArrow
        case .leftArrow: return .leftArrow
        case .rightArrow: return .rightArrow
        case .home: return .home
        case .end: return .end
        case .pageUp: return .pageUp
        case .pageDown: return .pageDown
        case .space: return .space
        default:
            let chars = String(keyPress.characters)
            return VNCKeyCode.keyCodesFrom(characters: chars).first
        }
    }
}

public extension View {
    func vncKeyboardForwarding() -> some View {
        modifier(VNCKeyboardForwarding())
    }
}
