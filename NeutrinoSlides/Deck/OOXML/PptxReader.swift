import Foundation
import NeutrinoOOXML

// MARK: - PptxReader

/// A `.pptx` as a deck: one Neutrino wrote, one PowerPoint has saved since, or one that was never here.
///
/// The same mapping as `web/apps/web/src/lib/ooxml/pptx/read.ts`, so a deck opens alike on both. What the
/// slides say is read first, from the PresentationML alone. Then, for something that carries one of our
/// tags (``PptxTag``), each value the tag remembers is used where the slides still say what writing it
/// says. That is worked out by writing the remembered element again and reading that, so there is no
/// second list of what survives and what does not.
///
/// Lossy for a deck from elsewhere, by design: one text style for each box, no tables, charts or SmartArt,
/// nothing a layout or a master draws besides the background.
enum PptxReader {

    /// Reads `zip` as a deck. Never throws: a package with no readable slides opens as
    /// ``SlideDeck/empty``, matching the web's `makeDefaultPresentation()` fallback.
    static func read(_ zip: ZipArchive) -> SlideDeck {
        let package = PptxPackage(zip)
        return package.deck() ?? .empty
    }

    /// Reads bytes as a deck, or returns nil when they are not a package.
    static func read(_ data: Data) -> SlideDeck? {
        guard let zip = try? ZipArchive(data: data) else { return nil }
        return read(zip)
    }

    /// The pictures in `zip` that its deck only refers to, for a deck that was read from its model.
    static func pictures(in zip: ZipArchive) -> DeckPictures {
        guard zip.names.contains(where: { $0.hasPrefix("ppt/tags/") }) else { return DeckPictures() }
        return PptxPackage(zip).deck()?.pictures ?? DeckPictures()
    }
}

// MARK: - Colours

/// The theme's colours by slot (`dk1`) and by the role a slide asks for (`tx1`).
private struct ThemeColors {

    var bySlot: [String: String] = [:]

    init() {}

    /// The master says which of the theme's colours has each role.
    init(theme: XMLElement?, colorMap: XMLElement?) {
        for slot in theme?.descendant("clrScheme")?.children ?? [] {
            let color = slot.children.first
            bySlot[slot.localName] = (color?.attribute(color?.localName == "sysClr" ? "lastClr" : "val") ?? "000000")
                .lowercased()
        }
        let slots = bySlot
        for (role, usual) in ["bg1": "lt1", "tx1": "dk1", "bg2": "lt2", "tx2": "dk2"] {
            bySlot[role] = slots[colorMap?.attribute(role) ?? usual] ?? bySlot[role]
        }
    }

    /// The colour directly inside a fill, a gradient stop or a style reference, as CSS.
    func css(_ container: XMLElement?) -> String? {
        for child in container?.children ?? [] {
            let value = child.attribute("val") ?? ""
            let base: String
            switch child.localName {
            case "srgbClr":   base = value
            case "schemeClr": base = bySlot[value] ?? "000000"
            case "sysClr":    base = child.attribute("lastClr") ?? "000000"
            case "prstClr":   base = Self.presetColors[value.lowercased()] ?? "000000"
            default:          continue
            }
            let hex = Self.applyModifiers(base, child)
            let alpha = clamp((child.element("alpha")?.number("val") ?? 100_000) / 100_000, 0, 1)
            guard alpha < 1, let rgb = UInt32(hex, radix: 16) else { return "#" + hex }
            return "rgba(\((rgb >> 16) & 255), \((rgb >> 8) & 255), \(rgb & 255), \(plain(alpha, places: 3)))"
        }
        return nil
    }

    func gradientCSS(_ gradient: XMLElement) -> String {
        let stops = (gradient.element("gsLst")?.elements("gs") ?? [])
            .map { (color: css($0) ?? "#000000", at: ($0.number("pos") ?? 0) / 1000) }
        guard stops.count >= 2 else { return stops.first?.color ?? "linear-gradient(90deg, #cccccc, #ffffff)" }
        let list = stops.sorted { $0.at < $1.at }.map { "\($0.color) \(plain($0.at, places: 2))%" }.joined(separator: ", ")
        let degrees = ((gradient.element("lin")?.number("ang") ?? 0) / 60_000 + 90).truncatingRemainder(dividingBy: 360)
        return "linear-gradient(\(Int(degrees.rounded()))deg, \(list))"
    }

    /// `lumMod`, `lumOff`, `shade` and `tint`, in HSL, exactly as the web applies them.
    static func applyModifiers(_ hex: String, _ element: XMLElement) -> String {
        let padded = String(repeating: "0", count: max(0, 6 - hex.count)) + hex
        guard ["lumMod", "lumOff", "shade", "tint"].contains(where: { element.element($0) != nil }) else {
            return padded.lowercased()
        }
        guard let value = UInt32(padded.prefix(6), radix: 16) else { return "000000" }
        let r = Double((value >> 16) & 0xff) / 255
        let g = Double((value >> 8) & 0xff) / 255
        let b = Double(value & 0xff) / 255
        var (h, s, l) = rgbToHSL(r, g, b)
        func percent(_ name: String) -> Double? {
            element.element(name).map { Double($0.attribute("val") ?? "100000").map { $0 / 100_000 } ?? 1 }
        }
        if let mod = percent("lumMod") { l *= mod }
        if let off = percent("lumOff") { l += off }
        if let shade = percent("shade") { l *= shade }
        if let tint = percent("tint") { l += (1 - l) * (1 - tint) }
        let (nr, ng, nb) = hslToRGB(h, s, clamp(l, 0, 1))
        return [nr, ng, nb].map { String(format: "%02x", Int(clamp($0, 0, 255))) }.joined()
    }

