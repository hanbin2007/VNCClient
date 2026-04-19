import UIKit
import RoyalVNCKit

/// Maps iPadOS hardware keyboard events to VNC keysyms.
///
/// Single entry point: `UIPress` events delivered through the UIKit
/// responder chain. The pointer overlay view claims first responder and
/// routes `pressesBegan`/`pressesEnded` here. Using UIKit directly (rather
/// than SwiftUI `.onKeyPress`) avoids the `@FocusState` fragility that
/// kicks in when the session canvas is a UIViewRepresentable.
///
/// Note on unmapped keys: `VNCKeyCode.keyCodesFrom(characters:)` handles
/// the bulk of printable input. For non-printable named keys we explicitly
/// translate; a miss returns nil and the event is forwarded up the
/// responder chain so the system can still handle it.
@MainActor
public enum VNCKeyMapping {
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

