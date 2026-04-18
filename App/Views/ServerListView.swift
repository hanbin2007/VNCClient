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
    @State private var pendingBonjourHost: DiscoveredHost?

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
                    if let existing = bookmarkMatching(host) {
                        selection = existing
                    } else {
                        pendingBonjourHost = host
                    }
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
                        if bookmarkMatching(host) != nil {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }
                .buttonStyle(.plain)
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