    private static func rgbToHSL(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let maximum = max(r, g, b), minimum = min(r, g, b)
        let l = (maximum + minimum) / 2
        guard maximum != minimum else { return (0, 0, l) }
        let d = maximum - minimum
        let s = l > 0.5 ? d / (2 - maximum - minimum) : d / (maximum + minimum)
        var h: Double
        switch maximum {
        case r:  h = (g - b) / d + (g < b ? 6 : 0)
        case g:  h = (b - r) / d + 2
        default: h = (r - g) / d + 4
        }
        h /= 6
        return (h, s, l)
    }

    private static func hslToRGB(_ h: Double, _ s: Double, _ l: Double) -> (Double, Double, Double) {
        guard s != 0 else { let v = (l * 255).rounded(); return (v, v, v) }
        func channel(_ p: Double, _ q: Double, _ t: Double) -> Double {
            var t = t
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6 { return p + (q - p) * 6 * t }
            if t < 1.0 / 2 { return q }
            if t < 2.0 / 3 { return p + (q - p) * (2.0 / 3 - t) * 6 }
            return p
        }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        return ((channel(p, q, h + 1.0 / 3) * 255).rounded(),
                (channel(p, q, h) * 255).rounded(),
                (channel(p, q, h - 1.0 / 3) * 255).rounded())
    }

    private static let presetColors: [String: String] = [
        "white": "ffffff", "black": "000000", "red": "ff0000", "green": "008000",
        "blue": "0000ff", "yellow": "ffff00", "cyan": "00ffff", "magenta": "ff00ff",
        "orange": "ffa500", "purple": "800080", "gray": "808080", "grey": "808080",
        "darkgray": "a9a9a9", "lightgray": "d3d3d3", "brown": "a52a2a", "pink": "ffc0cb",
        "navy": "000080", "teal": "008080", "steelblue": "4682b4",
    ]
}

// MARK: - SlideSource

/// What reading a slide's elements needs of the file around them.
private struct SlideSource {

    var colors = ThemeColors()
    var font = ""
    var width = Double(PptxWriter.slideWidth)
    var height = Double(PptxWriter.slideHeight)
    var layout: XMLElement?
    var master: XMLElement?
    /// A relationship id on the slide → that picture.
    var picture: (String) -> PptxPicture? = { _ in nil }

    // MARK: Geometry

    /// Where a shape is, in percent of the slide.
    func box(_ xfrm: XMLElement?, _ transform: GroupTransform) -> SlideFrame? {
        guard let raw = xfrm.flatMap(transform.apply) else { return nil }
        return SlideFrame(x: raw.x / width * 100, y: raw.y / height * 100,
                          w: raw.cx / width * 100, h: raw.cy / height * 100)
    }

    // MARK: Elements

    /// An element as the slide has it; what it is called is settled later. `kind` is what our tag says it
    /// is: a text box is one even while it is empty.
    func element(_ node: XMLElement, _ transform: GroupTransform, kind: String? = nil) -> SlideElement? {
        switch node.localName {
        case "sp":    return shape(node, transform, kind: kind)
        case "pic":   return picture(node, transform)
        case "cxnSp": return connector(node.element("spPr"), transform)
        default:      return nil
        }
    }

    private func line(_ spPr: XMLElement?) -> (stroke: String?, width: Double, dash: String?) {
        let ln = spPr?.element("ln")
        let stroke = ln?.element("noFill") == nil ? colors.css(ln?.element("solidFill")) : nil
        let width = ln?.number("w").map { rounded($0 / 12_700, places: 2) } ?? 1
        let dash = ln?.element("prstDash")?.attribute("val")
        let pattern = dash.flatMap { $0 == "solid" ? nil : $0.lowercased().contains("dot") ? "2 4" : "8 4" }
        return (stroke, width, pattern)
    }

    private func connector(_ spPr: XMLElement?, _ transform: GroupTransform) -> SlideElement? {
        guard let xfrm = spPr?.element("xfrm"), let box = box(xfrm, transform), box.w != 0 || box.h != 0 else { return nil }
        let flipH = isOn(xfrm.attribute("flipH")), flipV = isOn(xfrm.attribute("flipV"))
        let (stroke, width, dash) = line(spPr)
        func end(_ tag: String) -> String {
            switch spPr?.element("ln")?.element(tag)?.attribute("type") ?? "none" {
            case "none":                return "none"
            case "triangle", "stealth": return "triangle"
            default:                    return "arrow"
            }
        }
        return .line(LineElement(id: "", x1: flipH ? box.x + box.w : box.x, y1: flipV ? box.y + box.h : box.y,
                                 x2: flipH ? box.x : box.x + box.w, y2: flipV ? box.y : box.y + box.h,
                                 stroke: stroke ?? "#000000", strokeWidth: width, strokeDash: dash,
                                 startArrow: end("headEnd"), endArrow: end("tailEnd")))
    }

