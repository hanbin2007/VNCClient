import SwiftUI
import VNCKit
import RoyalVNCKit

/// Floating pill-shaped toolbar that sits above the remote screen and
/// gives the user one-tap access to the controls VNC needs but iPadOS
/// doesn't surface: modifier key locks, arrow/F keys, Ctrl-Alt-Del,
/// input-mode toggle, soft keyboard, and disconnect.
///
/// Ergonomics:
/// - Defaults to bottom-center. Dragging the handle repositions it; the
///   system-gesture inset at the very bottom is respected.
/// - Collapsed state shows only the essentials (5 buttons). Tap the
///   chevron to expand into F-keys + quick combos.
/// - Every toggle lands a haptic so the user feels the state change.
struct FloatingToolbar: View {
    let session: VNCSessionController
    @Binding var inputMode: PointerOverlayView.InputMode
    @Binding var softKeyboardActive: Bool
    let onDisconnect: () -> Void
    let onPasteClipboard: () -> Void

    @State private var isExpanded = false
    @State private var dragOffset: CGSize = .zero
    @State private var committedOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            toolbarContent
                .offset(x: committedOffset.width + dragOffset.width,
                        y: committedOffset.height + dragOffset.height)
                .position(x: geo.size.width / 2,
                          y: geo.size.height - 60)
                .gesture(
                    DragGesture()
                        .onChanged { value in dragOffset = value.translation }
                        .onEnded { value in
                            // Clamp so the toolbar can't be dragged into a
                            // corner it can't be retrieved from. A 60pt
                            // inset keeps the center near the visible area
                            // even in the worst rotation.
                            let inset: CGFloat = 60
                            let maxX = max(0, geo.size.width / 2 - inset)
                            let minY = -(geo.size.height - 120)
                            let maxY: CGFloat = 40
                            committedOffset.width = min(maxX, max(-maxX, committedOffset.width + value.translation.width))
                            committedOffset.height = min(maxY, max(minY, committedOffset.height + value.translation.height))
                            dragOffset = .zero
                        }
                )
        }
        .ignoresSafeArea(.keyboard)
        .allowsHitTesting(true)
    }

    // MARK: - Layout

    private var toolbarContent: some View {
        VStack(spacing: 8) {
            if isExpanded {
                expandedRow
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal: .move(edge: .bottom).combined(with: .opacity)
                    ))
            }
            primaryRow
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.35), radius: 20, y: 8)
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: isExpanded)
    }

    private var primaryRow: some View {
        HStack(spacing: 6) {
            inputModeToggle
            divider
            modifierGroup
            divider
            softKeyboardToggle
            expansionToggle
            disconnectButton
        }
    }

    private var expandedRow: some View {
        HStack(spacing: 6) {
            quickKeyButton(label: "esc", key: .escape)
            quickKeyButton(label: "tab", key: .tab)
            arrowPad
            divider
            fKeysMenu
            divider
            ctrlAltDelButton
            pasteButton
        }
    }

    // MARK: - Input mode

    private var inputModeToggle: some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                inputMode = (inputMode == .touch) ? .trackpad : .touch
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: inputMode == .touch ? "hand.point.up.left.fill" : "cursorarrow.motionlines")
                    .font(.system(size: 14, weight: .semibold))
                Text(inputMode == .touch ? "Touch" : "Trackpad")
                    .font(.system(size: 12, weight: .semibold))
            }
            .frame(minWidth: 78)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Capsule().fill(Color.accentColor.opacity(0.22)))
            .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Input mode")
        .accessibilityValue(inputMode == .touch ? "Touch" : "Trackpad")
    }

    // MARK: - Modifiers

    private var modifierGroup: some View {
        HStack(spacing: 4) {
            modifierKey(symbol: "⌃", keyCode: .control)
            modifierKey(symbol: "⌥", keyCode: .option)
            modifierKey(symbol: "⌘", keyCode: .command)
            modifierKey(symbol: "⇧", keyCode: .shift)
        }
    }

    private func modifierKey(symbol: String, keyCode: VNCKeyCode) -> some View {
        let isLocked = session.heldModifiers.contains(keyCode)
        return Button {
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            session.toggleModifierLock(keyCode)
        } label: {
            Text(symbol)
                .font(.system(size: 16, weight: .semibold, design: .rounded))
                .frame(width: 30, height: 30)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isLocked ? Color.accentColor : Color.white.opacity(0.08))
                }
                .foregroundStyle(isLocked ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel(for: keyCode))
        .accessibilityAddTraits(isLocked ? .isSelected : [])
    }

    private func accessibilityLabel(for keyCode: VNCKeyCode) -> String {
        if keyCode == .control { return "Control" }
        if keyCode == .option { return "Option" }
        if keyCode == .command { return "Command" }
        if keyCode == .shift { return "Shift" }
        return "Modifier"
    }

    // MARK: - Soft keyboard + expand + disconnect

    private var softKeyboardToggle: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            softKeyboardActive.toggle()
        } label: {
            Image(systemName: softKeyboardActive ? "keyboard.chevron.compact.down" : "keyboard")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 36, height: 30)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Soft keyboard")
    }

    private var expansionToggle: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                isExpanded.toggle()
            }
        } label: {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 28, height: 30)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isExpanded ? "Collapse toolbar" : "Expand toolbar")
    }

    private var disconnectButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            onDisconnect()
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.red.opacity(0.9))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Disconnect")
    }

    // MARK: - Quick keys (expanded row)

    private func quickKeyButton(label: String, key: VNCKeyCode) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            session.tapKey(key)
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .textCase(.uppercase)
                .frame(minWidth: 30, minHeight: 26)
                .padding(.horizontal, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    private var arrowPad: some View {
        HStack(spacing: 2) {
            arrowKey(.leftArrow, symbol: "arrow.left")
            VStack(spacing: 2) {
                arrowKey(.upArrow, symbol: "arrow.up")
                arrowKey(.downArrow, symbol: "arrow.down")
            }
            arrowKey(.rightArrow, symbol: "arrow.right")
        }
    }

    private func arrowKey(_ key: VNCKeyCode, symbol: String) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            session.tapKey(key)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 26, height: 20)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    private var fKeysMenu: some View {
        Menu {
            ForEach(fKeys, id: \.label) { entry in
                Button(entry.label) {
                    session.tapKey(entry.key)
                }
            }
        } label: {
            HStack(spacing: 2) {
                Text("F-keys").font(.system(size: 11, weight: .semibold))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08)))
        }
        .menuStyle(.button)
    }

    private var ctrlAltDelButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            sendCtrlAltDel()
        } label: {
            Text("⌃⌥⌦")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.22)))
                .foregroundStyle(Color.orange)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Ctrl Alt Delete")
    }

    private var pasteButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onPasteClipboard()
        } label: {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 30, height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Paste clipboard")
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.12))
            .frame(width: 1, height: 24)
            .padding(.horizontal, 2)
    }

    // MARK: - Helpers

    private func sendCtrlAltDel() {
        // Ctrl-Alt-Del is a secure attention sequence; release any
        // toolbar-locked modifiers first so stacking (e.g., Shift-locked
        // + CAD) doesn't produce unintended combos, then restore.
        let wasHolding = session.heldModifiers
        for m in wasHolding { session.releaseModifier(m) }
        session.holdModifier(.control)
        session.holdModifier(.option)
        session.tapKey(.forwardDelete)
        session.releaseModifier(.option)
        session.releaseModifier(.control)
        for m in wasHolding { session.holdModifier(m) }
    }

    private var fKeys: [(label: String, key: VNCKeyCode)] {
        [
            ("F1", .f1), ("F2", .f2), ("F3", .f3), ("F4", .f4),
            ("F5", .f5), ("F6", .f6), ("F7", .f7), ("F8", .f8),
            ("F9", .f9), ("F10", .f10), ("F11", .f11), ("F12", .f12)
        ]
    }
}
