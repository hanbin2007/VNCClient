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

    /// Translate a raw HID usage code to a VNC keysym. The `GCKeyboard`
    /// path doesn't give us a `.characters` string, so printable keys must
    /// be resolved straight from the HID code. Shift / Caps modification
    /// is not applied here — `GCKeyboard.keyChangedHandler` fires for
    /// modifier keys independently, so we always emit the base (unshifted)
    /// keysym and let the remote side assemble the shifted character.
    public static func keysym(forHIDUsage raw: Int) -> VNCKeyCode? {
        guard let hid = UIKeyboardHIDUsage(rawValue: raw) else { return nil }
        if let named = mapNamed(hid) { return named }
        if let ascii = usLayoutASCII(for: hid) {
            return VNCKeyCode(asciiCharacter: ascii)
        }
        return nil
    }

    /// US-layout base character for a printable HID usage. Used when we
    /// only have the HID code (GCKeyboard path); the UIPress path already
    /// has `UIKey.characters` so it doesn't need this.
    private static func usLayoutASCII(for hid: UIKeyboardHIDUsage) -> UInt8? {
        switch hid {
        // Letters a–z (HID 0x04–0x1D)
        case .keyboardA: return UInt8(ascii: "a")
        case .keyboardB: return UInt8(ascii: "b")
        case .keyboardC: return UInt8(ascii: "c")
        case .keyboardD: return UInt8(ascii: "d")
        case .keyboardE: return UInt8(ascii: "e")
        case .keyboardF: return UInt8(ascii: "f")
        case .keyboardG: return UInt8(ascii: "g")
        case .keyboardH: return UInt8(ascii: "h")
        case .keyboardI: return UInt8(ascii: "i")
        case .keyboardJ: return UInt8(ascii: "j")
        case .keyboardK: return UInt8(ascii: "k")
        case .keyboardL: return UInt8(ascii: "l")
        case .keyboardM: return UInt8(ascii: "m")
        case .keyboardN: return UInt8(ascii: "n")
        case .keyboardO: return UInt8(ascii: "o")
        case .keyboardP: return UInt8(ascii: "p")
        case .keyboardQ: return UInt8(ascii: "q")
        case .keyboardR: return UInt8(ascii: "r")
        case .keyboardS: return UInt8(ascii: "s")
        case .keyboardT: return UInt8(ascii: "t")
        case .keyboardU: return UInt8(ascii: "u")
        case .keyboardV: return UInt8(ascii: "v")
        case .keyboardW: return UInt8(ascii: "w")
        case .keyboardX: return UInt8(ascii: "x")
        case .keyboardY: return UInt8(ascii: "y")
        case .keyboardZ: return UInt8(ascii: "z")
        // Top-row digits 1–9, 0 (HID 0x1E–0x27)
        case .keyboard1: return UInt8(ascii: "1")
        case .keyboard2: return UInt8(ascii: "2")
        case .keyboard3: return UInt8(ascii: "3")
        case .keyboard4: return UInt8(ascii: "4")
        case .keyboard5: return UInt8(ascii: "5")
        case .keyboard6: return UInt8(ascii: "6")
        case .keyboard7: return UInt8(ascii: "7")
        case .keyboard8: return UInt8(ascii: "8")
        case .keyboard9: return UInt8(ascii: "9")
        case .keyboard0: return UInt8(ascii: "0")
        // US-layout symbols (unshifted character; remote applies Shift)
        case .keyboardHyphen: return UInt8(ascii: "-")
        case .keyboardEqualSign: return UInt8(ascii: "=")
        case .keyboardOpenBracket: return UInt8(ascii: "[")
        case .keyboardCloseBracket: return UInt8(ascii: "]")
        case .keyboardBackslash: return UInt8(ascii: "\\")
        case .keyboardSemicolon: return UInt8(ascii: ";")
        case .keyboardQuote: return UInt8(ascii: "'")
        case .keyboardGraveAccentAndTilde: return UInt8(ascii: "`")
        case .keyboardComma: return UInt8(ascii: ",")
        case .keyboardPeriod: return UInt8(ascii: ".")
        case .keyboardSlash: return UInt8(ascii: "/")
        default: return nil
        }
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