    private func shape(_ sp: XMLElement, _ transform: GroupTransform, kind: String?) -> SlideElement? {
        let spPr = sp.element("spPr")
        let placeholder = sp.placeholder
        if ["sldNum", "dt", "ftr", "hdr"].contains(placeholder?.attribute("type") ?? "") { return nil }
        let preset = spPr?.element("prstGeom")?.attribute("prst") ?? "rect"
        if preset == "line" { return connector(spPr, transform) }
        let own = spPr?.element("xfrm")
        // A placeholder says where it is only when that is not where its layout has it.
        let place = own ?? [layout, master].lazy
            .compactMap { samePlaceholder(in: $0, as: placeholder)?.element("spPr")?.element("xfrm") }.first
        guard let frame = box(place, own == nil ? .identity : transform), frame.w > 0, frame.h > 0 else { return nil }

        let content = sp.element("txBody").content
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == "text" || (kind == nil && !trimmed.isEmpty) {
            return .text(TextElement(id: "", frame: frame, content: kind == nil ? trimmed : content, style: textStyle(sp)))
        }
        if placeholder != nil { return nil }

        var fill = spPr?.element("gradFill").map(colors.gradientCSS) ?? colors.css(spPr?.element("solidFill"))
        // No fill of its own: the style's, which is how a shape drawn from PowerPoint's gallery gets one.
        if fill == nil, spPr?.element("noFill") == nil { fill = colors.css(sp.element("style")?.element("fillRef")) }
        let (stroke, width, dash) = line(spPr)
        if kind == nil, fill == nil, stroke == nil { return nil }
        let isMirrored = preset == "chevron" && isOn(own?.attribute("flipH"))
        return .shape(ShapeElement(id: "", shape: isMirrored ? "chevron-l" : Self.shapeKeys[preset] ?? "rect", frame: frame,
                                   fill: fill ?? "transparent", stroke: stroke ?? "transparent",
                                   strokeWidth: stroke == nil ? 0 : width, strokeDash: dash))
    }

    /// A shape with words in it, as the two elements it takes here: the shape, and its words on top at the
    /// height PowerPoint shows them. Nil for one that is only a shape, or only a box of text.
    func labelledShape(_ sp: XMLElement, _ transform: GroupTransform) -> (SlideElement, SlideElement)? {
        guard sp.localName == "sp", sp.placeholder == nil,
              sp.element("nvSpPr")?.element("cNvSpPr")?.attribute("txBox") != "1",
              case .shape(let shape)? = self.shape(sp, transform, kind: "shape"),
              case .text(var words)? = self.shape(sp, transform, kind: nil),
              shape.fill != "transparent" || shape.stroke != "transparent" else { return nil }
        words.style.backgroundColor = nil
        let lines = Double(words.content.components(separatedBy: "\n").count)
        let points = lines * words.style.fontSize * (words.style.lineHeight ?? PptxWriter.naturalLine) * 0.75
        let h = min(shape.frame.h, points * 12_700 / height * 100)
        switch sp.element("txBody")?.element("bodyPr")?.attribute("anchor") {
        case "ctr": words.frame.y += (shape.frame.h - h) / 2
        case "b":   words.frame.y += shape.frame.h - h
        default:    break
        }
        words.frame.h = h
        return (.shape(shape), .text(words))
    }

    private func picture(_ pic: XMLElement, _ transform: GroupTransform) -> SlideElement? {
        let blip = pic.element("blipFill")?.element("blip")
        guard let picture = picture(blip.relationshipID()), let frame = box(pic.element("spPr")?.element("xfrm"), transform),
              frame.w > 0, frame.h > 0 else { return nil }
        func amount(_ name: String) -> Double { rounded((blip?.element("lum")?.number(name) ?? 0) / 1000, places: 2) }
        return .image(ImageElement(id: "", frame: frame, src: picture.dataURL,
                                   opacity: rounded((blip?.element("alphaModFix")?.number("amt") ?? 100_000) / 100_000, places: 3),
                                   brightness: amount("bright"), contrast: amount("contrast"), objectFit: "cover"))
    }

    // MARK: Text

    private func samePlaceholder(in tree: XMLElement?, as wanted: XMLElement?) -> XMLElement? {
        guard let tree, let wanted else { return nil }
        func kind(_ ph: XMLElement?) -> String {
            switch ph?.attribute("type") ?? "body" {
            case "ctrTitle":        return "title"
            case "subTitle", "obj": return "body"
            case let type:          return type
            }
        }
        let shapes = tree.descendants("sp").filter { $0.placeholder != nil && kind($0.placeholder) == kind(wanted) }
        let index = wanted.attribute("idx")
        return shapes.first { index != nil && $0.placeholder?.attribute("idx") == index } ?? shapes.first
    }

