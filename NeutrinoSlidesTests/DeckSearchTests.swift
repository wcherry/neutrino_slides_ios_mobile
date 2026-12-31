import XCTest
import Sodium
@testable import NeutrinoSlides

/// Search inside presentations the server can't read.
@MainActor
final class DeckSearchTests: XCTestCase {

    private var content: SlideContentService!
    private var drive: SlidesDriveService!
    private var file: URL!
    private var search: DeckSearch!
    private var files: [String] = []
    private var shared: [String] = []
    private var bodies: [String: Data] = [:]
    private var isOffline = false

    override func setUp() async throws {
        MockURLProtocol.reset()
        TestServer.use()
        TestKeys.install()
        TestTokens.install()
        let session = MockURLProtocol.makeSession()
        content = SlideContentService(session: session)
        drive = SlidesDriveService(session: session)
        file = makeTemporaryDirectory().appendingPathComponent("index.bin")
        search = makeSearch()
        let dek = Sodium().secretStream.xchacha20poly1305.key()
        let key = try content.sealDEK(dek)

        func sealed(_ words: String, notes: String = "") throws -> Data {
            let deck = Fixture.deckContent(slides: [Fixture.slide(elements: [Fixture.textElement(content: words)], notes: notes)])
            return try content.encrypt(data: try deck.packaged(), dek: dek, xcss: Sodium().secretStream.xchacha20poly1305)
        }
        bodies = ["a": try sealed("Quarterly résumé of the harbour project"),
                  "b": try sealed("Nothing much", notes: "Mention the harbour"),
                  "bad": Data(repeating: 9, count: 200)]
        files = [Fixture.fileJSON(id: "a", name: "Plan.pptx"), Fixture.fileJSON(id: "bad", name: "Harbour map.pptx")]
        shared = [Fixture.fileJSON(id: "b", name: "Talk.pptx", updatedAt: Date(timeIntervalSince1970: 1_700_000_500))]

        MockURLProtocol.handler = { [unowned self] request in
            if isOffline { throw URLError(.notConnectedToInternet) }
            let path = request.url!.path
            let id = path.components(separatedBy: "/files/").last!
            var body: Data
            if path.hasSuffix("/key") {
                body = Data(#"{"encryptedFileKey":"\#(key.sealed)","keyVersion":\#(key.keyVersion)}"#.utf8)
            } else if path.hasSuffix("/drive/files") {
                body = Fixture.listing(files: files)
            } else if path.hasSuffix("/shared-with-me") {
                body = Fixture.listing(files: shared)
            } else {
                body = bodies[id] ?? Data()
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
    }

    override func tearDown() {
        search.forget()
        MockURLProtocol.reset()
        TestKeys.remove()
        TestTokens.remove()
        TestServer.reset()
        super.tearDown()
    }

    private func makeSearch() -> DeckSearch {
        let search = DeckSearch(file: file)
        search.driveService = drive
        search.contentService = content
        return search
    }

    private var downloads: [String] {
        MockURLProtocol.requests.map(\.url!.path).compactMap { path in bodies.keys.first { path.hasSuffix("/files/\($0)") } }
    }

    func testTextNotesAndNamesAreFoundWithNamesFirst() async {
        await search.refresh(reading: true)
        XCTAssertEqual(search.results(for: "HARBOUR").map(\.id), ["bad", "b", "a"])
        XCTAssertEqual(search.results(for: "resume harb").map(\.id), ["a"])
        XCTAssertEqual(search.results(for: "plan quarterly").map(\.id), ["a"])
        XCTAssertEqual(search.results(for: "submarine").map(\.id), [])
        XCTAssertEqual(search.results(for: "  ").map(\.id), [])
        XCTAssertEqual(search.results(for: "mention").first?.excerpt, "Nothing much Mention the harbour")
        XCTAssertEqual(search.results(for: "mention").first?.item.isShared, true)
        XCTAssertNil(search.results(for: "map").first?.excerpt)
    }

    func testWithoutReadingNothingIsDownloadedAndNamesAreFound() async {
        await search.refresh(reading: false)
        XCTAssertEqual(downloads, [])
        XCTAssertEqual(search.results(for: "harbour").map(\.id), ["bad"])
        XCTAssertEqual(search.unreadCount, 3)
    }

    func testOnlyWhatChangedIsReadAgainAndWhatIsGoneIsNotFound() async throws {
        await search.refresh(reading: true)
        let before = downloads.count
        bodies["a"] = bodies["b"]
        files = [Fixture.fileJSON(id: "a", name: "Plan.pptx", updatedAt: Date(timeIntervalSince1970: 1_800_000_000))]
        await search.refresh(reading: true)
        XCTAssertEqual(Array(downloads.dropFirst(before)), ["a"])
        XCTAssertEqual(search.results(for: "quarterly").map(\.id), [])
        XCTAssertEqual(search.results(for: "harbour").map(\.id), ["a", "b"])
    }

    func testTheIndexOutlivesALaunchAndIsNotReadableOnDisk() async throws {
        await search.refresh(reading: true)
        let stored = try Data(contentsOf: file)
        XCTAssertNil(stored.range(of: Data("Quarterly".utf8)))

        isOffline = true
        let relaunched = makeSearch()
        await relaunched.refresh(reading: true)
        XCTAssertEqual(relaunched.results(for: "quarterly").map(\.id), ["a"])
    }

    func testSigningOutLeavesNothing() async {
        await search.refresh(reading: true)
        search.forget()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(search.results(for: "harbour"), [])
        isOffline = true
        let next = makeSearch()
        await next.refresh(reading: true)
        XCTAssertEqual(next.results(for: "harbour"), [])
    }
}
