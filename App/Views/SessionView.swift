import SwiftUI
import VNCKit

/// Active VNC session screen.
///
/// Owns the session controller and background lifecycle coordinator. Keyed
/// by bookmark id so switching bookmarks tears down and re-creates the
/// entire view tree, preventing stale state.
struct SessionView: View {
    let bookmark: ServerBookmark

    @State private var controller: VNCSessionController?
    @State private var lifecycle: BackgroundLifecycleCoordinator?
    @State private var resolveError: String?
    @State private var inputMode: PointerOverlayView.InputMode = .touch
    @State private var softKeyboardActive = false
    @Environment(\.modelContext) private var context

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()

            if let controller {
                // Canvas fades in + scales up from 0.96 on first frame for a
                // "reveal" moment rather than a sharp cut.
                SessionContent(
                    controller: controller,
                    inputMode: $inputMode,
                    softKeyboardActive: $softKeyboardActive
                )
                .opacity(isConnected(controller) ? 1 : 0)
                .scaleEffect(isConnected(controller) ? 1 : 0.96)
                .blur(radius: isConnected(controller) ? 0 : 6)
                .animation(.spring(response: 0.5, dampingFraction: 0.85),
                           value: isConnected(controller))

                if isConnected(controller) {
                    FloatingToolbar(
                        session: controller,
                        inputMode: $inputMode,
                        softKeyboardActive: $softKeyboardActive,
                        onDisconnect: { controller.disconnect() },
                        onPasteClipboard: pasteClipboard
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if !isConnected(controller) {
                    ConnectionChoreographyView(
                        status: controller.status,
                        displayName: bookmark.displayName,
                        onRetry: { Task { await startSession() } }
                    )
                    .transition(.opacity)
                }
            } else {
                ConnectionChoreographyView(
                    status: .connecting,
                    displayName: bookmark.displayName,
                    onRetry: { Task { await startSession() } }
                )
            }
        }
        .navigationTitle(bookmark.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { statusToolbar }
        .task(id: bookmark.id) { await startSession() }
        .onChange(of: controller?.status) { _, newValue in
            guard case .disconnected = newValue else { return }
            lifecycle?.handleUnexpectedDisconnect()
        }
        .onDisappear {
            controller?.disconnect()
            lifecycle?.stop()
            controller = nil
            lifecycle = nil
            CoordinatorRef.shared.reset()
        }
    }

    private func isConnected(_ controller: VNCSessionController) -> Bool {
        if case .connected = controller.status { return true }
        return false
    }

    // MARK: - Session wiring

    @MainActor
    private func startSession() async {
        resolveError = nil
        let controller = VNCSessionController(bookmark: bookmark)
        self.controller = controller

        let lifecycle = BackgroundLifecycleCoordinator(session: controller)
        self.lifecycle = lifecycle
        CoordinatorRef.shared.set(lifecycle)

        bookmark.lastConnectedAt = Date()
        try? context.save()

        controller.connect()
    }

    // MARK: - Status toolbar (navigation bar — minimal, everything else is floating)

    @ToolbarContentBuilder
    private var statusToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            statusBadge
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if let controller {
            HStack(spacing: 4) {
                Circle()
                    .fill(statusColor(controller.status))
                    .frame(width: 8, height: 8)
                Text(statusText(controller.status))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func statusColor(_ status: VNCSessionController.Status) -> Color {
        switch status {
        case .connected: .green
        case .connecting, .authenticating, .reconnecting: .yellow
        case .disconnected: .red
        case .idle: .secondary
        }
    }

    private func statusText(_ status: VNCSessionController.Status) -> String {
        switch status {
        case .idle: "Idle"
        case .connecting: "Connecting"
        case .authenticating: "Authenticating"
        case .connected: "Connected"
        case let .reconnecting(attempt): "Reconnecting (\(attempt))"
        case let .disconnected(error): error.map { "Disconnected: \($0)" } ?? "Disconnected"
        }
    }

    private func pasteClipboard() {
        guard let c = controller, let str = UIPasteboard.general.string else { return }
        c.sendText(str)
    }
}

/// Inner view that owns the canvas + hidden soft-keyboard sink. Takes a
/// non-optional controller so environment injection is clean.
private struct SessionContent: View {
    let controller: VNCSessionController
    @Binding var inputMode: PointerOverlayView.InputMode
    @Binding var softKeyboardActive: Bool

    @State private var keyboardCoverage: CGFloat = 0
    @State private var keyboardAnimation: Animation = .default
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.ignoresSafeArea()

                SessionCanvasRepresentable(
                    inputMode: inputMode,
                    softKeyboardActive: softKeyboardActive
                )
                .ignoresSafeArea()
                .modifier(KeyboardAvoidance(
                    mode: settings.keyboardAvoidMode,
                    coverage: keyboardCoverage,
                    viewHeight: proxy.size.height
                ))
                .animation(keyboardAnimation, value: keyboardCoverage)
                .animation(keyboardAnimation, value: settings.keyboardAvoidMode)

                // Forward soft-keyboard text into the session. .onKeyPress
                // only sees hardware events, so we need a UITextField that
                // captures soft-keyboard insertions and ships them through.
                SoftKeyboardSink(
                    isActive: $softKeyboardActive,
                    onText: { text in controller.sendText(text) },
                    onBackspace: { controller.tapKey(.delete) },
                    onReturn: { controller.tapKey(.return) }
                )
                // UIKit refuses to make a 0×0 UITextField first responder, so
                // the soft keyboard can't come up if the view has no area. A
                // 1×1 fully transparent field positioned off-screen lets
                // `becomeFirstResponder` succeed while remaining invisible.
                .frame(width: 1, height: 1)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .offset(x: -1000, y: -1000)
            }
            // Hardware keyboard is handled inside PointerOverlayView via the
            // UIKit responder chain (`pressesBegan`/`pressesEnded`). Using
            // SwiftUI's `.onKeyPress` here was unreliable: it requires the
            // SwiftUI view to hold focus, which doesn't consistently land
            // when the content is a UIViewRepresentable sitting next to an
            // invisible UITextField.
            .environment(controller)
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillShowNotification)
            ) { note in
                applyKeyboardNotification(note, proxy: proxy, showing: true)
            }
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillHideNotification)
            ) { note in
                applyKeyboardNotification(note, proxy: proxy, showing: false)
            }
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillChangeFrameNotification)
            ) { note in
                applyKeyboardNotification(note, proxy: proxy, showing: nil)
            }
        }
    }

    /// Translate a keyboard notification into a (coverage, animation) pair.
    /// Coverage = how many points of the view's bottom edge the keyboard
    /// will occlude, in the same coordinate space as `proxy`. Animation is
    /// reconstructed from the userInfo duration + curve so the canvas
    /// transition rides the same timing as the keyboard itself — no visible
    /// lag or rubber-banding.
    private func applyKeyboardNotification(
        _ note: Notification,
        proxy: GeometryProxy,
        showing: Bool?
    ) {
        guard let info = note.userInfo,
              let endFrameNS = info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue
        else { return }

        let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        let curveRaw = (info[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int) ?? 7
        let animation = animationFor(durationSeconds: duration, curveRaw: curveRaw)

        let globalFrame = endFrameNS.cgRectValue
        let coverage: CGFloat
        if showing == false {
            coverage = 0
        } else {
            // The notification gives us the keyboard frame in screen coords.
            // Intersect with the screen's visible bounds to compute how many
            // points of vertical overlap we have, which is equivalent to the
            // bottom inset the canvas should respect.
            let screenHeight = UIScreen.main.bounds.height
            let visible = min(screenHeight, max(0, screenHeight - globalFrame.minY))
            coverage = max(0, min(visible, proxy.size.height))
        }

        keyboardAnimation = animation
        keyboardCoverage = coverage
    }

    /// The `keyboardAnimationCurveUserInfoKey` is a private UIView curve
    /// value (commonly 7 on modern iOS). Map through the published CA easing
    /// curve whose control points best approximate it; fall back to the
    /// native curve enum for the four documented values.
    private func animationFor(durationSeconds: Double, curveRaw: Int) -> Animation {
        switch curveRaw {
        case 0: return .easeInOut(duration: durationSeconds) // UIView.AnimationCurve.easeInOut
        case 1: return .easeIn(duration: durationSeconds)
        case 2: return .easeOut(duration: durationSeconds)
        case 3: return .linear(duration: durationSeconds)
        default:
            // Private curve (raw=7) — approximate with the Bezier Apple uses
            // internally. Tuned to feel identical to the keyboard itself in
            // side-by-side comparison against system-keyboard-adjacent UI.
            return .timingCurve(0.38, 0.7, 0.125, 1.0, duration: durationSeconds)
        }
    }
}