    private func textStyle(_ sp: XMLElement) -> TextStyle {
        let body = sp.element("txBody")
        let ph = sp.placeholder
        let paragraphs = body?.elements("p") ?? []
        let first = paragraphs.first { $0.element("r") != nil } ?? paragraphs.first
        let pPr = first?.element("pPr")
        let level = "lvl\(Int(pPr?.number("lvl") ?? 0) + 1)pPr"
        let role = ph == nil ? "otherStyle"
            : (ph?.attribute("type") ?? "").lowercased().contains("title") ? "titleStyle" : "bodyStyle"
        let inherited = [
            body?.element("lstStyle")?.element(level),
            samePlaceholder(in: layout, as: ph)?.element("txBody")?.element("lstStyle")?.element(level),
            samePlaceholder(in: master, as: ph)?.element("txBody")?.element("lstStyle")?.element(level),
            master?.element("txStyles")?.element(role)?.element(level),
        ].compactMap { $0 }
        // Nearest first: the run, then its paragraph, then what the placeholder inherits.
        let runs = ([first?.element("r")?.element("rPr") ?? first?.element("endParaRPr"), pPr?.element("defRPr")]
            + inherited.map { $0.element("defRPr") }).compactMap { $0 }
        let paras = [pPr].compactMap { $0 } + inherited
        func attribute(_ name: String) -> String? { runs.lazy.compactMap { $0.attribute(name) }.first }

        let shrunk = (body?.element("bodyPr")?.element("normAutofit")?.number("fontScale") ?? 100_000) / 100_000
        let size = (attribute("sz").flatMap(Double.init) ?? 1800) * shrunk
        let face = runs.lazy.compactMap { $0.element("latin")?.attribute("typeface") }.first { !$0.isEmpty && !$0.hasPrefix("+") }
        let bullet = paras.lazy.compactMap { $0.children.first { ["buNone", "buChar", "buAutoNum"].contains($0.localName) } }
            .first?.localName
        let lineHeight = paras.lazy.compactMap { $0.element("lnSpc")?.element("spcPct")?.number("val") }.first
        let shadow = runs.lazy.compactMap { $0.element("effectLst")?.element("outerShdw") }.first
        func space(_ tag: String, _ among: ArraySlice<XMLElement>) -> Double? {
            let most = among.map { paragraph -> Double in
                let el = paragraph.element("pPr")?.element(tag)
                return el?.element("spcPts")?.number("val") ?? (el?.element("spcPct")?.number("val") ?? 0) / 100_000 * size
            }.max() ?? 0
            return most > 0 ? rounded(most / 75, places: 2) : nil
        }

        return TextStyle(
            fontSize: clamp(rounded(size / 75, places: 2), 1, 1000),
            bold: isOn(attribute("b")), italic: isOn(attribute("i")), underline: (attribute("u") ?? "none") != "none",
            color: runs.lazy.compactMap { colors.css($0.element("solidFill")) }.first
                ?? colors.bySlot["tx1"].map { "#" + $0 } ?? "#1f2937",
            align: ["ctr": "center", "r": "right", "just": "justify", "dist": "justify"][
                paras.lazy.compactMap { $0.attribute("algn") }.first ?? ""] ?? "left",
            fontFamily: face ?? font,
            strikethrough: (attribute("strike") ?? "noStrike") != "noStrike",
            backgroundColor: colors.css(sp.element("spPr")?.element("solidFill")),
            lineHeight: lineHeight.map { rounded($0 / 100_000 * PptxWriter.naturalLine, places: 2) },
            spaceBefore: space("spcBef", paragraphs.dropFirst()), spaceAfter: space("spcAft", paragraphs.dropLast()),
            listType: bullet == "buChar" ? "bullet" : bullet == "buAutoNum" ? "numbered" : nil,
            shadow: shadow == nil ? nil : true, shadowColor: colors.css(shadow))
    }

    // MARK: Background

    func background(_ part: XMLElement?) -> SlideBackground? {
        let bg = part?.element("cSld")?.element("bg")
        let properties = bg?.element("bgPr")
        if let gradient = properties?.element("gradFill") { return .gradient(colors.gradientCSS(gradient)) }
        if let blip = properties?.element("blipFill")?.element("blip"), let picture = picture(Optional(blip).relationshipID()) {
            return .image(picture.dataURL)
        }
        return colors.css(properties?.element("solidFill") ?? bg?.element("bgRef")).map(SlideBackground.color)
    }

    // MARK: Tables

    /// The inverse of ``PptxWriter/presetGeometry``, and the nearest thing there is to a few others.
    static let shapeKeys: [String: String] = [
        "rect": "rect", "roundRect": "rounded-rect", "ellipse": "circle",
        "triangle": "triangle", "rtTriangle": "right-triangle",
        "parallelogram": "parallelogram", "trapezoid": "trapezoid", "diamond": "diamond",
        "pentagon": "pentagon", "hexagon": "hexagon", "octagon": "octagon",
        "cross": "cross", "plus": "cross", "heart": "heart",
        "star4": "star4", "star5": "star5", "star6": "star6",
        "star7": "star5", "star8": "star5", "star10": "star5", "star12": "star5", "star16": "star5",
        "rightArrow": "arrow-right", "leftArrow": "arrow-left",
        "upArrow": "arrow-up", "downArrow": "arrow-down",
        "leftRightArrow": "arrow-lr", "upDownArrow": "arrow-ud",
        "chevron": "chevron-r", "leftChevron": "chevron-l",
        "homePlate": "arrow-pentagon", "notchedRightArrow": "arrow-notched",
        "quadArrow": "arrow-quad",
        "wedgeRectCallout": "callout-rect", "wedgeRoundRectCallout": "callout-rounded",
        "wedgeEllipseCallout": "callout-oval", "cloudCallout": "callout-cloud",
    ]
}

