import SwiftUI
import VNCKit

/// Active VNC session screen.
///
/// Owns the session controller and background lifecycle coordinator. The
/// view is keyed by bookmark id (see `RootView`) so switching bookmarks
/// tears down and re-creates the entire view tree, preventing stale state.
struct SessionView: View {
    let bookmark: ServerBookmark

    @State private var controller: VNCSessionController?
    @State private var lifecycle: BackgroundLifecycleCoordinator?
    @State private var resolveError: String?
    @State private var passwordPrompt: String?
    @State private var enteredPassword = ""
    @Environment(\.modelContext) private var context

    var body: some View {
        ZStack {
            if let controller {
                SessionContent(controller: controller)
            } else {
                ProgressView("Connecting to \(bookmark.displayName)…")
            }

            if let resolveError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle)
                    Text(resolveError)
                    Button("Retry") { Task { await startSession() } }
                }
                .padding()
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding()
            }
        }
        .navigationTitle(bookmark.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { sessionToolbar }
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

    // MARK: - Session wiring

    @MainActor
    private func startSession() async {
        resolveError = nil
        let controller = VNCSessionController(bookmark: bookmark)
        self.controller = controller

        // Register background lifecycle now that a live controller exists.
        let lifecycle = BackgroundLifecycleCoordinator(session: controller)
        self.lifecycle = lifecycle
        CoordinatorRef.shared.set(lifecycle)

        bookmark.lastConnectedAt = Date()
        try? context.save()

        controller.connect()
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var sessionToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            statusBadge
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("Send Ctrl-Alt-Del") { sendCtrlAltDel() }
                Button("Paste from iPad Clipboard") { pasteClipboard() }
                Divider()
                Button("Disconnect", role: .destructive) {
                    controller?.disconnect()
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .disabled(controller == nil)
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

    // MARK: - Commands

    private func sendCtrlAltDel() {
        guard let c = controller else { return }
        c.sendKey(.control, down: true)
        c.sendKey(.option, down: true)
        c.sendKey(.forwardDelete, down: true)
        c.sendKey(.forwardDelete, down: false)
        c.sendKey(.option, down: false)
        c.sendKey(.control, down: false)
    }

    private func pasteClipboard() {
        guard let c = controller, let str = UIPasteboard.general.string else { return }
        c.sendText(str)
    }
}

/// Inner view that takes a non-optional controller, so environment
/// injection for the Metal view / pointer view is clean.
private struct SessionContent: View {
    let controller: VNCSessionController

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VNCMetalFramebufferView()
                .ignoresSafeArea()

            VNCPointerInputRepresentable()
                .ignoresSafeArea()
                .allowsHitTesting(true)
        }
        .environment(controller)
        .vncKeyboardForwarding()
    }
}
