import SwiftUI

// MARK: - VersionHistoryView

/// The saved versions of the open presentation: look through one, and bring it back.
struct VersionHistoryView: View {

    @ObservedObject var model: DeckEditorModel

    @Environment(\.dismiss) private var dismiss
    @State private var versions: [SlideVersion]?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
                if let versions {
                    Section {
                        ForEach(versions) { version in
                            NavigationLink {
                                VersionPreview(model: model, version: version, onRestored: { dismiss() })
                            } label: {
                                row(version)
                            }
                        }
                    } footer: {
                        Text("Saving as you edit doesn\u{2019}t add to this list. Use Save Version to keep one.")
                    }
                } else if error == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Version History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await load() }
            .refreshable { await load() }
        }
    }

    private func row(_ version: SlideVersion) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(version.title)
            Text(version.createdAt.formatted(date: .abbreviated, time: .shortened))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func load() async {
        do {
            versions = try await model.versions()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - VersionPreview

private struct VersionPreview: View {

    @ObservedObject var model: DeckEditorModel
    let version: SlideVersion
    let onRestored: () -> Void

    @State private var deck: SlideDeck?
    @State private var error: String?
    @State private var asksToRestore = false
    @State private var isRestoring = false

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                LazyVStack(spacing: 16) {
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                    if let deck {
                        let size = SlideGeometry.canvasSize(
                            fitting: CGSize(width: max(0, proxy.size.width - 32), height: .greatestFiniteMagnitude))
                        ForEach(deck.slides, id: \.id) { slide in
                            SlideCanvasView(slide: slide, theme: deck.theme, size: size, showsBorder: true)
                        }
                    } else if error == nil {
                        ProgressView()
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity)
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(version.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Restore") { asksToRestore = true }
                    .disabled(deck == nil || isRestoring)
            }
        }
        .confirmationDialog("Restore this version?", isPresented: $asksToRestore, titleVisibility: .visible) {
            Button("Restore") { Task { await restore() } }
        } message: {
            Text("The presentation as it is now stays in the history.")
        }
        .task {
            do { deck = try await model.deck(of: version) } catch { self.error = error.localizedDescription }
        }
    }

    private func restore() async {
        isRestoring = true
        defer { isRestoring = false }
        do {
            try await model.restore(version)
            onRestored()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