// MARK: - With what the tags remember

extension SlideSource {

    /// What our own writer refers to: nothing but literal colours, and one picture.
    private static let plain = SlideSource(picture: { _ in .missing })

    private static func written(_ xml: String) -> XMLElement? {
        XMLElement.parse("<x \(PptxWriter.namespaces)>\(xml)</x>")
    }

    private static let placeKeys: Set<String> = ["x", "y", "w", "h", "x1", "y1", "x2", "y2"]

    /// Compared at the precision an EMU has, on a slide of any size.
    private static func settled(_ values: PptxTag.Values) -> PptxTag.Values {
        values.reduce(into: [:]) { out, entry in
            let place = placeKeys.contains(entry.key) ? entry.value.numberValue : nil
            out[entry.key] = place.map { .number(rounded($0, places: 3)) } ?? entry.value
        }
    }

    /// The element a tagged shape is now. `pictures` gathers those the deck only refers to.
    func tagged(_ node: XMLElement, _ tag: PptxTag.Values, _ transform: GroupTransform,
                pictures: inout DeckPictures) -> SlideElement? {
        var then = tag
        let hash = then.removeValue(forKey: "picture")?.stringValue
        then["id"] = .string("")
        let kind = then["type"]?.stringValue ?? ""

        guard ["text", "shape", "line", "image"].contains(kind) else {
            // It stands for something PowerPoint can only move and size.
            let place = node.localName == "graphicFrame" ? node.element("xfrm") : node.element("spPr")?.element("xfrm")
            guard let box = box(place, transform), let remembered = PptxTag.decode(SlideElement.self, then)?.frame else { return nil }
            func values(_ frame: SlideFrame) -> PptxTag.Values {
                ["x": .number(frame.x), "y": .number(frame.y), "w": .number(frame.w), "h": .number(frame.h)]
            }
            func exact(_ percent: Double, _ extent: Int) -> Double {
                Double(PptxWriter.emu(percent, of: extent)) / Double(extent) * 100
            }
            let written = SlideFrame(x: exact(remembered.x, PptxWriter.slideWidth), y: exact(remembered.y, PptxWriter.slideHeight),
                                     w: exact(remembered.w, PptxWriter.slideWidth), h: exact(remembered.h, PptxWriter.slideHeight))
            let now = PptxTag.remembered(Self.settled(values(box)), then: values(remembered), written: Self.settled(values(written)))
            return PptxTag.decode(SlideElement.self, then.merging(now) { $1 })
        }

        guard let parsed = element(node, transform, kind: kind), parsed.kind == kind else { return nil }
        var now = PptxTag.values(of: parsed)
        var source: JSONValue?
        if kind == "image" {
            let picture = picture((node.element("blipFill")?.element("blip")).relationshipID())
            let isMissing = picture?.hash == PptxPicture.missing.hash
            // Another picture has been put in its place, or a smaller copy of it.
            let isSame = isMissing || (picture != nil && picture?.hash == hash)
            source = isSame ? then["src"] ?? now["src"] : now["src"]
            if let url = source?.stringValue, let picture, isSame, !isMissing, !url.hasPrefix("data:") {
                pictures.bySource[url] = picture
            }
            then["src"] = .string("")
            now["src"] = .string("")
        } else if kind == "text" {
            then["content"] = now["content"]
        }

        var written = now
        if let element = PptxTag.decode(SlideElement.self, then),
           let node = Self.written(PptxWriter.elementXML(element, SlideParts(package: nil)))?.children.first,
           let again = Self.plain.element(node, .identity, kind: kind) {
            written = PptxTag.values(of: again)
            if kind == "image" { written["src"] = .string("") }
        }
        var out = PptxTag.remembered(Self.settled(now), then: then, written: Self.settled(written))
        if let source { out["src"] = source }
        return PptxTag.decode(SlideElement.self, out)
    }

    /// The background a slide has now, by the same rule.
    func background(_ now: SlideBackground, tag: PptxTag.Values, picture: PptxPicture?,
                    pictures: inout DeckPictures) -> SlideBackground {
        guard var values = tag["background"]?.objectValue else { return now }
        if values["type"]?.stringValue == "image" {
            let isMissing = picture?.hash == PptxPicture.missing.hash
            guard now.isImage, let picture, isMissing || picture.hash == tag["picture"]?.stringValue else { return now }
            if values["value"] == nil { values["value"] = .string(now.value) }
            let then = PptxTag.decode(SlideBackground.self, values) ?? now
            if !isMissing, !then.value.hasPrefix("data:") { pictures.bySource[then.value] = picture }
            return then
        }
        guard let then = PptxTag.decode(SlideBackground.self, values),
              let xml = Self.written("<p:cSld>\(PptxWriter.background(then, SlideParts(package: nil)))</p:cSld>"),
              Self.plain.background(xml) == now else { return now }
        return then
    }
}

// MARK: - PptxPackage

/// The parts of a package and how they refer to each other.
private final class PptxPackage {

