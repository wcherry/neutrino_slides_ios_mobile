import Foundation
import Sodium
import NeutrinoCore

// MARK: - SlideVersion

/// One saved version of a presentation, from `GET /api/v1/drive/files/{id}/versions`.
struct SlideVersion: Identifiable, Hashable, Decodable {
    let id: String
    let versionNumber: Int
    let sizeBytes: Int64
    /// The name it was saved with, if it was given one.
    let label: String?
    let createdAt: Date
    /// The file's version after this one was saved. Only in the answer to saving it.
    let contentVersion: Int?

    var title: String {
        guard let label, !label.isEmpty else { return "Version \(versionNumber)" }
        return label
    }
}

// MARK: - Version history

/// A version is stored as the ciphertext that was uploaded at the time, and a file keeps one key for
/// its whole life, so the key the editor already holds opens every version.
///
/// Autosave doesn't make versions: only the first save and ``saveVersion(_:of:dek:label:expectedContentVersion:)``
/// do.
extension SlideContentService {

    /// Every version, newest first.
    func versions(of fileID: String) async throws -> [SlideVersion] {
        struct Response: Decodable { let versions: [SlideVersion] }
        let request = try makeRequest(method: "GET", path: "/api/v1/drive/files/\(fileID)/versions",
                                      token: try await authorizedToken())
        return try Self.decoder.decode(Response.self, from: try await body(of: request)).versions
    }

    func deck(ofVersion versionID: String, fileID: String, dek: Bytes) async throws -> SlideDeck {
        let request = try makeRequest(
            method: "GET", path: "/api/v1/drive/files/\(fileID)/versions/\(versionID)/download",
            token: try await authorizedToken())
        let stored = try await body(of: request)
        // Read as the current content is, except that a version nobody can read is said to be so,
        // not shown as an empty deck: the next tap may be Restore.
        let package = PptxCodec.isPackage(stored) ? stored : try decrypt(data: stored, dek: dek)
        guard PptxCodec.isPackage(package) else { throw SlideContentError.decryptionFailed }
        return SlideDeck.decodePackage(from: package)
    }

    /// Saves `deck` as the presentation's content and keeps it as a version.
    func saveVersion(_ deck: SlideDeck, of fileID: String, dek: Bytes, label: String,
                     expectedContentVersion: Int?) async throws -> SlideVersion {
        let ciphertext = try encrypt(data: try deck.packaged(), dek: dek,
                                     xcss: Self.sodium.secretStream.xchacha20poly1305)
        var form = MultipartFormBody()
        // Before the file: the server stops reading once it has that.
        form.appendField(name: "label", value: label)
        form.appendFile(name: "file", fileName: Self.contentFileName,
                        mimeType: "application/octet-stream", data: ciphertext)
        var path = "/api/v1/drive/files/\(fileID)/versions"
        if let expectedContentVersion { path += "?expectedContentVersion=\(expectedContentVersion)" }
        var request = try makeRequest(method: "POST", path: path, token: try await authorizedToken())
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        let (data, response) = try await upload(request, body: form.finalized())
        try Self.checkStatus(response, data: data)
        return try Self.decoder.decode(SlideVersion.self, from: data)
    }

    /// Makes a version the presentation's content again. What it replaces stays in the history.
    func restore(versionID: String, fileID: String) async throws {
        let request = try makeRequest(
            method: "POST", path: "/api/v1/drive/files/\(fileID)/versions/\(versionID)/restore",
            token: try await authorizedToken())
        _ = try await body(of: request)
    }

    private func body(of request: URLRequest) async throws -> Data {
        let (data, response) = try await data(for: request)
        try Self.checkStatus(response, data: data)
        return data
    }
}
