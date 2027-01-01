import SwiftUI
import NeutrinoCore
import NeutrinoUI

// MARK: - HomeView

/// The top of Drive, with a field that searches all of it.
struct HomeView: View {

    @EnvironmentObject private var search: DeckSearch
    @EnvironmentObject private var networkMonitor: NetworkMonitor
    @State private var query = ""
    /// Reading every presentation downloads it, so on a metered connection that is asked for.
    @State private var readsAnyway = false

    private var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var mayRead: Bool {
        readsAnyway || !(networkMonitor.isExpensive || networkMonitor.isConstrained)
    }

    var body: some View {
        Group {
            if isSearching {
                results
            } else {
                SlideBrowserView(section: .home)
            }
        }
        .searchable(text: $query, prompt: "Search presentations")
        .task(id: [isSearching, readsAnyway, networkMonitor.isOnline]) {
            if isSearching { await search.refresh(reading: mayRead) }
        }
    }

    private var results: some View {
        let results = search.results(for: query)
        return List {
            Section {
                ForEach(results) { result in
                    NavigationLink {
                        DeckEditorView(item: result.item)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            SlideRowView(item: result.item)
                            if let excerpt = result.excerpt {
                                Text(excerpt)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimitUnlessLarge(2)
                            }
                        }
                    }
                }
                if results.isEmpty, !search.isReading {
                    Text("No presentations found")
                        .foregroundStyle(.secondary)
                }
            } footer: {
                status
            }
        }
        .listStyle(.plain)
        .navigationTitle("Search")
    }

    @ViewBuilder
    private var status: some View {
        let unread = search.unreadCount
        if search.isReading {
            HStack(spacing: 8) {
                ProgressView()
                Text(unread == 0 ? "Checking for changes\u{2026}" : "Reading \(unread) more\u{2026}")
            }
        } else if unread > 0 {
            VStack(alignment: .leading, spacing: 8) {
                Text(unread == 1 ? "One presentation was searched by name only."
                                 : "\(unread) presentations were searched by name only.")
                if networkMonitor.isOnline, !mayRead {
                    Button("Download and Search Inside") { readsAnyway = true }
                }
            }
        }
    }
}