    private let zip: ZipArchive
    private var documents: [String: XMLElement] = [:]
    private var relationships: [String: [String: (type: String, target: String)]] = [:]
    private var pictures: [String: PptxPicture] = [:]
    private var themes: [String: (colors: ThemeColors, font: String, name: String)] = [:]

    init(_ zip: ZipArchive) { self.zip = zip }

    // MARK: Parts

    private func document(_ path: String?) -> XMLElement? {
        guard let path else { return nil }
        if let cached = documents[path] { return cached }
        let root = zip.data(for: path).flatMap { XMLElement.parse($0) }
        documents[path] = root
        return root
    }

    /// `path`'s relationships: id → what it is and where it leads.
    private func rels(_ path: String) -> [String: (type: String, target: String)] {
        if let cached = relationships[path] { return cached }
        var out: [String: (type: String, target: String)] = [:]
        let directory = path.split(separator: "/").dropLast().joined(separator: "/")
        for rel in document(OOXMLPackage.relsPart(for: path))?.elements("Relationship") ?? [] {
            guard let id = rel.attribute("Id"), let target = rel.attribute("Target"),
                  rel.attribute("TargetMode") != "External" else { continue }
            let type = rel.attribute("Type")?.split(separator: "/").last.map(String.init) ?? ""
            out[id] = (type, OOXMLPackage.resolve(target: target, from: directory))
        }
        relationships[path] = out
        return out
    }

    private func related(_ path: String?, _ type: String) -> String? {
        path.flatMap { path in rels(path).sorted { $0.key < $1.key }.first { $0.value.type == type }?.value.target }
    }

    private func picture(_ id: String, on path: String?) -> PptxPicture? {
        guard let target = path.flatMap({ rels($0)[id]?.target }) else { return nil }
        if let cached = pictures[target] { return cached }
        let ext = target.split(separator: ".").last.map { $0.lowercased() } ?? "png"
        let picture = zip.data(for: target).map { PptxPicture(data: $0, fileExtension: ext) }
        pictures[target] = picture
        return picture
    }

    /// What we wrote on the tag that `holder`'s `custDataLst` names, if it is one of ours.
    private func tag(_ holder: XMLElement?, on path: String) -> PptxTag.Values? {
        for reference in holder?.element("custDataLst")?.elements("tags") ?? [] {
            let list = document(rels(path)[Optional(reference).relationshipID("id")]?.target)
            let ours = list?.elements("tag").first { $0.attribute("name") == PptxTag.name }
            if let values = ours?.attribute("val").flatMap(PptxTag.values) { return values }
        }
        return nil
    }

    /// The slide parts in presentation order, or by number when nothing says what the order is.
    private func slidePaths() -> [String] {
        let path = "ppt/presentation.xml"
        let ordered = (document(path)?.element("sldIdLst")?.elements("sldId") ?? [])
            .compactMap { rels(path)[Optional($0).relationshipID("id")]?.target }
            .filter { zip.contains($0) }
        if !ordered.isEmpty { return ordered }
        func number(_ path: String) -> Int { Int(path.dropFirst("ppt/slides/slide".count).dropLast(".xml".count)) ?? 0 }
        return zip.names
            .filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
            .sorted { number($0) < number($1) }
    }

    private func theme(of master: String?) -> (colors: ThemeColors, font: String, name: String) {
        if let cached = themes[master ?? ""] { return cached }
        let path = related(master, "theme")
            ?? zip.names.sorted().first { $0.hasPrefix("ppt/theme/theme") && $0.hasSuffix(".xml") }
        let theme = Self.theme(document(path), colorMap: document(master)?.element("clrMap"))
        themes[master ?? ""] = theme
        return theme
    }

    private static func theme(_ root: XMLElement?, colorMap: XMLElement?)
        -> (colors: ThemeColors, font: String, name: String) {
        let face = root?.descendant("minorFont")?.element("latin")?.attribute("typeface") ?? ""
        return (ThemeColors(theme: root, colorMap: colorMap),
                face.isEmpty || face.hasPrefix("+") ? "Inter" : face, root?.attribute("name") ?? "")
    }

    // MARK: The deck

