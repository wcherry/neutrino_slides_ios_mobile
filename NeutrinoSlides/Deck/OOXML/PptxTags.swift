import Foundation
import ImageIO
import NeutrinoOOXML

// MARK: - Tags

/// What a deck holds that PowerPoint has no form for, carried where PowerPoint keeps it: in **tags**,
/// its own place for what an add-in knows about a shape, a slide or a presentation.
///
/// This is one format with the web app: `web/apps/web/src/lib/ooxml/pptx/mapping.ts` describes it, and
/// `write.ts` and `read.ts` beside that are the same mapping as ``PptxWriter`` and ``PptxReader``.
/// Change them together.
enum PptxTag {

    static let name = "NEUTRINO"

    typealias Values = [String: JSONValue]

    static func json(_ values: Values) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(values)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    static func values(_ json: String) -> Values? {
        try? JSONDecoder().decode(Values.self, from: Data(json.utf8))
    }

    static func values(of value: some Encodable) -> Values {
        (try? JSONDecoder().decode(Values.self, from: JSONEncoder().encode(value))) ?? [:]
    }

    static func decode<T: Decodable>(_ type: T.Type, _ values: Values) -> T? {
        try? JSONDecoder().decode(type, from: JSONEncoder().encode(values))
    }

    /// `now` is what the file says. Where that is what writing `then` says (`written`), it is still
    /// `then`: a font list, a colour by name, a position to the last decimal. Anywhere else someone
    /// changed it, and the change wins.
    static func remembered(_ now: Values, then: Values, written: Values) -> Values {
        var out = now
        for key in Set(now.keys).union(then.keys).union(written.keys) {
            if key == "style", let a = now[key]?.objectValue, let b = then[key]?.objectValue,
               let c = written[key]?.objectValue {
                out[key] = .object(remembered(a, then: b, written: c))
            } else if now[key] == written[key] {
                out[key] = then[key]
            }
        }
        return out
    }
}

// MARK: - PptxPicture

/// A picture's bytes, and what they are.
struct PptxPicture: Hashable {
    let data: Data
    let fileExtension: String
    /// In pixels; 0 when the format does not say.
    let width: Double
    let height: Double

    static let mimeTypes = [
        "png": "image/png", "jpeg": "image/jpeg", "jpg": "image/jpeg", "gif": "image/gif", "bmp": "image/bmp",
        "webp": "image/webp", "svg": "image/svg+xml", "tiff": "image/tiff", "tif": "image/tiff",
        "emf": "image/x-emf", "wmf": "image/x-wmf",
    ]

    init(data: Data, fileExtension: String) {
        self.data = data
        self.fileExtension = fileExtension == "jpg" ? "jpeg" : fileExtension
        let properties = CGImageSourceCreateWithData(data as CFData, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
    }

    /// The picture in a `data:` URL, or nil for anything else.
    init?(dataURL source: String) {
        guard source.hasPrefix("data:"), let comma = source.firstIndex(of: ",") else { return nil }
        let parts = source.dropFirst(5).prefix { $0 != "," }.split(separator: ";").map { $0.lowercased() }
        guard let mime = parts.first, parts.contains("base64"),
              let ext = mime == "image/jpg" ? "jpeg" : Self.mimeTypes.keys.sorted().first(where: { Self.mimeTypes[$0] == mime }),
              let data = Data(base64Encoded: String(source[source.index(after: comma)...]),
                              options: .ignoreUnknownCharacters) else { return nil }
        self.init(data: data, fileExtension: ext)
    }

    var mimeType: String { Self.mimeTypes[fileExtension] ?? "image/png" }
    var dataURL: String { "data:\(mimeType);base64,\(data.base64EncodedString())" }

    /// FNV-1a: whether a picture in the package is still the one that was put there.
    var hash: String {
        let hash = data.reduce(UInt32(0x811c_9dc5)) { ($0 ^ UInt32($1)) &* 0x0100_0193 }
        return "\(String(hash, radix: 16))-\(data.count)"
    }

    /// A transparent pixel, for a picture this app does not have: its tag still says which one it is.
    static let missing = PptxPicture(dataURL: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ"
        + "AAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!
}

// MARK: - DeckPictures

/// The pictures of a deck that this app cannot fetch, as they were in the file it was opened from.
///
/// A picture is usually a reference to an encrypted Drive file. The web app puts its bytes in the
/// `.pptx`, and a save made here has to put them back, or PowerPoint would show an empty box.
///
/// They are not part of what the deck *is*, so two decks are equal whichever pictures came with them.
struct DeckPictures: Hashable {
    var bySource: [String: PptxPicture] = [:]

    static func == (lhs: DeckPictures, rhs: DeckPictures) -> Bool { true }
    func hash(into hasher: inout Hasher) {}

    subscript(source: String) -> PptxPicture {
        PptxPicture(dataURL: source) ?? bySource[source] ?? .missing
    }
}
