import Foundation
import Sodium
import os.log
import NeutrinoCore
import NeutrinoCrypto

// MARK: - DeckSearch

/// Finds presentations by their name and by the words in them.
///
/// The server can't search inside presentations: it only has them encrypted. So this device keeps
/// the text of each one, encrypted under a key that never leaves it, and reads again only those that
/// changed. Names need no reading, so they are found as soon as the listing is in.
@MainActor
final class DeckSearch: ObservableObject {

    struct Entry: Codable, Equatable {
        let id: String
        var name: String
        var folderID: String?
        var sizeBytes: Int64?
        var modifiedAt: Date
        var contentVersion: Int?
        var isShared: Bool
        /// Nil until the presentation has been read.
        var text: String?
        /// The version `text` was read from.
        var textVersion: Date?

        init(_ item: SlideItem, keeping old: Entry?) {
            id = item.id
            name = item.name
            folderID = item.parentID
            sizeBytes = item.size
            modifiedAt = item.modifiedAt
            contentVersion = item.contentVersion
            isShared = item.isShared
            text = old?.text
            textVersion = old?.textVersion
        }

        var needsReading: Bool { textVersion != modifiedAt }

        struct Version: Hashable { let id: String, modifiedAt: Date }
        var version: Version { Version(id: id, modifiedAt: modifiedAt) }

        var item: SlideItem {
            SlideItem(id: id, name: name, type: .file, parentID: folderID, size: sizeBytes,
                      modifiedAt: modifiedAt, isTrashed: false, mimeType: SlideItem.slideMIME,
                      contentVersion: contentVersion, isShared: isShared)
        }
    }

    struct Result: Identifiable, Equatable {
        let item: SlideItem
        /// The words around the match, when it is inside the presentation.
        let excerpt: String?
        var id: String { item.id }
    }

    // MARK: - State

    @Published private(set) var entries: [String: Entry] = [:]
    @Published private(set) var isReading = false
    /// How many presentations can only be found by name so far.
    var unreadCount: Int { entries.values.filter(\.needsReading).count }

    // MARK: - Dependencies

    weak var driveService: SlidesDriveService?
    weak var contentService: SlideContentService?

