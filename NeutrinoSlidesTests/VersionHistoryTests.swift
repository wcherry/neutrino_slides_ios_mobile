import XCTest
import Sodium
@testable import NeutrinoSlides

/// Saved versions: what is sent, what is read back, and what restoring does to the open deck.
@MainActor
final class VersionHistoryTests: XCTestCase {

    private var service: SlideContentService!
    private var model: DeckEditorModel!
    private let dek = Sodium().secretStream.xchacha20poly1305.key()
    /// The deck the server holds, which a restore replaces.
    private var content = Data()
    private var contentVersion = 4

    override func setUp() async throws {
        MockURLProtocol.reset()
        TestServer.use()
        TestKeys.install()
        TestTokens.install()
        service = SlideContentService(session: MockURLProtocol.makeSession())
        model = DeckEditorModel(item: Fixture.deck(id: "d1"), contentService: service, driveService: nil)
        content = try sealed(notes: "now")
        let old = try sealed(notes: "before")
        let key = try service.sealDEK(dek)
        MockURLProtocol.handler = { [unowned self] request in
            let path = request.url!.path
            var body = Data()
            switch (request.httpMethod!, path.components(separatedBy: "/d1").last!) {
            case ("GET", "/info"): body = Data(info.utf8)
            case ("GET", "/key"):
                body = Data(#"{"encrypted_file_key":"\#(key.sealed)","key_version":\#(key.keyVersion)}"#.utf8)
            case ("GET", "/versions"): body = Data(#"{"versions":[\#(version)],"total":1}"#.utf8)
            case ("GET", "/versions/v1/download"): body = old
            case ("GET", "/versions/broken/download"): body = Data(repeating: 7, count: 90)
            case ("POST", "/versions"):
                contentVersion += 1
                body = Data(version.replacingOccurrences(of: "}", with: ",\"contentVersion\":\(contentVersion)}").utf8)
            case ("POST", "/versions/v1/restore"):
                (content, contentVersion) = (old, contentVersion + 1)
                body = Data("{}".utf8)
            case ("PUT", "/autosave"):
                contentVersion += 1
                body = Data(info.utf8)
            default: body = content
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
    }

    override func tearDown() {
        MockURLProtocol.reset()
        TestKeys.remove()
        TestTokens.remove()
        TestServer.reset()
        super.tearDown()
    }

    private let version = #"{"id":"v1","fileId":"d1","versionNumber":2,"sizeBytes":9,"label":"Draft","createdAt":"2026-08-10T12:00:00Z","isNamed":true}"#

    private var info: String {
        """
        {"id":"d1","name":"Kickoff.pptx","sizeBytes":10,"folderId":null,"mimeType":"\(SlideItem.slideMIME)",
         "updatedAt":"2026-08-10T12:00:00","yourRole":"owner","contentVersion":\(contentVersion)}
        """
    }

    private func sealed(notes: String) throws -> Data {
        let deck = Fixture.deckContent(slides: [Fixture.slide(notes: notes)])
        return try service.encrypt(data: try deck.packaged(), dek: dek, xcss: Sodium().secretStream.xchacha20poly1305)
    }

    private func sent(_ method: String, _ ending: String) -> [URLRequest] {
        MockURLProtocol.requests.filter { $0.httpMethod == method && $0.url!.path.hasSuffix(ending) }
    }

    func testAVersionIsReadWithTheKeyTheDeckHas() async throws {
        await model.load()
        let versions = try await model.versions()
        XCTAssertEqual(versions.map(\.title), ["Draft"])
        let deck = try await model.deck(of: versions[0])
        XCTAssertEqual(deck.slides.first?.notes, "before")
    }

    func testAVersionThatCannotBeReadIsNotShownAsAnEmptyDeck() async {
        do {
            _ = try await service.deck(ofVersion: "broken", fileID: "d1", dek: dek)
            XCTFail("should have thrown")
        } catch {}
    }

    func testSavingAVersionSavesWhatIsOnScreenAndTheNextSaveIsNoConflict() async throws {
        await model.load()
        model.setNotes("edited")
        await model.saveVersion(label: "Final")
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertEqual(sent("POST", "/versions").first?.url?.query, "expectedContentVersion=4")
        let index = try XCTUnwrap(MockURLProtocol.requests.firstIndex { $0.httpMethod == "POST" })
        XCTAssertNotNil(MockURLProtocol.bodies[index].range(of: Data("Final".utf8)))

        model.setNotes("edited again")
        await model.flush()
        XCTAssertEqual(sent("PUT", "/autosave").first?.url?.query, "expectedContentVersion=5")
    }

    func testRestoringSavesFirstThenShowsTheOldDeck() async throws {
        await model.load()
        model.setNotes("last words")
        let old = try await model.versions()[0]
        try await model.restore(old)

        let writes = MockURLProtocol.requests.filter { $0.httpMethod != "GET" }.map { $0.url!.lastPathComponent }
            .filter { $0 != "thumbnail" }
        XCTAssertEqual(writes, ["autosave", "restore"])
        XCTAssertEqual(model.currentSlide?.notes, "before")
        XCTAssertFalse(model.canUndo)

        model.setNotes("on from there")
        await model.flush()
        XCTAssertEqual(sent("PUT", "/autosave").last?.url?.query, "expectedContentVersion=6")
    }
}