    func deck() -> SlideDeck? {
        let path = "ppt/presentation.xml"
        let root = document(path)
        let size = root?.element("sldSz")
        var kept = DeckPictures()
        var slides: [Slide] = []
        var slideIDs = Set<String>(), elementIDs = Set<String>()
        var firstMaster: String?

        for (index, path) in slidePaths().enumerated() {
            guard let root = document(path) else { continue }
            let layoutPath = related(path, "slideLayout")
            let masterPath = related(layoutPath, "slideMaster")
            if firstMaster == nil { firstMaster = masterPath }
            let theme = theme(of: masterPath)
            var source = SlideSource(colors: theme.colors, font: theme.font, layout: document(layoutPath), master: document(masterPath))
            if let cx = size?.number("cx"), let cy = size?.number("cy"), cx > 0, cy > 0 { (source.width, source.height) = (cx, cy) }
            source.picture = { [self] in picture($0, on: path) }

            let tag = tag(root.element("cSld"), on: path)
            let id = Self.unique(tag?["id"]?.stringValue, otherwise: "s\(index + 1)", &slideIDs)
            var elements: [SlideElement] = []
            func add(_ element: SlideElement?, id own: String? = nil) {
                guard let element else { return }
                elements.append(element.withNewID(Self.unique(own, otherwise: "\(id)e\(elements.count + 1)", &elementIDs)))
            }
            func collect(_ tree: XMLElement?, _ transform: GroupTransform) {
                for node in tree?.children ?? [] {
                    if node.localName == "grpSp" {
                        let inner = node.element("grpSpPr")?.element("xfrm").map { transform.composed(with: GroupTransform(groupXfrm: $0)) }
                        collect(node, inner ?? transform)
                        continue
                    }
                    let known = self.tag(node.children.first { $0.element("nvPr") != nil }?.element("nvPr"), on: path)
                    let kind = known?["type"]?.stringValue
                    let labelled = kind == nil || kind == "shape" ? source.labelledShape(node, transform) : nil
                    if let known, kind != nil {
                        add(source.tagged(node, known, transform, pictures: &kept), id: known["id"]?.stringValue)
                    } else {
                        add(labelled?.0 ?? source.element(node, transform))
                    }
                    add(labelled?.1)
                }
            }
            collect(root.element("cSld")?.element("spTree"), .identity)

            var background = source.background(root)
            if let own = background, let tag {
                let blip = root.element("cSld")?.element("bg")?.element("bgPr")?.element("blipFill")?.element("blip")
                background = source.background(own, tag: tag, picture: source.picture(blip.relationshipID()), pictures: &kept)
            }
            for (part, partPath) in [(source.layout, layoutPath), (source.master, masterPath)] where background == nil {
                source.picture = { [self] in picture($0, on: partPath) }
                background = source.background(part)
            }
            slides.append(Slide(id: id, background: background ?? .color("#ffffff"), elements: elements,
                                notes: notes(forSlide: path), transition: Self.transition(root)))
        }
        guard !slides.isEmpty else { return nil }

        let found = theme(of: firstMaster)
        var theme = Self.deckTheme(found)
        var master: SlideMaster? = Self.deckMaster(document(firstMaster), found.colors)
        if let tag = tag(root, on: path), let values = tag["theme"]?.objectValue,
           let then = PptxTag.decode(SlideTheme.self, values) {
            let wrote = Self.theme(XMLElement.parse(PptxWriter.themeXML(then)), colorMap: nil)
            let out = PptxTag.remembered(PptxTag.values(of: theme), then: values, written: PptxTag.values(of: Self.deckTheme(wrote)))
            theme = PptxTag.decode(SlideTheme.self, out) ?? theme
            let now = master
            master = nil
            if let now, let values = tag["master"]?.objectValue, let then = PptxTag.decode(SlideMaster.self, values) {
                let again = Self.deckMaster(XMLElement.parse(PptxWriter.slideMaster(then)), wrote.colors)
                let out = PptxTag.remembered(PptxTag.values(of: now), then: values, written: PptxTag.values(of: again))
                master = PptxTag.decode(SlideMaster.self, out)
            }
        }
        var deck = SlideDeck(slides: slides, theme: theme, master: master)
        deck.pictures = kept
        return deck
    }

    /// `id`, or the next free name: PowerPoint copies a shape's tag along with the shape.
    private static func unique(_ id: String?, otherwise: String, _ taken: inout Set<String>) -> String {
        var name = id.flatMap { $0.isEmpty || taken.contains($0) ? nil : $0 } ?? otherwise
        var next = 2
        while taken.contains(name) {
            name = "\(otherwise)-\(next)"
            next += 1
        }
        taken.insert(name)
        return name
    }

    private static func deckTheme(_ found: (colors: ThemeColors, font: String, name: String)) -> SlideTheme {
        func css(_ slot: String, _ otherwise: String) -> String { found.colors.bySlot[slot].map { "#" + $0 } ?? otherwise }
        let plain = SlideTheme.default
        return SlideTheme(name: found.name.isEmpty ? plain.name : found.name,
                          primaryColor: css("accent1", plain.primaryColor), backgroundColor: css("lt1", plain.backgroundColor),
                          textColor: css("dk1", plain.textColor), accentColor: css("accent2", plain.accentColor),
                          fontFamily: found.font)
    }

    private static func deckMaster(_ root: XMLElement?, _ colors: ThemeColors) -> SlideMaster {
        let plain = SlideMaster.default
        func style(_ role: String) -> XMLElement? {
            root?.element("txStyles")?.element(role)?.element("lvl1pPr")?.element("defRPr")
        }
        let title = style("titleStyle"), body = style("bodyStyle")
        let bg = root?.element("cSld")?.element("bg")
        return SlideMaster(
            background: colors.css(bg?.element("bgPr")?.element("solidFill") ?? bg?.element("bgRef")) ?? plain.background,
            titleFontSize: title?.number("sz").map { rounded($0 / 75, places: 2) } ?? plain.titleFontSize,
            titleBold: isOn(title?.attribute("b")), titleColor: colors.css(title?.element("solidFill")) ?? plain.titleColor,
            bodyFontSize: body?.number("sz").map { rounded($0 / 75, places: 2) } ?? plain.bodyFontSize,
            bodyBold: isOn(body?.attribute("b")), bodyColor: colors.css(body?.element("solidFill")) ?? plain.bodyColor)
    }

