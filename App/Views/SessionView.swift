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

            SessionCanvasRepresentable(inputMode: inputMode)
                .ignoresSafeArea()

            // Hidden text field that drives the soft keyboard. When
            // `softKeyboardActive` is true, iPadOS raises the keyboard and
            // user keystrokes flow through `onKeyPress` / `vncKeyboardForwarding`.
            SoftKeyboardSink(isActive: $softKeyboardActive)
                .allowsHitTesting(false)
                .frame(width: 0, height: 0)
        }
        .environment(controller)
        .vncKeyboardForwarding()
    }
}

/// Invisible text field that, when focused, brings up the soft keyboard.
/// Keystrokes are captured by `.onKeyPress` on the enclosing view.
private struct SoftKeyboardSink: View {
    @Binding var isActive: Bool
    @FocusState private var isFocused: Bool
    @State private var buffer: String = ""

    var body: some View {
        TextField("", text: $buffer)
            .focused($isFocused)
            .opacity(0)
            .onChange(of: isActive) { _, newValue in
                isFocused = newValue
            }
            .onChange(of: isFocused) { _, newValue in
                if !newValue { isActive = false }
            }
    }
}