/// View modifier that applies the canvas's response to a raised soft
/// keyboard. All three modes share the same animation source (the parent
/// re-applies `animation(value:)`), so switching modes mid-keyboard is a
/// continuous transition rather than a cut.
private struct KeyboardAvoidance: ViewModifier {
    let mode: KeyboardAvoidMode
    let coverage: CGFloat
    let viewHeight: CGFloat

    func body(content: Content) -> some View {
        switch mode {
        case .overlay:
            content
        case .shift:
            // Translate upward by the keyboard coverage. The canvas bottom
            // disappears off-screen but everything above the keyboard edge
            // is preserved at 1:1 pixel size.
            content.offset(y: -coverage)
        case .scale:
            // Scale so the full canvas fits above the keyboard, anchored at
            // the top so the picture shrinks "toward" the keyboard line
            // rather than drifting upward.
            let scale = viewHeight > 0 ? max(0.3, (viewHeight - coverage) / viewHeight) : 1
            content
                .scaleEffect(scale, anchor: .top)
        }
    }
}

/// Invisible UIView that accepts soft-keyboard input via UIKeyInput.
/// Wrapped as a SwiftUI representable so SessionContent can toggle its
/// first-responder state based on the user's keyboard button.
///
/// Why a bare UIView, not UITextField: on-device testing showed that
/// UITextField's internal UITextInput / UITextInteraction pipeline
/// diverts soft-keyboard input to `replace(_:withText:)` and tokenizer
/// methods instead of calling `insertText:` — overriding `insertText`
/// got us nothing. A UIView with direct UIKeyInput conformance and no
/// UITextInput machinery leaves exactly one path for soft-keyboard
/// text: `insertText:` / `deleteBackward`. UIKit can't route around it.
private struct SoftKeyboardSink: UIViewRepresentable {
    @Binding var isActive: Bool
    let onText: (String) -> Void
    let onBackspace: () -> Void
    let onReturn: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onText: onText, onBackspace: onBackspace, onReturn: onReturn)
    }

    func makeUIView(context: Context) -> _SoftKeyboardInputView {
        let v = _SoftKeyboardInputView(frame: .zero)
        v.handlers = context.coordinator
        return v
    }

    func updateUIView(_ v: _SoftKeyboardInputView, context: Context) {
        context.coordinator.onText = onText
        context.coordinator.onBackspace = onBackspace
        context.coordinator.onReturn = onReturn
        if isActive, !v.isFirstResponder {
            _ = v.becomeFirstResponder()
        } else if !isActive, v.isFirstResponder {
            _ = v.resignFirstResponder()
        }
    }

    final class Coordinator {
        var onText: (String) -> Void
        var onBackspace: () -> Void
        var onReturn: () -> Void
        init(onText: @escaping (String) -> Void,
             onBackspace: @escaping () -> Void,
             onReturn: @escaping () -> Void) {
            self.onText = onText
            self.onBackspace = onBackspace
            self.onReturn = onReturn
        }
    }
}

