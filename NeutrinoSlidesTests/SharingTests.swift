import XCTest
import Sodium
@testable import NeutrinoSlides

/// Sharing: the access, and the key that makes it worth having.
@MainActor
final class SharingTests: XCTestCase {

    private var service: SlideContentService!
    private let dek = Sodium().secretStream.xchacha20poly1305.key()
    private let ana = Sodium().box.keyPair()!
    private let user = DirectoryUser(id: "ana", email: "ana+work@example.com", name: "Ana")
    /// What `/users/ana/public-key` answers, or nil for somebody with no key.
    private var publicKey: String?

    override func setUp() async throws {
        MockURLProtocol.reset()
        TestServer.use()
        TestKeys.install()
        TestTokens.install()
        service = SlideContentService(session: MockURLProtocol.makeSession())
        publicKey = #"{"userId":"ana","publicKey":"\#(TestKeys.base64URL(Data(ana.publicKey)))","version":3}"#
        let mine = try service.sealDEK(dek)
        MockURLProtocol.handler = { [unowned self] request in
            var (status, body) = (200, "{}")
            switch (request.httpMethod!, request.url!.path) {
            case ("GET", "/api/v1/auth/users/ana/public-key"): (status, body) = publicKey.map { (200, $0) } ?? (404, "{}")
            case ("GET", "/api/v1/drive/files/d1/key"):
                body = #"{"encryptedFileKey":"\#(mine.sealed)","keyVersion":\#(mine.keyVersion)}"#
            case ("GET", "/api/v1/auth/users/search"): body = "[]"
            case ("GET", _):
                body = #"{"permissions":[{"userId":"z","userName":"Bo","userEmail":"bo@example.com","role":"viewer"},{"userId":"me","userName":"Zoe","userEmail":"","role":"owner"},{"userId":"g","userName":"","userEmail":"","role":"admin"}]}"#
            default: break
            }
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
    }

    override func tearDown() {
        MockURLProtocol.reset()
        TestKeys.remove()
        TestTokens.remove()
        TestServer.reset()
        super.tearDown()
    }

    private func sent(_ ending: String) throws -> [String: Any]? {
        guard let index = MockURLProtocol.requests.firstIndex(where: {
            $0.httpMethod != "GET" && $0.url!.path.hasSuffix(ending)
        }) else { return nil }
        return jsonObject(MockURLProtocol.bodies[index])
    }

    func testThePersonIsGivenAccessAndAKeyOnlyTheyCanOpen() async throws {
        let canRead = try await service.share("d1", with: user, role: .editor)
        XCTAssertTrue(canRead)
        XCTAssertEqual(try sent("/permissions") as? [String: String],
                       ["userId": "ana", "userEmail": "ana+work@example.com", "userName": "Ana", "role": "editor"])

        let key = try XCTUnwrap(try sent("/key/share"))
        XCTAssertEqual(key["recipientId"] as? String, "ana")
        XCTAssertEqual(key["keyVersion"] as? Int, 3)
        let sealed = try XCTUnwrap(Data(base64URLEncoded: try XCTUnwrap(key["encryptedFileKey"] as? String)))
        XCTAssertEqual(Sodium().box.open(anonymousCipherText: Array(sealed), recipientPublicKey: ana.publicKey,
                                         recipientSecretKey: ana.secretKey), dek)
    }

    func testSomeoneWithNoKeyGetsAccessAndTheOwnerIsTold() async throws {
        publicKey = nil
        let canRead = try await service.share("d1", with: user, role: .viewer)
        XCTAssertFalse(canRead)
        XCTAssertNotNil(try sent("/permissions"))
        XCTAssertNil(try sent("/key/share"))
    }

    func testTheOwnerIsListedFirstAndAnUnknownRoleIsTheLeastOne() async throws {
        let people = try await service.people(with: "d1")
        XCTAssertEqual(people.map(\.displayName), ["Zoe", "Bo", "Unknown person"])
        XCTAssertEqual(people.map(\.role), [.owner, .viewer, .viewer])
        XCTAssertEqual(people.map(\.detail), [nil, "bo@example.com", nil])
    }

    func testAPlusInAnEmailIsSearchedForAsAPlus() async throws {
        _ = try await service.findPeople(matching: "ana+work@example.com")
        XCTAssertEqual(MockURLProtocol.requests.first?.url?.query(percentEncoded: true), "q=ana%2Bwork@example.com")
    }

    func testRemovingAndChangingAccess() async throws {
        try await service.setRole(.viewer, of: "ana", on: "d1")
        try await service.stopSharing("d1", with: "ana")
        let requests = MockURLProtocol.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["PATCH", "DELETE"])
        XCTAssertEqual(Set(requests.map(\.url!.path)), ["/api/v1/drive/files/d1/permissions/ana"])
    }
}
