import SwiftUI
import VNCKit

/// Pre-connection / connecting overlay that runs the first-frame reveal.
///
/// While the session is dialing, the host's name, a progress indicator,
/// and the status phrase glow against a dark gradient. On the first
/// framebuffer landing we fade + scale the overlay out so the user sees
/// the remote screen materialize rather than cut to it.
struct ConnectionChoreographyView: View {
    let status: VNCSessionController.Status
    let displayName: String
    let onRetry: () -> Void

    @State private var pulsePhase: Bool = false

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.07, green: 0.09, blue: 0.13),
                    Color(red: 0.11, green: 0.14, blue: 0.20)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 20) {
                ZStack {
                    Circle()
                        .stroke(Color.accentColor.opacity(0.25), lineWidth: 2)
                        .frame(width: 100, height: 100)
                        .scaleEffect(pulsePhase ? 1.15 : 0.9)
                        .opacity(pulsePhase ? 0 : 0.9)
                        .animation(
                            .easeOut(duration: 1.4).repeatForever(autoreverses: false),
                            value: pulsePhase
                        )
                    Image(systemName: symbolName)
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(symbolColor)
                        .symbolEffect(.pulse.byLayer, options: .repeating, isActive: isActivePhase)
                }
                .frame(width: 120, height: 120)

                VStack(spacing: 4) {
                    Text(displayName)
                        .font(.title3).fontWeight(.semibold)
                        .foregroundStyle(.white)
                    Text(phraseText)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.65))
                        .contentTransition(.opacity)
                        .id(phraseText)
                }

                if case let .disconnected(err) = status {
                    VStack(spacing: 12) {
                        if let err {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red.opacity(0.85))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 20)
                        }
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            onRetry()
                        } label: {
                            Label("Reconnect", systemImage: "arrow.clockwise")
                                .font(.callout.weight(.semibold))
                                .padding(.horizontal, 20).padding(.vertical, 10)
                                .background(Capsule().fill(Color.accentColor))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .scale))
                }
            }
        }
        .onAppear { pulsePhase = true }
    }

    private var isActivePhase: Bool {
        switch status {
        case .connecting, .authenticating, .reconnecting: true
        default: false
        }
    }

    private var symbolName: String {
        switch status {
        case .idle, .connecting: "arrow.left.arrow.right.circle"
        case .authenticating: "lock.circle"
        case .connected: "checkmark.circle"
        case .reconnecting: "arrow.triangle.2.circlepath.circle"
        case .disconnected: "exclamationmark.circle"
        }
    }

    private var symbolColor: Color {
        switch status {
        case .connected: .green
        case .disconnected: .red
        default: .accentColor
        }
    }

    private var phraseText: String {
        switch status {
        case .idle: "Preparing…"
        case .connecting: "Connecting…"
        case .authenticating: "Authenticating…"
        case .connected: "Connected"
        case let .reconnecting(attempt): "Reconnecting (attempt \(attempt))…"
        case .disconnected: "Disconnected"
        }
    }
}
