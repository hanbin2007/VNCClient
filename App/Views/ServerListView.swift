import SwiftUI
import SwiftData
import VNCKit

struct ServerListView: View {
    @Binding var selection: ServerBookmark?
    @Environment(\.modelContext) private var context
    @Query(sort: \ServerBookmark.lastConnectedAt, order: .reverse)
    private var bookmarks: [ServerBookmark]

    @State private var browser = BonjourBrowser()
    @State private var showingAdd = false
    @State private var showingSettings = false
    @State private var pendingBonjourHost: DiscoveredHost?
    @State private var resolvingHostID: String?
    @State private var resolveError: String?

    var body: some View {
        List(selection: $selection) {
            if !bookmarks.isEmpty {
                Section("Saved") {
                    ForEach(bookmarks) { bookmark in
                        NavigationLink(value: bookmark) {
                            BookmarkRow(bookmark: bookmark)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                deleteBookmark(bookmark)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }

            Section {
                discoveredRows
            } header: {
                HStack {
                    Text("Discovered (Bonjour)")
                    Spacer()
                    if case .browsing = browser.state {
                        ProgressView().controlSize(.small)
                    }
                }
            } footer: {
                discoveredFooter
            }
        }
        .navigationTitle("VNC")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showingSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Settings")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showingAdd = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add Server")
            }
        }
        .sheet(isPresented: $showingAdd) {
            AddServerView(prefill: nil) { bookmark in
                context.insert(bookmark)
                selection = bookmark
            }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView()
        }
        .sheet(item: $pendingBonjourHost) { host in
            AddServerView(prefill: host) { bookmark in
                context.insert(bookmark)
                selection = bookmark
            }
        }
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
    }

    @ViewBuilder
    private var discoveredRows: some View {
        if browser.hosts.isEmpty {
            Text("No servers found on this network.")
                .foregroundStyle(.secondary)
                .font(.callout)
        } else {
            ForEach(browser.hosts) { host in
                Button {
                    handleBonjourTap(host)
                } label: {
                    HStack {
                        Image(systemName: "display.and.arrow.down")
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading) {
                            Text(host.serviceName)
                                .font(.body)
                            Text("\(host.displayHostName):\(host.port)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if resolvingHostID == host.id {
                            ProgressView().controlSize(.small)
                        } else if bookmarkMatching(host) != nil {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(resolvingHostID != nil)
            }
        }
    }

    @ViewBuilder
    private var discoveredFooter: some View {
        switch browser.state {
        case .denied:
            VStack(alignment: .leading, spacing: 8) {
                Text("Local Network access is required to discover VNC servers.")
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        case let .failed(reason):
            Text("Browser error: \(reason)").foregroundStyle(.red)
        default:
            EmptyView()
        }
    }

    private func bookmarkMatching(_ host: DiscoveredHost) -> ServerBookmark? {
        bookmarks.first { $0.bonjourServiceName == host.serviceName }
    }

    /// Resolve the Bonjour endpoint to a concrete IP:port *before* handing
    /// a prefill to AddServerView. The Bonjour service name ("John's Mac")
    /// isn't a resolvable DNS hostname, so letting it flow into the
    /// connection layer produces a NoSuchRecord DNS failure.
    private func handleBonjourTap(_ host: DiscoveredHost) {
        if let existing = bookmarkMatching(host) {
            selection = existing
            return
        }
        resolveError = nil
        resolvingHostID = host.id
        Task {
            defer { resolvingHostID = nil }
            do {
                let resolved = try await BonjourResolver.resolve(host)
                var enriched = host
                enriched.resolvedHost = resolved.host
                enriched.resolvedPort = resolved.port
                pendingBonjourHost = enriched
            } catch {
                VNCLog.discovery.error("Bonjour resolve failed: \(String(describing: error), privacy: .public)")
                resolveError = "Couldn't resolve \(host.serviceName) — \(error.localizedDescription)"
                // Fallback: present the form anyway so the user can enter an IP manually.
                pendingBonjourHost = host
            }
        }
    }

    private func deleteBookmark(_ bookmark: ServerBookmark) {
        if selection?.id == bookmark.id {
            selection = nil
        }
        let store = CredentialStore()
        try? store.deletePassword(for: bookmark.id)
        context.delete(bookmark)
    }
}

struct BookmarkRow: View {
    let bookmark: ServerBookmark

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(bookmark.displayName).font(.body)
                Spacer()
                if bookmark.bonjourServiceName != nil {
                    Image(systemName: "wifi")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text("\(bookmark.host):\(bookmark.port)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
