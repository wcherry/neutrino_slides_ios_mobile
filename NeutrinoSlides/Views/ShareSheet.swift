import SwiftUI

// MARK: - ShareSheet

/// Who a presentation is shared with. For its owner only: the server tells nobody else.
struct ShareSheet: View {

    let item: SlideItem

    @EnvironmentObject private var contentService: SlideContentService
    @Environment(\.dismiss) private var dismiss

    @State private var people: [SharePerson] = []
    /// People who have access but no key to read it with, because they hadn't set one up.
    @State private var withoutKey: Set<String> = []
    @State private var query = ""
    @State private var found: [DirectoryUser] = []
    @State private var role: ShareRole = .editor
    @State private var isLoading = true
    @State private var isWorking = false
    @State private var message: String?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
                if let message {
                    Text(message)
                }
                if trimmedQuery.isEmpty {
                    access
                } else {
                    results
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Add people by name or email")
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .navigationTitle("Share \u{201C}\(item.displayName)\u{201D}")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay { if isLoading { ProgressView() } }
            .disabled(isWorking)
            .task { await load() }
            .task(id: trimmedQuery) { await search() }
        }
    }

    // MARK: - Adding people

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var results: some View {
        Section {
            Picker("Can", selection: $role) {
                ForEach(Self.roles, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            if found.isEmpty {
                Text(trimmedQuery.count < 2 ? "Keep typing\u{2026}" : "Nobody found")
                    .foregroundStyle(.secondary)
            }
            ForEach(found) { user in
                Button { run { try await add(user) } } label: {
                    name(user.displayName, detail: user.name.isEmpty ? nil : user.email)
                }
                .tint(.primary)
                .accessibilityHint("Shares the presentation")
            }
        } header: {
            Text("Add as")
        }
    }

    private func search() async {
        guard trimmedQuery.count >= 2 else { return found = [] }
        do {
            // Cancelled by the next keystroke.
            try await Task.sleep(for: .milliseconds(300))
            let users = try await contentService.findPeople(matching: trimmedQuery)
            try Task.checkCancellation()
            let existing = Set(people.map(\.id))
            found = users.filter { !existing.contains($0.id) }
        } catch {
            if !Task.isCancelled { found = []; self.error = error.localizedDescription }
        }
    }

    private func add(_ user: DirectoryUser) async throws {
        let canRead = try await contentService.share(item.id, with: user, role: role)
        query = ""
        message = canRead ? "Shared with \(user.displayName)." : nil
        await load()
    }

    // MARK: - People with access

    private static let roles: [ShareRole] = [.editor, .commenter, .viewer]

    private var access: some View {
        Section {
            ForEach(people) { person in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        name(person.displayName, detail: person.detail)
                        Spacer()
                        if person.role == .owner {
                            Text("Owner").foregroundStyle(.secondary)
                        } else {
                            menu(for: person)
                        }
                    }
                    if withoutKey.contains(person.id) {
                        Text("Can\u{2019}t read this yet: no encryption key set up. Once they have one, send the key from the menu.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
        } header: {
            Text("People with access")
        } footer: {
            Text("Presentations stay end-to-end encrypted. This device seals the key for each person you add.")
        }
    }

    private func menu(for person: SharePerson) -> some View {
        Menu(person.role.displayName) {
            ForEach(Self.roles, id: \.self) { role in
                Button {
                    run {
                        try await contentService.setRole(role, of: person.id, on: item.id)
                        await load()
                    }
                } label: {
                    if role == person.role {
                        Label(role.displayName, systemImage: "checkmark")
                    } else {
                        Text(role.displayName)
                    }
                }
            }
            Divider()
            Button {
                run {
                    if try await contentService.sendKey(of: item.id, to: person.id) {
                        message = "\(person.displayName) can read this now."
                        withoutKey.remove(person.id)
                    } else {
                        error = "\(person.displayName) still has no encryption key."
                    }
                }
            } label: {
                Label("Send Key", systemImage: "key")
            }
            Button(role: .destructive) {
                run {
                    try await contentService.stopSharing(item.id, with: person.id)
                    await load()
                }
            } label: {
                Label("Remove Access", systemImage: "person.crop.circle.badge.xmark")
            }
        }
    }

    private func load() async {
        defer { isLoading = false }
        do {
            people = try await contentService.people(with: item.id)
        } catch {
            self.error = error.localizedDescription
            return
        }
        for person in people where person.role != .owner {
            // Not knowing is no reason for a warning.
            if (try? await contentService.hasPublicKey(person.id)) == false {
                withoutKey.insert(person.id)
            } else {
                withoutKey.remove(person.id)
            }
        }
    }

    // MARK: - Pieces

    private func name(_ name: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// One change at a time, with whatever goes wrong shown at the top.
    private func run(_ work: @escaping () async throws -> Void) {
        (message, error) = (nil, nil)
        isWorking = true
        Task {
            do { try await work() } catch { self.error = error.localizedDescription }
            isWorking = false
        }
    }
}