    private static let keychainKey = "nslide.searchIndexKey"
    private let file: URL
    private var hasLoaded = false
    /// Versions that wouldn't open. Not downloaded again until the next launch.
    private var unreadable: Set<Entry.Version> = []
    /// Raised by signing out, so that work begun for one account writes nothing for the next.
    private var session = 0
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "NeutrinoSlides", category: "DeckSearch")

    init(file: URL? = nil) {
        self.file = file ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SearchIndex.bin")
    }

    // MARK: - Searching

    /// Every word typed has to be in the name or the text. Matches in the name come first, then the
    /// most recently changed.
    func results(for query: String) -> [Result] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        func has(_ text: String, _ word: String) -> Bool { text.range(of: word, options: Self.loosely) != nil }

        return entries.values.compactMap { entry -> (inName: Bool, entry: Entry)? in
            let name = entry.item.displayName
            if words.allSatisfy({ has(name, $0) }) { return (true, entry) }
            guard let text = entry.text, words.allSatisfy({ has(name, $0) || has(text, $0) }) else { return nil }
            return (false, entry)
        }
        .sorted { a, b in
            if a.inName != b.inName { return a.inName }
            return (a.entry.modifiedAt, a.entry.id) > (b.entry.modifiedAt, b.entry.id)
        }
        .map { match in
            Result(item: match.entry.item,
                   excerpt: match.inName ? nil : Self.excerpt(of: match.entry.text ?? "", around: words))
        }
    }

    private static let loosely: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    private static func excerpt(of text: String, around words: [String]) -> String? {
        guard let match = words.lazy.compactMap({ text.range(of: $0, options: loosely) }).first else { return nil }
        let start = text.index(match.lowerBound, offsetBy: -30, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: 80, limitedBy: text.endIndex) ?? text.endIndex
        return (start > text.startIndex ? "\u{2026}" : "") + text[start..<end] + (end < text.endIndex ? "\u{2026}" : "")
    }

    // MARK: - Keeping up

    /// Brings the list up to date, then, if `reading`, reads what is new or changed.
    func refresh(reading: Bool) async {
        load()
        guard let driveService, let contentService else { return }
        // An earlier search may still be finishing its last download.
        while isReading {
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        isReading = true
        defer { isReading = false }
        let session = session
        do {
            let items = try await driveService.allPresentations()
            guard session == self.session else { return }
            entries = Dictionary(items.map { ($0.id, Entry($0, keeping: entries[$0.id])) },
                                 uniquingKeysWith: { first, _ in first })
            save()
        } catch {
            logger.error("could not list presentations: \(error, privacy: .public)")
            return
        }
        guard reading else { return }

        // The newest first: what somebody is looking for is more often recent.
        for entry in entries.values.filter(\.needsReading).sorted(by: { $0.modifiedAt > $1.modifiedAt }) {
            guard !Task.isCancelled else { break }
            guard !unreadable.contains(entry.version) else { continue }
            do {
                let text = try await contentService.text(of: entry.id)
                guard session == self.session else { return }
                entries[entry.id]?.text = text
                entries[entry.id]?.textVersion = entry.modifiedAt
            } catch SlideContentError.networkError {
                break
            } catch {
                // Still found by its name.
                unreadable.insert(entry.version)
                logger.error("could not read \(entry.id, privacy: .public): \(error, privacy: .public)")
            }
        }
        if session == self.session { save() }
    }

    /// For signing out: the next account must find none of this.
    func forget() {
        session += 1
        entries = [:]
        try? FileManager.default.removeItem(at: file)
        KeychainService.delete(forKey: Self.keychainKey)
    }

    // MARK: - On disk

    private func load() {
        guard !hasLoaded else { return }
        hasLoaded = true
        guard let key = KeychainService.load(forKey: Self.keychainKey).flatMap({ Data(base64Encoded: $0) }),
              let sealed = try? Data(contentsOf: file),
              let json = try? DriveFileCrypto.decrypt(sealed, dek: Bytes(key)),
              let kept = try? JSONDecoder().decode([Entry].self, from: json) else { return }
        entries = Dictionary(kept.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Best effort: without it, the next launch reads everything again.
    private func save() {
        do {
            var key = KeychainService.load(forKey: Self.keychainKey).flatMap { Data(base64Encoded: $0) }
            if key == nil {
                let new = Data(Sodium().secretStream.xchacha20poly1305.key())
                guard KeychainService.save(new.base64EncodedString(), forKey: Self.keychainKey) else { return }
                key = new
            }
            guard let key else { return }
            let sealed = try DriveFileCrypto.encryptNEB1(try JSONEncoder().encode(Array(entries.values)), dek: Bytes(key))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try sealed.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var (url, values) = (file, URLResourceValues())
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        } catch {
            logger.error("could not keep the search index: \(error, privacy: .public)")
        }
    }
}

// MARK: - Reading

extension SlideContentService {

    /// The words in a presentation. Unlike opening one, this keeps no offline copy, which would push
    /// out those of the decks really opened, and makes no key for a file that has none.
    func text(of fileID: String) async throws -> String {
        let token = try await authorizedToken()
        let stored = try await fetchEncryptedContent(fileID: fileID, token: token)
        var dek: Bytes?
        if !stored.isEmpty, !PptxCodec.isPackage(stored) {
            guard let key = try await fetchSealedDEK(fileID: fileID, token: token) else {
                throw SlideContentError.decryptionFailed
            }
            dek = try unsealDEK(key.sealed, keyVersion: key.keyVersion, fileID: fileID)
        }
        // Off the main actor: a deck full of pictures takes a while to unpack.
        return try await Task.detached(priority: .utility) { [dek] in
            let package = try dek.map { try DriveFileCrypto.decrypt(stored, dek: $0) } ?? stored
            return SlideDeck.decodePackage(from: package).slides.map(\.plainText).joined(separator: " ")
        }.value
    }
}
