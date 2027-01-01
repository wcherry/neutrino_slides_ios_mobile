import XCTest
import NeutrinoCrypto
import Sodium
import NeutrinoCore
@testable import NeutrinoSlides

/// The encrypted body: the round trip, the key handling, and the three checks the server no longer
/// does for us.
@MainActor
final class SlideContentServiceTests: XCTestCase {

    private var service: SlideContentService!

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
        TestServer.use()
        TestKeys.install()
        TestTokens.install()
        service = SlideContentService(session: MockURLProtocol.makeSession())
    }

    override func tearDown() {
        MockURLProtocol.reset()
        TestKeys.remove()
        TestTokens.remove()
        TestServer.reset()
        super.tearDown()
    }

    // MARK: - Preview

    /// Sealed with the file's own key, so the server can't see it (neutrino#383). A file without a key
    /// is readable itself, and so is its preview.
    func testThePreviewIsSealedWithTheFilesKey() async throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 1]), dek = DriveFileCrypto.newDEK()
        let key = try service.sealDEK(dek)
        let ref = Data("{\"encrypted_file_key\":\"\(key.sealed)\",\"key_version\":\(key.keyVersion)}".utf8)
        for status in [200, 404] {
            MockURLProtocol.reset()
            MockURLProtocol.route([
                (suffix: "/key", statusCode: status, body: ref), (suffix: "/thumbnail", statusCode: 200, body: Data()),
            ])
            try await service.setPreview(jpeg, for: "file-1")
            let sent = try XCTUnwrap(MockURLProtocol.bodies.last)
            XCTAssertEqual(status == 200 ? try SealedThumbnail.open(sent, dek: dek) : sent, jpeg)
        }
    }

    // MARK: - Crypto

    func testEncryptAndDecryptRoundTrip() throws {
        let dek = Sodium().secretStream.xchacha20poly1305.key()
        let text = Fixture.seededDeckJSON

        let ciphertext = try service.encrypt(data: Data(text.utf8), dek: dek,
                                             xcss: Sodium().secretStream.xchacha20poly1305)
        let plaintext = try service.decrypt(data: ciphertext, dek: dek)

        XCTAssertEqual(String(decoding: plaintext, as: UTF8.self), text)
        XCTAssertNotEqual(ciphertext, Data(text.utf8))
    }

    /// Another client may write the body as NEB1, the chunked format (neutrino#318).
    func testDecryptOpensANEB1Body() throws {
        let dek = Sodium().secretStream.xchacha20poly1305.key()
        let deck = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let body = try DriveFileCrypto.encryptNEB1(deck, dek: dek, chunkSize: 4096)
        XCTAssertEqual(try service.decrypt(data: body, dek: dek), deck)

        var damaged = body
        damaged[damaged.count - 1] ^= 1
        XCTAssertThrowsError(try service.decrypt(data: damaged, dek: dek))
    }

    func testSavesAreNEB1() throws {
        let dek = Sodium().secretStream.xchacha20poly1305.key()

        let ciphertext = try service.encrypt(data: Data("x".utf8), dek: dek,
                                             xcss: Sodium().secretStream.xchacha20poly1305)

        // NEB1, the chunked format the web writes and every client reads (neutrino#350).
        XCTAssertTrue(ciphertext.starts(with: DriveFileCrypto.neb1Magic))
        XCTAssertEqual(try service.decrypt(data: ciphertext, dek: dek), Data("x".utf8))
    }

    func testDecryptingWithTheWrongKeyFails() throws {
        let dek = Sodium().secretStream.xchacha20poly1305.key()
        let other = Sodium().secretStream.xchacha20poly1305.key()
        let ciphertext = try service.encrypt(data: Data("secret".utf8), dek: dek,
                                             xcss: Sodium().secretStream.xchacha20poly1305)

        XCTAssertThrowsError(try service.decrypt(data: ciphertext, dek: other))
    }

    func testTruncatedContentIsRefusedRatherThanRead() {
        let dek = Sodium().secretStream.xchacha20poly1305.key()

        XCTAssertThrowsError(try service.decrypt(data: Data([1, 2, 3]), dek: dek))
    }

    func testSealAndUnsealTheFileKey() throws {
        let dek = Sodium().secretStream.xchacha20poly1305.key()

        let sealed = try service.sealDEK(dek)
        let opened = try service.unsealDEK(sealed.sealed, keyVersion: sealed.keyVersion)

        XCTAssertEqual(opened, dek)
        XCTAssertEqual(sealed.keyVersion, 1)
    }

    func testAKeyVersionThisDeviceLacksIsReportedAsSuchRatherThanAsCorruption() throws {
        // Sealed to a key this device does not hold. Sealing to the device's own key and naming v7
        // would now open — a ref naming the wrong version is repaired, not refused.
        let dek = Sodium().secretStream.xchacha20poly1305.key()
        let absentKey = Sodium().box.keyPair()!
        let sealed = Sodium().utils.bin2base64(
            Sodium().box.seal(message: dek, recipientPublicKey: absentKey.publicKey)!,
            variant: .URLSAFE_NO_PADDING)!

        XCTAssertThrowsError(try service.unsealDEK(sealed, keyVersion: 7)) { error in
            guard case SlideContentError.missingKeyVersion(let version) = error else {
                return XCTFail("expected missingKeyVersion, got \(error)")
            }
            XCTAssertEqual(version, 7)
        }
    }

    func testARefNamingTheWrongVersionStillOpens() throws {
        // What the vault unlock produced on a rotated account: sealed to the key this device holds,
        // recorded under a version that is not that key's.
        let dek = Sodium().secretStream.xchacha20poly1305.key()
        let sealed = try service.sealDEK(dek)

        XCTAssertEqual(try service.unsealDEK(sealed.sealed, keyVersion: 7), dek)
    }

    func testWithNoKeyAtAllSealingSaysSoPlainly() {
        TestKeys.remove()
        let dek = Sodium().secretStream.xchacha20poly1305.key()

        XCTAssertThrowsError(try service.sealDEK(dek)) { error in
            guard case SlideContentError.noEncryptionKey = error else {
                return XCTFail("expected noEncryptionKey, got \(error)")
            }
        }
    }

    // MARK: - File info

    func testFileInfoDecidesWhetherAFileIsAPresentation() async throws {
        MockURLProtocol.respond(json: """
        {"id":"d1","name":"Kickoff","sizeBytes":10,"folderId":null,
         "mimeType":"\(SlideItem.slideMIME)","updatedAt":"2026-08-10T12:00:00",
         "yourRole":"editor","contentVersion":3}
        """)

        let info = try await service.fileInfo(for: "d1")

        XCTAssertEqual(info?.isNativeDeck, true)
        XCTAssertEqual(info?.isEditable, true)
        XCTAssertEqual(info?.contentVersion, 3)
        XCTAssertEqual(info?.isLive, true)
    }

    func testASpreadsheetIsNotAPresentation() async throws {
        MockURLProtocol.respond(json: """
        {"id":"d1","name":"Budget.xlsx","sizeBytes":10,"folderId":null,
         "mimeType":"\(Fixture.spreadsheetMIME)","updatedAt":"2026-08-10T12:00:00","yourRole":"owner"}
        """)

        let info = try await service.fileInfo(for: "d1")

        XCTAssertEqual(info?.isNativeDeck, false)
    }

    func testAFileThatIsGoneOrNotSharedReadsAsNothingRatherThanAnError() async throws {
        MockURLProtocol.respond(json: "{}", statusCode: 404)
        let missing = try await service.fileInfo(for: "d1")
        XCTAssertNil(missing)

        MockURLProtocol.respond(json: "{}", statusCode: 403)
        let forbidden = try await service.fileInfo(for: "d1")
        XCTAssertNil(forbidden)
    }

    func testATrashedFileIsDescribedButNotLive() async throws {
        MockURLProtocol.respond(json: """
        {"id":"d1","name":"Kickoff","sizeBytes":10,"folderId":null,
         "mimeType":"\(SlideItem.slideMIME)","updatedAt":"2026-08-10T12:00:00",
         "deletedAt":"2026-08-11T09:00:00","yourRole":"owner"}
        """)

        let info = try await service.fileInfo(for: "d1")

        XCTAssertEqual(info?.isLive, false)
    }

    func testZonelessTimestampsAreReadAsUTC() async throws {
        MockURLProtocol.respond(json: """
        {"id":"d1","name":"Kickoff","sizeBytes":10,"folderId":null,
         "mimeType":"\(SlideItem.slideMIME)","updatedAt":"2026-08-10T12:00:00","yourRole":"owner"}
        """)

        let info = try await service.fileInfo(for: "d1")

        var components = DateComponents()
        components.year = 2026; components.month = 8; components.day = 10
        components.hour = 12; components.minute = 0
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(info?.updatedAt, calendar.date(from: components))
    }

    // MARK: - Create

    func testCreatingAPresentationStoresItsKeyAndReturnsTheServersIdentity() async throws {
        MockURLProtocol.handler = { request in
            let ok = { (data: Data) in
                (HTTPURLResponse(url: request.url!, statusCode: 200,
                                 httpVersion: nil, headerFields: nil)!, data)
            }
            if request.url?.path.hasSuffix("/key") == true { return ok(Data("{}".utf8)) }
            return ok(Data("""
            {"id":"new-1","name":"Kickoff","folderId":"f1","sizeBytes":0,
             "mimeType":"\(SlideItem.slideMIME)","updatedAt":"2026-08-10T12:00:00",
             "contentVersion":1}
            """.utf8))
        }

        let item = try await service.createPresentation(name: "Kickoff", parentID: "f1")

        XCTAssertEqual(item.id, "new-1")
        XCTAssertEqual(item.parentID, "f1")
        XCTAssertTrue(item.isNativeDeck)
        XCTAssertEqual(item.contentVersion, 1)

        let keyRequest = MockURLProtocol.request { $0.url?.path.hasSuffix("/key") == true }
        XCTAssertEqual(keyRequest?.httpMethod, "PUT")
    }

    func testTheCreateRequestNamesTheFileAndItsMimeType() async throws {
        MockURLProtocol.handler = { request in
            let ok = { (data: Data) in
                (HTTPURLResponse(url: request.url!, statusCode: 200,
                                 httpVersion: nil, headerFields: nil)!, data)
            }
            if request.url?.path.hasSuffix("/key") == true { return ok(Data("{}".utf8)) }
            return ok(Data("""
            {"id":"new-1","name":"Kickoff","folderId":null,"sizeBytes":0,
             "mimeType":"\(SlideItem.slideMIME)","updatedAt":"2026-08-10T12:00:00"}
            """.utf8))
        }

        _ = try await service.createPresentation(name: "Kickoff", parentID: nil)

        let body = jsonObject(MockURLProtocol.bodies[0])
        // The extension is part of the file name so a download opens in PowerPoint.
        XCTAssertEqual(body["name"] as? String, "Kickoff.pptx")
        XCTAssertEqual(body["mimeType"] as? String, SlideItem.slideMIME)
        XCTAssertNotNil(body["id"], "the id is client-supplied so the editor can open it at once")
        XCTAssertNil(body["initialContent"], "the server would store it verbatim and unencrypted")
    }

    /// A personal access token's agent, a folder link and a shared folder's owner each need their own
    /// copy of a new file's key (neutrino#363).
    func testCreateSealsTheKeyToTheFoldersRecipients() async throws {
        await FolderKeyRecipients.clearCache()
        let agent = try XCTUnwrap(Sodium().box.keyPair())
        let agentKey = Data(agent.publicKey).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        MockURLProtocol.handler = { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let path = request.url?.path ?? ""
            if path.hasSuffix("/folders/reports/key-recipients") {
                return (ok, Data(#"{"recipients":[{"recipientId":"pat:t1","kind":"agent","publicKey":"\#(agentKey)","keyVersion":1}]}"#.utf8))
            }
            if path.hasSuffix("/key") || path.hasSuffix("/key/share") { return (ok, Data("{}".utf8)) }
            return (ok, Data("""
            {"id":"new-1","name":"Plan","folderId":"reports","sizeBytes":0,"mimeType":"\(SlideItem.slideMIME)",
             "updatedAt":"2026-08-10T12:00:00","contentVersion":1}
            """.utf8))
        }

        _ = try await service.createPresentation(name: "Plan", parentID: "reports")

        let paths = MockURLProtocol.requests.map { $0.url?.path ?? "" }
        let share = try XCTUnwrap(paths.firstIndex(of: "/api/v1/drive/files/new-1/key/share"), "\(paths)")
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: MockURLProtocol.bodies[share]) as? [String: Any])
        XCTAssertEqual(sent["recipientId"] as? String, "pat:t1")
        let dek = try DriveFileCrypto.openDEK(try XCTUnwrap(sent["encryptedFileKey"] as? String),
                                              publicKey: agent.publicKey, secretKey: agent.secretKey)

        // The agent's copy opens the file itself.
        let upload = try XCTUnwrap(paths.firstIndex { $0.hasSuffix("/autosave") })
        let body = MockURLProtocol.bodies[upload]
        let start = try XCTUnwrap(body.range(of: Data(DriveFileCrypto.neb1Magic)))
        let end = try XCTUnwrap(body.range(of: Data("\r\n--".utf8), options: .backwards))
        XCTAssertNoThrow(try service.decrypt(data: body.subdata(in: start.lowerBound..<end.lowerBound), dek: dek))
    }

    func testANewPresentationIsWrittenAsASealedPackageStraightAway() async throws {
        MockURLProtocol.handler = { request in
            let ok = { (data: Data) in
                (HTTPURLResponse(url: request.url!, statusCode: 200,
                                 httpVersion: nil, headerFields: nil)!, data)
            }
            if request.url?.path.hasSuffix("/key") == true { return ok(Data("{}".utf8)) }
            return ok(Data("""
            {"id":"new-1","name":"Kickoff.pptx","folderId":null,"sizeBytes":0,
             "mimeType":"\(SlideItem.slideMIME)","updatedAt":"2026-08-10T12:00:00","contentVersion":1}
            """.utf8))
        }

        _ = try await service.createPresentation(name: "Kickoff", parentID: nil)

        // A `.pptx` is created with no body at all; without this save it would download as zero
        // bytes. The save is guarded by the version the create returned.
        let index = try XCTUnwrap(MockURLProtocol.requests.firstIndex {
            $0.url?.path.hasSuffix("/autosave") == true
        })
        let save = MockURLProtocol.requests[index]
        XCTAssertEqual(save.httpMethod, "PUT")
        XCTAssertEqual(save.url?.query, "expectedContentVersion=1")
        let body = MockURLProtocol.bodies[index]
        // The package is ciphertext on the wire: no zip magic, and no slide XML in the clear.
        XCTAssertNil(body.range(of: Data([0x50, 0x4B, 0x03, 0x04])))
        XCTAssertNil(body.range(of: Data("Click to add title".utf8)))
    }

    // MARK: - Load

    func testLoadingDecryptsAndDecodesTheDeck() async throws {
        let dek = Sodium().secretStream.xchacha20poly1305.key()
        let sealed = try service.sealDEK(dek)
        let ciphertext = try service.encrypt(data: try Fixture.packagedDeck(), dek: dek,
                                             xcss: Sodium().secretStream.xchacha20poly1305)
        MockURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let ok = { (data: Data) in
                (HTTPURLResponse(url: request.url!, statusCode: 200,
                                 httpVersion: nil, headerFields: nil)!, data)
            }
            if path.hasSuffix("/info") {
                return ok(Data("""
                {"id":"d1","name":"Kickoff","sizeBytes":10,"folderId":null,
                 "mimeType":"\(SlideItem.slideMIME)","updatedAt":"2026-08-10T12:00:00",
                 "yourRole":"owner","contentVersion":2}
                """.utf8))
            }
            if path.hasSuffix("/key") {
                return ok(Data("""
                {"encrypted_file_key":"\(sealed.sealed)","key_version":1}
                """.utf8))
            }
            return ok(ciphertext)
        }

        let loaded = try await service.loadDeck(for: "d1")

        XCTAssertEqual(loaded.file.slides.count, 1)
        XCTAssertEqual(loaded.file.slides.first?.elements.first?.text?.content, "Click to add title")
        XCTAssertEqual(loaded.info.contentVersion, 2)
        XCTAssertFalse(loaded.needsInitialEncryption)
        XCTAssertEqual(loaded.dek, dek)
    }

    func testContentThatWillNotDecryptWithAnExistingKeyIsNeverReadAsPlaintext() async throws {
        let sealed = try service.sealDEK(Sodium().secretStream.xchacha20poly1305.key())
        MockURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let ok = { (data: Data) in
                (HTTPURLResponse(url: request.url!, statusCode: 200,
                                 httpVersion: nil, headerFields: nil)!, data)
            }
            if path.hasSuffix("/info") {
                return ok(Data("""
                {"id":"d1","name":"Kickoff","sizeBytes":10,"folderId":null,
                 "mimeType":"\(SlideItem.slideMIME)","updatedAt":"2026-08-10T12:00:00",
                 "yourRole":"owner"}
                """.utf8))
            }
            if path.hasSuffix("/key") {
                return ok(Data("{\"encrypted_file_key\":\"\(sealed.sealed)\",\"key_version\":1}".utf8))
            }
            // Bytes this key cannot open. Reading them as plaintext and saving over them would
            // turn a recoverable fault into data loss.
            return ok(Data(repeating: 7, count: 200))
        }

        do {
            _ = try await service.loadDeck(for: "d1")
            XCTFail("expected the load to fail")
        } catch SlideContentError.decryptionFailed {
            // Expected.
        }
    }

    // MARK: - Offline copies

    private func installOfflineCache() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("slides-ofc-\(UUID().uuidString)")
        service.offlineCache = OfflineFileCache(directory: directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    }

    func testAnOpenedDeckOpensReadOnlyFromItsOfflineCopyWhenTheServerIsUnreachable() async throws {
        installOfflineCache()
        var dek: Bytes = []
        dek = try stubLoad { request in
            let ciphertext = try! self.service.encrypt(data: try! Fixture.packagedDeck(), dek: dek,
                                                       xcss: Sodium().secretStream.xchacha20poly1305)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, ciphertext)
        }
        let online = try await service.loadDeck(for: "d1")
        XCTAssertNil(online.offlineCopyDate)

        MockURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let offline = try await service.loadDeck(for: "d1")

        XCTAssertNotNil(offline.offlineCopyDate)
        XCTAssertEqual(offline.file.slides.count, online.file.slides.count)
        XCTAssertEqual(offline.dek, dek)
        XCTAssertEqual(offline.info.name, "Kickoff.pptx")
        XCTAssertEqual(offline.info.contentVersion, 1)
        XCTAssertEqual(service.offlineCopies.map(\.id), ["d1"])
    }

    func testAPlaintextPackageIsNeverKept() async throws {
        installOfflineCache()
        try stubLoad { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
             try! Fixture.packagedDeck())
        }
        _ = try await service.loadDeck(for: "d1")
        XCTAssertTrue(service.offlineCopies.isEmpty, "the cache holds nothing a stolen disk could read")
    }

    func testWithNoOfflineCopyTheNetworkErrorStands() async {
        installOfflineCache()
        MockURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await service.loadDeck(for: "d1")
            XCTFail("expected the network error")
        } catch SlideContentError.networkError {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    /// Stubs a load whose key ref exists and whose content request answers with `content`.
    private func stubLoad(content: @escaping (URLRequest) -> (HTTPURLResponse, Data)) throws -> Bytes {
        let dek = Sodium().secretStream.xchacha20poly1305.key()
        let sealed = try service.sealDEK(dek)
        MockURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let ok = { (data: Data) in
                (HTTPURLResponse(url: request.url!, statusCode: 200,
                                 httpVersion: nil, headerFields: nil)!, data)
            }
            if path.hasSuffix("/info") {
                return ok(Data("""
                {"id":"d1","name":"Kickoff.pptx","sizeBytes":0,"folderId":null,
                 "mimeType":"\(SlideItem.slideMIME)","updatedAt":"2026-08-10T12:00:00",
                 "yourRole":"owner","contentVersion":1}
                """.utf8))
            }
            if path.hasSuffix("/key") {
                return ok(Data("{\"encrypted_file_key\":\"\(sealed.sealed)\",\"key_version\":1}".utf8))
            }
            return content(request)
        }
        return dek
    }

    private func status(_ code: Int, _ body: String, for request: URLRequest) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!,
         Data(body.utf8))
    }

    func testADeckWithNoContentYetOpensAsTheDefaultDeckAndAsksToBeWritten() async throws {
        // A `.pptx` has no body until its first save, and the download endpoint says so with a 409
        // rather than with zero bytes. The web's `driveReadBytes` reads that as empty; so does this.
        try stubLoad { self.status(409, #"{"error":{"code":"NO_CONTENT","message":"File has no uploaded content"}}"#,
                                   for: $0) }

        let loaded = try await service.loadDeck(for: "d1")

        XCTAssertEqual(loaded.file.slides.count, 1)
        XCTAssertEqual(loaded.file.slides.first?.elements.compactMap(\.text?.content),
                       ["Click to add title", "Click to add subtitle"])
        XCTAssertTrue(loaded.needsInitialEncryption)
    }

    func testABlobMissingFromStorageIsAnErrorNotABlankDeck() async throws {
        // The row outlived its content. Opening it blank would let the next save paper over a
        // fault an operator has to look at.
        try stubLoad { self.status(409, #"{"error":{"code":"CONTENT_MISSING","message":"missing"}}"#,
                                   for: $0) }

        do {
            _ = try await service.loadDeck(for: "d1")
            XCTFail("expected the load to fail")
        } catch SlideContentError.serverError(let code) {
            XCTAssertEqual(code, 409)
        }
    }

    func testAPlaintextPackageIsReadAsItIsAndNotRewrittenOnOpen() async throws {
        let package = try Fixture.packagedDeck()
        try stubLoad { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
             package)
        }

        let loaded = try await service.loadDeck(for: "d1")

        XCTAssertEqual(loaded.file.slides.first?.elements.count, 2)
        // A deck from PowerPoint is read lossily; saving it before the user changes anything would
        // make opening a file the thing that degrades it.
        XCTAssertFalse(loaded.needsInitialEncryption)
    }

    // MARK: - Save

    func testWhatASaveUploadsIsAnEncryptedPptx() async throws {
        MockURLProtocol.respond(json: """
        {"id":"d1","name":"Kickoff.pptx","folderId":null,"sizeBytes":99,
         "mimeType":"\(SlideItem.slideMIME)","updatedAt":"2026-08-10T12:05:00","contentVersion":8}
        """)
        let dek = Sodium().secretStream.xchacha20poly1305.key()
        let deck = Fixture.deckContent(slides: [Fixture.slide(notes: "Speak slowly")])

        _ = try await service.save(deck, to: "d1", dek: dek)

        let request = try XCTUnwrap(MockURLProtocol.requests.first)
        let boundary = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type")?
            .components(separatedBy: "boundary=").last)
        let body = MockURLProtocol.bodies[0]
        let headerEnd = try XCTUnwrap(body.range(of: Data("\r\n\r\n".utf8)))
        let trailing = body[headerEnd.upperBound...]
        let end = try XCTUnwrap(trailing.range(of: Data("\r\n--\(boundary)".utf8)))
        let plaintext = try service.decrypt(data: Data(trailing[..<end.lowerBound]), dek: dek)

        XCTAssertTrue(PptxCodec.isPackage(plaintext))
        XCTAssertEqual(try PptxCodec.decode(plaintext), deck)
    }

    func testSaveSendsAMultipartBodyAndGuardsTheVersion() async throws {
        MockURLProtocol.respond(json: """
        {"id":"d1","name":"Kickoff","folderId":null,"sizeBytes":99,
         "mimeType":"\(SlideItem.slideMIME)","updatedAt":"2026-08-10T12:05:00","contentVersion":8}
        """)
        let dek = Sodium().secretStream.xchacha20poly1305.key()

        let result = try await service.save(Fixture.deckContent(), to: "d1", dek: dek,
                                            expectedContentVersion: 7, title: "Renamed")

        XCTAssertEqual(result.contentVersion, 8)
        XCTAssertEqual(result.sizeBytes, 99)

        let request = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.query, "expectedContentVersion=7")
        XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?
            .hasPrefix("multipart/form-data") ?? false)
        // The rename rides along in the same request rather than needing a second one.
        let body = String(decoding: MockURLProtocol.bodies[0], as: UTF8.self)
        XCTAssertTrue(body.contains("Renamed"))
        XCTAssertTrue(body.contains("presentation.pptx"))
    }

    func testAVersionConflictIsReportedWithTheServersVersion() async throws {
        MockURLProtocol.respond(json: """
        {"error":{"code":"CONTENT_VERSION_CONFLICT","message":"expected 4, found 11"}}
        """, statusCode: 409)

        do {
            _ = try await service.save(Fixture.deckContent(), to: "d1",
                                       dek: Sodium().secretStream.xchacha20poly1305.key(),
                                       expectedContentVersion: 4)
            XCTFail("expected a conflict")
        } catch SlideContentError.contentVersionConflict(let current) {
            XCTAssertEqual(current, 11)
        }
    }

    func testAnUnrelated409IsNotReportedAsAStaleEdit() async throws {
        MockURLProtocol.respond(json: """
        {"error":{"code":"FILE_IN_TRASH","message":"cannot write to a trashed file"}}
        """, statusCode: 409)

        do {
            _ = try await service.save(Fixture.deckContent(), to: "d1",
                                       dek: Sodium().secretStream.xchacha20poly1305.key())
            XCTFail("expected an error")
        } catch SlideContentError.serverError(let status) {
            XCTAssertEqual(status, 409)
        }
    }
}
