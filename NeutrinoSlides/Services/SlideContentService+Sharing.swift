import Foundation
import NeutrinoCore
import NeutrinoCrypto

// MARK: - SharePerson

/// Someone with access to a presentation, as `GET /api/v1/drive/files/{id}/permissions` lists them.
struct SharePerson: Identifiable, Hashable, Decodable {
    let id: String
    let email: String
    let name: String
    let role: ShareRole

    init(id: String, email: String, name: String, role: ShareRole) {
        (self.id, self.email, self.name, self.role) = (id, email, name, role)
    }

    private enum CodingKeys: String, CodingKey { case userId, userEmail, userName, role }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .userId)
        email = try values.decodeIfPresent(String.self, forKey: .userEmail) ?? ""
        name = try values.decodeIfPresent(String.self, forKey: .userName) ?? ""
        role = ShareRole(serverValue: try values.decode(String.self, forKey: .role))
    }

    var displayName: String { !name.isEmpty ? name : !email.isEmpty ? email : "Unknown person" }
    /// Left out when it would repeat the name.
    var detail: String? { name.isEmpty || email.isEmpty ? nil : email }
}

/// A Neutrino account found by name or email.
struct DirectoryUser: Identifiable, Hashable, Decodable {
    let id: String
    let email: String
    let name: String

    var displayName: String { name.isEmpty ? email : name }
}

// MARK: - Sharing

/// Sharing an encrypted presentation takes two steps: permission to download it, and its key sealed
/// to the other person's public key so that they can read what they download. The server only ever
/// has the sealed key.
extension SlideContentService {

    /// Everyone with access, the owner first. Only the owner may ask.
    func people(with fileID: String) async throws -> [SharePerson] {
        struct Response: Decodable { let permissions: [SharePerson] }
        let response: Response = try await call("GET", "/api/v1/drive/files/\(fileID)/permissions")
        return response.permissions.sorted {
            ($0.role == .owner ? 0 : 1, $0.displayName.localizedLowercase, $0.id)
                < ($1.role == .owner ? 0 : 1, $1.displayName.localizedLowercase, $1.id)
        }
    }

    func findPeople(matching query: String) async throws -> [DirectoryUser] {
        var url = URLComponents()
        url.path = "/api/v1/auth/users/search"
        url.queryItems = [URLQueryItem(name: "q", value: query)]
        // A plus sign is a space to the server, and common in email addresses.
        return try await call("GET", url.string?.replacingOccurrences(of: "+", with: "%2B") ?? "")
    }

    /// Gives `user` access, then the key.
    ///
    /// - Returns: false when they have no public key yet. They have access, but can't read the
    ///   presentation until ``sendKey(of:to:)`` succeeds.
    func share(_ fileID: String, with user: DirectoryUser, role: ShareRole) async throws -> Bool {
        struct Body: Encodable { let userId, userEmail, userName, role: String }
        try await send("POST", "/api/v1/drive/files/\(fileID)/permissions",
                       Body(userId: user.id, userEmail: user.email, userName: user.name, role: role.rawValue))
        return try await sendKey(of: fileID, to: user.id)
    }

    func setRole(_ role: ShareRole, of userID: String, on fileID: String) async throws {
        try await send("PATCH", "/api/v1/drive/files/\(fileID)/permissions/\(userID)", ["role": role.rawValue])
    }

    /// Takes away the access, and with it the person's copy of the key.
    func stopSharing(_ fileID: String, with userID: String) async throws {
        _ = try await request("DELETE", "/api/v1/drive/files/\(fileID)/permissions/\(userID)", body: nil)
    }

    func hasPublicKey(_ userID: String) async throws -> Bool {
        try await publicKey(of: userID) != nil
    }

    /// Seals the file's key to `userID`. False when they have no public key to seal it to.
    func sendKey(of fileID: String, to userID: String) async throws -> Bool {
        struct Body: Encodable { let recipientId, encryptedFileKey: String; let keyVersion: Int }
        guard let theirs = try await publicKey(of: userID) else { return false }
        guard let recipientKey = Data(base64URLEncoded: theirs.publicKey) else {
            throw SlideContentError.encryptionFailed
        }
        let token = try await authorizedToken()
        // A file with no key isn't encrypted, so access is all it takes.
        guard let mine = try await fetchSealedDEK(fileID: fileID, token: token) else { return true }
        let dek = try unsealDEK(mine.sealed, keyVersion: mine.keyVersion)
        try await send("POST", "/api/v1/drive/files/\(fileID)/key/share",
                       Body(recipientId: userID,
                            encryptedFileKey: try DriveFileCrypto.seal(dek: dek, toPublicKey: Array(recipientKey)),
                            // Theirs, not ours: it is what they look the key up by.
                            keyVersion: theirs.version ?? 1))
        return true
    }

    // MARK: - Requests

    private struct PublicKey: Decodable {
        let publicKey: String
        let version: Int?
    }

    private func publicKey(of userID: String) async throws -> PublicKey? {
        do {
            return try await call("GET", "/api/v1/auth/users/\(userID)/public-key")
        } catch SlideContentError.serverError(statusCode: 404) {
            return nil
        }
    }

    private func call<T: Decodable>(_ method: String, _ path: String) async throws -> T {
        let data = try await request(method, path, body: nil)
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw SlideContentError.decodingError(underlying: error) }
    }

    private func send(_ method: String, _ path: String, _ body: some Encodable) async throws {
        _ = try await request(method, path, body: try JSONEncoder().encode(body))
    }

    private func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        var request = try makeRequest(method: method, path: path, token: try await authorizedToken())
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (data, response) = try await data(for: request)
        try Self.checkStatus(response, data: data)
        return data
    }
}
