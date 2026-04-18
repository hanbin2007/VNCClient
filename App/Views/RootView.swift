import SwiftUI
import SwiftData
import VNCKit

/// NavigationSplitView with the server list in the sidebar and the active
/// session (or a blank placeholder) in the detail pane. iPad idiom.
struct RootView: View {
    @State private var selection: ServerBookmark?
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            ServerListView(selection: $selection)
                .navigationSplitViewColumnWidth(min: 280, ideal: 320)
        } detail: {
            if let selection {
                SessionView(bookmark: selection)
                    .id(selection.id) // force fresh controller per bookmark
            } else {
                ContentUnavailableView(
                    "Select a Server",
                    systemImage: "display",
                    description: Text("Pick a discovered or saved server from the sidebar to connect.")
                )
            }
        }
    }
}

#Preview {
    RootView()
        .modelContainer(for: ServerBookmark.self, inMemory: true)
}
