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

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            SessionCanvasRepresentable(
                inputMode: inputMode,
                softKeyboardActive: softKeyboardActive
            )
            .ignoresSafeArea()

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
    }
}

/// Invisible UITextField proxy for soft-keyboard input. Intercepts
/// insertText / deleteBackward / newline and forwards each event to the
/// session without echoing a visible character locally.
private struct SoftKeyboardSink: UIViewRepresentable {
    @Binding var isActive: Bool
    let onText: (String) -> Void
    let onBackspace: () -> Void
    let onReturn: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onText: onText, onBackspace: onBackspace, onReturn: onReturn)
    }

    func makeUIView(context: Context) -> _SoftKeyboardTextField {
        let tf = _SoftKeyboardTextField(frame: .zero)
        tf.handlers = context.coordinator
        tf.autocorrectionType = .no
        tf.spellCheckingType = .no
        tf.smartDashesType = .no
        tf.smartQuotesType = .no
        tf.smartInsertDeleteType = .no
        tf.autocapitalizationType = .none
        tf.inlinePredictionType = .no
        return tf
    }

    func updateUIView(_ tf: _SoftKeyboardTextField, context: Context) {
        context.coordinator.onText = onText
        context.coordinator.onBackspace = onBackspace
        context.coordinator.onReturn = onReturn
        if isActive, !tf.isFirstResponder {
            _ = tf.becomeFirstResponder()
        } else if !isActive, tf.isFirstResponder {
            _ = tf.resignFirstResponder()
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

/// UITextField subclass whose insertText / deleteBackward route to the
/// coordinator instead of mutating visible text.
fileprivate final class _SoftKeyboardTextField: UITextField {
    weak var handlers: SoftKeyboardSink.Coordinator?

    override func insertText(_ text: String) {
        VNCLog.input.debug("SoftKb insertText='\(text, privacy: .public)' FR=\(self.isFirstResponder ? "yes" : "no", privacy: .public)")
        if text == "\n" || text == "\r" {
            handlers?.onReturn()
        } else {
            handlers?.onText(text)
        }
        // Suppress local echo.
    }

    override func deleteBackward() {
        VNCLog.input.debug("SoftKb deleteBackward FR=\(self.isFirstResponder ? "yes" : "no", privacy: .public)")
        handlers?.onBackspace()
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        VNCLog.input.debug("SoftKb becomeFR → \(ok ? "true" : "false", privacy: .public)")
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        VNCLog.input.debug("SoftKb resignFR → \(ok ? "true" : "false", privacy: .public)")
        return ok
    }

    // UIKit only dispatches `deleteBackward` when the field "has text to
    // delete". Because we suppress local echo, the field is always empty —
    // so without this override the soft keyboard's backspace is swallowed
    // before it ever reaches us. Reporting hasText = true keeps the delete
    // path live.
    override var hasText: Bool { true }

    override var canBecomeFirstResponder: Bool { true }
}