/// Bare UIView that conforms to UIKeyInput so iOS routes soft-keyboard
/// presses through `insertText:` / `deleteBackward` with nothing in
/// between. Deliberately does NOT conform to `UITextInput` — that would
/// reintroduce the tokenizer / `replace(_:withText:)` path that made
/// UITextField swallow our key events.
///
/// UIKeyInput inherits from UITextInputTraits, so declaring the trait
/// properties here turns off every "smart" feature UIKit might
/// otherwise try (autocorrect, smart quotes, dashes, insert-delete).
/// All of them would layer rewrites on top of the raw insertions we
/// need to forward verbatim.
fileprivate final class _SoftKeyboardInputView: UIView, UIKeyInput {
    weak var handlers: SoftKeyboardSink.Coordinator?

    // MARK: UIResponder

    override var canBecomeFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        VNCLog.input.debug("SoftKbInput becomeFR → \(ok ? "true" : "false", privacy: .public) isFR=\(self.isFirstResponder ? "yes" : "no", privacy: .public)")
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        VNCLog.input.debug("SoftKbInput resignFR → \(ok ? "true" : "false", privacy: .public)")
        return ok
    }

    // MARK: UIKeyInput

    // Always report "has text" so UIKit doesn't swallow backspace
    // before dispatching it — we don't store any text locally, so a
    // literal `false` would suppress the delete path.
    var hasText: Bool { true }

    func insertText(_ text: String) {
        VNCLog.input.debug("SoftKbInput insertText='\(text, privacy: .public)' len=\(text.count, privacy: .public)")
        if text == "\n" || text == "\r" {
            handlers?.onReturn()
            return
        }
        handlers?.onText(text)
    }

    func deleteBackward() {
        VNCLog.input.debug("SoftKbInput deleteBackward")
        handlers?.onBackspace()
    }

    // MARK: UITextInputTraits (disable every smart-editing path)

    var autocapitalizationType: UITextAutocapitalizationType = .none
    var autocorrectionType: UITextAutocorrectionType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var returnKeyType: UIReturnKeyType = .default
}