    /// The slide's speaker notes, found through its relationships.
    private func notes(forSlide path: String) -> String {
        let shapes = document(related(path, "notesSlide"))?.descendants("sp") ?? []
        let body = shapes.first { $0.placeholder?.attribute("type") == "body" }
            // The first shape on a notes page is the slide.
            ?? shapes.dropFirst().first {
                !["sldNum", "dt", "ftr", "hdr"].contains($0.placeholder?.attribute("type") ?? "")
                    && !$0.element("txBody").content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        return (body?.element("txBody")).content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func transition(_ slide: XMLElement) -> String {
        // Newer ones sit in a choice, with a plain fade for a program that does not know them.
        let choices = slide.elements("AlternateContent").flatMap(\.children).flatMap { $0.elements("transition") }
        let element = slide.element("transition") ?? choices.first
        guard let effect = element?.children.first(where: { $0.localName != "sndAc" && $0.localName != "extLst" }) else {
            return SlideTransition.none.rawValue
        }
        let direction = effect.attribute("dir") ?? ""
        let value: SlideTransition
        switch effect.localName {
        case "fade", "smoothFade":          value = .fade
        case "dissolve":                    value = .dissolve
        case "zoom", "flythrough":          value = .zoom
        case "flip":                        value = .flip
        case "cube", "prism":               value = .cube
        case "wipe":                        value = .wipe
        case "cover", "uncover":            value = .cover
        case "push", "pull":                value = direction == "r" || direction == "d" ? .slideLeft : .slideRight
        case "conveyor":                    value = direction == "r" ? .slideLeft : .slideRight
        case "gallery":                     value = .gallery
        case "checker", "blinds", "circle": value = .pixelate
        default:                            value = .none
        }
        return value.rawValue
    }
}

// MARK: - Reading XML

private extension XMLElement {
    var placeholder: XMLElement? { element("nvSpPr")?.element("nvPr")?.element("ph") }
    func number(_ name: String) -> Double? { attribute(name).flatMap(Double.init) }
}

private extension Optional where Wrapped == XMLElement {

    func relationshipID(_ name: String = "embed") -> String {
        self?.attribute(name, uri: OOXMLNamespace.r) ?? ""
    }

    /// The text of a `txBody`, a line for each paragraph.
    var content: String {
        (self?.elements("p") ?? []).map { paragraph in
            paragraph.children.map { child in
                switch child.localName {
                case "r", "fld": return child.element("t")?.textContent ?? ""
                case "br":       return "\n"
                default:         return ""
                }
            }.joined()
        }.joined(separator: "\n")
    }
}

private func isOn(_ value: String?) -> Bool { value == "1" || value == "true" }

private func rounded(_ value: Double, places: Int) -> Double {
    let scale = pow(10, Double(places))
    return (value * scale).rounded() / scale
}

/// A number the way JavaScript writes it: no `.0`.
private func plain(_ value: Double, places: Int) -> String {
    let value = rounded(value, places: places)
    return value == value.rounded() ? String(Int(value)) : String(value)
}

// MARK: - GroupTransform

/// Maps a shape's `a:xfrm` out of the coordinate space of the groups it sits in.
///
/// A group declares where it sits (`off`/`ext`) and the space its children are laid out in
/// (`chOff`/`chExt`); a child point maps as `off + (point - chOff) * ext / chExt`. Nested groups
/// compose.
private struct GroupTransform {
    var scaleX = 1.0, scaleY = 1.0, offsetX = 0.0, offsetY = 0.0

    static let identity = GroupTransform()

    init() {}

    init(groupXfrm xfrm: XMLElement) {
        let off = Self.point(xfrm.element("off"), "x", "y")
        let ext = Self.point(xfrm.element("ext"), "cx", "cy")
        let childOff = Self.point(xfrm.element("chOff"), "x", "y")
        let childExt = Self.point(xfrm.element("chExt"), "cx", "cy")
        scaleX = childExt.0 > 0 ? ext.0 / childExt.0 : 1
        scaleY = childExt.1 > 0 ? ext.1 / childExt.1 : 1
        offsetX = off.0 - childOff.0 * scaleX
        offsetY = off.1 - childOff.1 * scaleY
    }

    /// `inner` applied first, then this.
    func composed(with inner: GroupTransform) -> GroupTransform {
        var out = GroupTransform()
        out.scaleX = scaleX * inner.scaleX
        out.scaleY = scaleY * inner.scaleY
        out.offsetX = offsetX + inner.offsetX * scaleX
        out.offsetY = offsetY + inner.offsetY * scaleY
        return out
    }

    func apply(_ xfrm: XMLElement) -> (x: Double, y: Double, cx: Double, cy: Double)? {
        guard let off = xfrm.element("off"), let ext = xfrm.element("ext") else { return nil }
        let (x, y) = Self.point(off, "x", "y")
        let (cx, cy) = Self.point(ext, "cx", "cy")
        return (offsetX + x * scaleX, offsetY + y * scaleY, cx * scaleX, cy * scaleY)
    }

    private static func point(_ element: XMLElement?, _ a: String, _ b: String) -> (Double, Double) {
        (element?.attribute(a).flatMap(Double.init) ?? 0, element?.attribute(b).flatMap(Double.init) ?? 0)
    }
}

private func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double {
    min(high, max(low, value))
}
