import SwiftUI
import VNCKit

/// App-wide settings sheet. Opened from the server list toolbar. Kept
/// deliberately small and visual — the settings surface is still thin.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        NavigationStack {
            Form {
                keyboardSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    // MARK: - Keyboard avoidance

    private var keyboardSection: some View {
        Section {
            ForEach(KeyboardAvoidMode.allCases) { mode in
                keyboardModeRow(mode)
            }
        } header: {
            Text("Soft Keyboard")
        } footer: {
            Text("How the remote canvas should respond when you open the on-screen keyboard.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func keyboardModeRow(_ mode: KeyboardAvoidMode) -> some View {
        let isSelected = settings.keyboardAvoidMode == mode
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                settings.keyboardAvoidMode = mode
            }
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: mode.symbolName)
                    .font(.system(size: 22, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                    .background {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isSelected ? Color.accentColor : Color.accentColor.opacity(0.12))
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text(mode.displayName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(mode.summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

#Preview {
    SettingsView()
}
