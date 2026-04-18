import SwiftUI
import VNCKit

struct AddServerView: View {
    let prefill: DiscoveredHost?
    let onSave: (ServerBookmark) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var displayName = ""
    @State private var host = ""
    @State private var port = "5900"
    @State private var username = ""
    @State private var password = ""
    @State private var isScalingEnabled = false
    @State private var forwardShortcuts = true
    @State private var clipboardSync = true
    @State private var colorDepth = 24

    @State private var isSaving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("Name", text: $displayName)
                    TextField("Host / IP", text: $host)
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    TextField("Port", text: $port)
                        .keyboardType(.numberPad)
                }
                Section("Credentials") {
                    TextField("Username (ARD / UltraVNC)", text: $username)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("Password", text: $password)
                }
                Section("Display") {
                    Picker("Color Depth", selection: $colorDepth) {
                        Text("8-bit (fastest)").tag(8)
                        Text("16-bit").tag(16)
                        Text("24-bit (sharpest)").tag(24)
                    }
                    Toggle("Scale to fit", isOn: $isScalingEnabled)
                }
                Section("Input") {
                    Toggle("Forward keyboard shortcuts", isOn: $forwardShortcuts)
                    Toggle("Sync clipboard", isOn: $clipboardSync)
                }

                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red) }
                }
            }
            .navigationTitle(prefill == nil ? "Add Server" : "Connect to Discovered")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(displayName.isEmpty || host.isEmpty)
                }
            }
            .onAppear(perform: applyPrefill)
        }
    }

    private func applyPrefill() {
        guard let prefill else { return }
        if displayName.isEmpty { displayName = prefill.serviceName }
        if host.isEmpty { host = prefill.displayHostName }
        port = String(prefill.port)
    }

    private func save() {
        errorMessage = nil
        guard let portValue = Int(port), portValue > 0, portValue < 65536 else {
            errorMessage = "Port must be between 1 and 65535."
            return
        }

        let bookmark = ServerBookmark(
            displayName: displayName,
            host: host,
            port: portValue,
            username: username.isEmpty ? nil : username,
            bonjourServiceName: prefill?.serviceName,
            preferredColorDepth: colorDepth,
            isScalingEnabled: isScalingEnabled,
            forwardKeyboardShortcuts: forwardShortcuts,
            isClipboardRedirectionEnabled: clipboardSync
        )

        if !password.isEmpty {
            do {
                try CredentialStore().savePassword(password, for: bookmark.id)
            } catch {
                errorMessage = "Could not save password: \(error.localizedDescription)"
                return
            }
        }

        onSave(bookmark)
        dismiss()
    }
}
