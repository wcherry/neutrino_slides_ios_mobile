import Foundation
import NeutrinoOOXML

// MARK: - PptxWriter

/// Renders a ``SlideDeck`` as the PresentationML half of a `.pptx` — the copy PowerPoint, Keynote
/// and LibreOffice read.
///
/// Text, shapes, lines, pictures, backgrounds, notes, transitions, the theme and the master are written as
/// the PresentationML that means them. An embedded sheet is a table of the values it showed; a video is
/// a black box that links to it; an embedded diagram or drawing is a box with its name. Everything else a
/// deck holds goes in tags, which ``PptxTag`` explains.
///
/// The output is deterministic: the same deck produces the same parts in the same order, which
/// ``ZipArchive`` turns into the same bytes. That keeps a no-op save from looking like an edit.
enum PptxWriter {

    // MARK: - Geometry

    /// 16:9 at ten inches wide — pptxgenjs's `LAYOUT_16x9`, so a deck saved on either client opens
    /// at the same size in PowerPoint.
    static let slideWidth = 9_144_000
    static let slideHeight = 5_143_500

    /// EMUs per point.
    private static let emuPerPoint = 12_700.0

    // MARK: - Entry point

    static func write(_ deck: SlideDeck) -> ZipArchive {
        var zip = ZipArchive()
        let package = PackageParts(pictures: deck.pictures)
        let master = deck.effectiveMaster
        var slideParts: [(xml: String, rels: String, notes: String?)] = []

        for (index, slide) in deck.slides.enumerated() {
            let part = SlideParts(package: package)
            part.rels.add(type: RelType.slideLayout, target: "../slideLayouts/slideLayout1.xml")
            let hasNotes = !slide.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasNotes {
                part.rels.add(type: RelType.notesSlide, target: "../notesSlides/notesSlide\(index + 1).xml")
            }
            let xml = slideXML(slide, part)
            slideParts.append((xml, part.rels.xml, hasNotes ? notesXML(slide.notes) : nil))
        }
        var deckTag: PptxTag.Values = ["theme": .object(PptxTag.values(of: deck.theme))]
        if let stored = deck.master { deckTag["master"] = .object(PptxTag.values(of: stored)) }
        let deckTagName = package.addTag(deckTag)

        zip.set(OOXMLPackage.contentTypesPart, text: contentTypes(slideParts: slideParts, package: package))
        zip.set(OOXMLPackage.rootRelsPart, text: rootRels)
        zip.set(OOXMLPackage.corePropsPart, text: coreProps)
        zip.set(OOXMLPackage.appPropsPart, text: appProps(slideCount: slideParts.count))
        zip.set("ppt/presentation.xml", text: presentation(slideCount: slideParts.count))
        zip.set("ppt/_rels/presentation.xml.rels",
                text: presentationRels(slideCount: slideParts.count, tag: deckTagName))
        zip.set("ppt/presProps.xml", text: presProps)
        zip.set("ppt/viewProps.xml", text: viewProps)
        zip.set("ppt/tableStyles.xml", text: tableStyles)
        zip.set("ppt/slideMasters/slideMaster1.xml", text: slideMaster(master))
        zip.set("ppt/slideMasters/_rels/slideMaster1.xml.rels", text: slideMasterRels)
        for (index, layout) in layouts.enumerated() {
            zip.set("ppt/slideLayouts/slideLayout\(index + 1).xml", text: slideLayout(layout))
            zip.set("ppt/slideLayouts/_rels/slideLayout\(index + 1).xml.rels", text: slideLayoutRels)
        }
        zip.set("ppt/notesMasters/notesMaster1.xml", text: notesMaster)
        zip.set("ppt/notesMasters/_rels/notesMaster1.xml.rels", text: notesMasterRels)
        zip.set("ppt/theme/theme1.xml", text: themeXML(deck.theme))
        zip.set("ppt/theme/theme2.xml", text: themeXML(.default))

        for (index, part) in slideParts.enumerated() {
            let number = index + 1
            zip.set("ppt/slides/slide\(number).xml", text: part.xml)
            zip.set("ppt/slides/_rels/slide\(number).xml.rels", text: part.rels)
            if let notes = part.notes {
                zip.set("ppt/notesSlides/notesSlide\(number).xml", text: notes)
                zip.set("ppt/notesSlides/_rels/notesSlide\(number).xml.rels",
                        text: notesSlideRels(slideNumber: number))
            }
        }
        for (index, tag) in package.tags.enumerated() {
            zip.set("ppt/tags/tag\(index + 1).xml", text: XMLText.declaration
                + "<p:tagLst \(namespaces)><p:tag name=\"\(PptxTag.name)\" val=\"\(XMLText.attributeValue(tag))\"/></p:tagLst>")
        }
        for (picture, name) in package.media { zip.set("ppt/media/\(name)", data: picture.data) }
        return zip
    }

    // MARK: - Slide

    private static func slideXML(_ slide: Slide, _ part: SlideParts) -> String {
        let background = background(slide.background, part)
        let shapes = slide.elements.map { elementXML($0, part) }.joined()

        var kept = PptxTag.values(of: slide.background)
        var tag: PptxTag.Values = ["id": .string(slide.id), "transition": .string(slide.transition)]
        if slide.background.isImage {
            let picture = part.picture(slide.background.value)
            if picture.dataURL == slide.background.value { kept["value"] = nil }
            tag["picture"] = .string(picture.hash)
        }
        tag["background"] = .object(kept)

        return XMLText.declaration
            + "<p:sld \(namespaces)><p:cSld>\(background)<p:spTree>\(groupProperties)\(shapes)</p:spTree>"
            + customData(part.tag(tag))
            + "</p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr>"
            + transition(slide.transition)
            + "</p:sld>"
    }

    private static func customData(_ tag: String?) -> String {
        tag.map { "<p:custDataLst><p:tags r:id=\"\($0)\"/></p:custDataLst>" } ?? ""
    }

    static func background(_ background: SlideBackground, _ part: SlideParts) -> String {
        let fill: String
        // The *value* decides, not the declared type: the web's `applyTheme` stores a gradient under
        // `type: "color"`, and the renderer on both clients paints whatever the value is.
        if background.isImage {
            let picture = part.picture(background.value)
            fill = "<a:blipFill dpi=\"0\" rotWithShape=\"1\"><a:blip r:embed=\"\(part.embed(picture))\"/>"
                + stretch(picture, in: SlideFrame(x: 0, y: 0, w: 100, h: 100), fit: background.objectFit)
                + "</a:blipFill>"
        } else {
            fill = fillXML(background.value)
            if fill == noFill { return "" }
        }
        return "<p:bg><p:bgPr>\(fill)<a:effectLst/></p:bgPr></p:bg>"
    }

    /// Flip, cube and gallery came with PowerPoint 2010; an older one, or LibreOffice, fades instead.
    private static func transition(_ name: String) -> String {
        let body: String
        switch SlideTransition(rawValue: name) {
        case .fade:       body = "<p:fade/>"
        case .dissolve:   body = "<p:dissolve/>"
        case .zoom:       body = "<p:zoom/>"
        case .wipe:       body = "<p:wipe/>"
        case .cover:      body = "<p:cover/>"
        case .pixelate:   body = "<p:checker/>"
        case .slideRight: body = "<p:push/>"
        case .slideLeft:  body = "<p:push dir=\"r\"/>"
        case .flip:       return newerTransition("<p14:flip dir=\"r\"/>")
        case .cube:       return newerTransition("<p14:prism/>")
        case .gallery:    return newerTransition("<p14:gallery dir=\"l\"/>")
        default:          return ""
        }
        return "<p:transition>\(body)</p:transition>"
    }

    private static func newerTransition(_ body: String) -> String {
        "<mc:AlternateContent xmlns:mc=\"http://schemas.openxmlformats.org/markup-compatibility/2006\">"
            + "<mc:Choice xmlns:p14=\"http://schemas.microsoft.com/office/powerpoint/2010/main\" Requires=\"p14\">"
            + "<p:transition spd=\"slow\" p14:dur=\"1200\">\(body)</p:transition></mc:Choice>"
            + "<mc:Fallback><p:transition spd=\"slow\"><p:fade/></p:transition></mc:Fallback></mc:AlternateContent>"
    }

    // MARK: - Elements

    static func elementXML(_ element: SlideElement, _ part: SlideParts) -> String {
        switch element {
        case .text(let text):     return textShape(text, element, part)
        case .shape(let shape):   return autoShape(shape, element, part)
        case .line(let line):     return connector(line, element, part)
        case .image(let image):   return picture(image, element, part)
        case .opaque(let opaque): return opaqueShape(opaque, element, part)
        }
    }

    /// What the tag keeps of an element. Its text is in the shape, and so are the bytes of its picture.
    private static func tag(_ element: SlideElement, _ part: SlideParts, picture: PptxPicture? = nil) -> String {
        var kept = PptxTag.values(of: element)
        kept["content"] = nil
        if let picture {
            if kept["src"]?.stringValue == picture.dataURL { kept["src"] = nil }
            kept["picture"] = .string(picture.hash)
        }
        return part.tag(kept).map { "<p:nvPr>\(customData($0))</p:nvPr>" } ?? "<p:nvPr/>"
    }

    private static let rectangle = "<a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom>"
    private static let noFill = "<a:noFill/>"
    private static let noInsets = "wrap=\"square\" lIns=\"0\" tIns=\"0\" rIns=\"0\" bIns=\"0\" rtlCol=\"0\""

    private static func textShape(_ text: TextElement, _ element: SlideElement, _ part: SlideParts) -> String {
        let style = text.style
        let id = part.nextID()
        let boxFill = CSSPaint.color(style.backgroundColor).map(solidFill) ?? noFill
        let lines = text.content.components(separatedBy: "\n")
        let paragraphs = lines.enumerated().map { index, line in
            paragraph(line, style: style, isFirst: index == 0, isLast: index == lines.count - 1)
        }.joined()

        return "<p:sp><p:nvSpPr><p:cNvPr id=\"\(id)\" name=\"Text \(id)\"/><p:cNvSpPr txBox=\"1\"/>"
            + "\(tag(element, part))</p:nvSpPr><p:spPr>\(transform(text.frame))\(rectangle)\(boxFill)</p:spPr>"
            + "<p:txBody><a:bodyPr \(noInsets)><a:noAutofit/></a:bodyPr><a:lstStyle/>\(paragraphs)</p:txBody></p:sp>"
    }

    /// A line at 100% in PowerPoint is about this many times the font size, which is what CSS counts in.
    static let naturalLine = 1.2

    private static func paragraph(_ text: String, style: TextStyle, isFirst: Bool, isLast: Bool) -> String {
        var attributes: String
        switch style.align {
        case "center":  attributes = " algn=\"ctr\""
        case "right":   attributes = " algn=\"r\""
        case "justify": attributes = " algn=\"just\""
        default:        attributes = " algn=\"l\""
        }
        if style.isBulleted || style.isNumbered {
            let hang = Int((style.fontSize * 0.75 * emuPerPoint).rounded())
            attributes += " marL=\"\(hang)\" indent=\"-\(hang)\""
        }

        var properties = ""
        if let lineHeight = style.lineHeight, lineHeight > 0 {
            let percent = Int((lineHeight / naturalLine * 100_000).rounded())
            properties += "<a:lnSpc><a:spcPct val=\"\(percent)\"/></a:lnSpc>"
        }
        if let before = style.spaceBefore, before > 0, !isFirst {
            properties += "<a:spcBef><a:spcPts val=\"\(Int((before * 75).rounded()))\"/></a:spcBef>"
        }
        if let after = style.spaceAfter, after > 0, !isLast {
            properties += "<a:spcAft><a:spcPts val=\"\(Int((after * 75).rounded()))\"/></a:spcAft>"
        }
        if style.isBulleted {
            properties += "<a:buFont typeface=\"Arial\"/><a:buChar char=\"\u{2022}\"/>"
        } else if style.isNumbered {
            properties += "<a:buFont typeface=\"+mj-lt\"/><a:buAutoNum type=\"arabicPeriod\"/>"
        } else {
            properties += "<a:buNone/>"
        }

        let runProperties = runPropertiesXML(style)
        let pPr = "<a:pPr\(attributes)>\(properties)</a:pPr>"
        guard !text.isEmpty else {
            return "<a:p>\(pPr)<a:endParaRPr\(runProperties.attributes)>\(runProperties.children)</a:endParaRPr></a:p>"
        }
        return "<a:p>\(pPr)<a:r><a:rPr\(runProperties.attributes)>\(runProperties.children)</a:rPr>"
            + "<a:t>\(XMLText.escape(text))</a:t></a:r></a:p>"
    }

    /// The attributes and children an `a:rPr` (or `a:endParaRPr`) carries for `style`.
    ///
    /// Font size: the deck stores CSS pixels and PowerPoint hundredths of a point — the same 0.75
    /// factor the web's `write.ts` applies.
    private static func runPropertiesXML(_ style: TextStyle) -> (attributes: String, children: String) {
        let size = min(400_000, max(100, Int((style.fontSize * 0.75 * 100).rounded())))
        var attributes = " lang=\"en-US\" sz=\"\(size)\" b=\"\(style.bold ? 1 : 0)\" i=\"\(style.italic ? 1 : 0)\""
        if style.underline { attributes += " u=\"sng\"" }
        if style.isStrikethrough { attributes += " strike=\"sngStrike\"" }
        attributes += " dirty=\"0\""

        var children = ""
        if let color = CSSPaint.color(style.color) { children += solidFill(color) }
        if style.shadow == true, let color = CSSPaint.color(style.shadowColor ?? "rgba(0,0,0,0.5)") {
            children += "<a:effectLst><a:outerShdw blurRad=\"38100\" dist=\"26940\" dir=\"2700000\" algn=\"tl\""
                + " rotWithShape=\"0\">\(colorXML(color))</a:outerShdw></a:effectLst>"
        }
        let face = XMLText.attributeValue(firstFamily(style.fontFamily))
        if !face.isEmpty {
            children += ["latin", "ea", "cs"].map { "<a:\($0) typeface=\"\(face)\"/>" }.joined()
        }
        return (attributes, children)
    }

    /// `Inter, sans-serif` is a list of choices; PowerPoint takes one name.
    static func firstFamily(_ css: String) -> String {
        (css.components(separatedBy: ",").first ?? "").trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
    }

    private static func fillXML(_ css: String) -> String {
        if let gradient = CSSPaint.gradient(css) { return gradientFill(gradient) }
        return CSSPaint.color(css).map(solidFill) ?? noFill
    }

    private static func autoShape(_ shape: ShapeElement, _ element: SlideElement, _ part: SlideParts) -> String {
        let id = part.nextID()
        // PowerPoint has one chevron, pointing right; a left one is that, mirrored.
        let flip = shape.shape == "chevron-l" ? " flipH=\"1\"" : ""
        return "<p:sp><p:nvSpPr><p:cNvPr id=\"\(id)\" name=\"Shape \(id)\"/><p:cNvSpPr/>\(tag(element, part))</p:nvSpPr>"
            + "<p:spPr>\(transform(shape.frame, attributes: flip))"
            + "<a:prstGeom prst=\"\(presetGeometry[shape.shape] ?? "rect")\"><a:avLst/></a:prstGeom>\(fillXML(shape.fill))"
            + outline(color: shape.stroke, width: shape.strokeWidth, dash: shape.strokeDash)
            + "</p:spPr></p:sp>"
    }

    private static func connector(_ line: LineElement, _ element: SlideElement, _ part: SlideParts) -> String {
        let id = part.nextID()
        // An OOXML line is a box plus two flips: it runs from the box's top-left to its bottom-right
        // unless flipped. Which corner each endpoint is in is therefore what the flips encode.
        var flips = ""
        if line.x1 > line.x2 { flips += " flipH=\"1\"" }
        if line.y1 > line.y2 { flips += " flipV=\"1\"" }
        let ends = arrowEnd("headEnd", line.startArrow) + arrowEnd("tailEnd", line.endArrow)
        let x = emu(min(line.x1, line.x2), of: slideWidth), y = emu(min(line.y1, line.y2), of: slideHeight)
        let cx = emu(abs(line.x2 - line.x1), of: slideWidth), cy = emu(abs(line.y2 - line.y1), of: slideHeight)

        return "<p:cxnSp><p:nvCxnSpPr><p:cNvPr id=\"\(id)\" name=\"Line \(id)\"/><p:cNvCxnSpPr/>"
            + "\(tag(element, part))</p:nvCxnSpPr><p:spPr><a:xfrm\(flips)><a:off x=\"\(x)\" y=\"\(y)\"/>"
            + "<a:ext cx=\"\(cx)\" cy=\"\(cy)\"/></a:xfrm><a:prstGeom prst=\"line\"><a:avLst/></a:prstGeom>"
            + outline(color: line.stroke, width: max(line.strokeWidth, 0.5), dash: line.strokeDash, ends: ends)
            + "</p:spPr></p:cxnSp>"
    }

    private static func arrowEnd(_ tag: String, _ kind: String?) -> String {
        switch kind {
        case "arrow":    return "<a:\(tag) type=\"arrow\"/>"
        case "triangle": return "<a:\(tag) type=\"triangle\"/>"
        default:         return ""
        }
    }

    private static func picture(_ image: ImageElement, _ element: SlideElement, _ part: SlideParts) -> String {
        let id = part.nextID()
        let picture = part.picture(image.src)
        var effects = ""
        if image.opacity < 1 {
            effects += "<a:alphaModFix amt=\"\(Int((max(0, image.opacity) * 100_000).rounded()))\"/>"
        }
        if image.brightness != 0 || image.contrast != 0 {
            effects += "<a:lum bright=\"\(Int((image.brightness * 1000).rounded()))\""
                + " contrast=\"\(Int((image.contrast * 1000).rounded()))\"/>"
        }
        return "<p:pic><p:nvPicPr><p:cNvPr id=\"\(id)\" name=\"Picture \(id)\"/>"
            + "<p:cNvPicPr><a:picLocks noChangeAspect=\"1\"/></p:cNvPicPr>\(tag(element, part, picture: picture))</p:nvPicPr>"
            + "<p:blipFill><a:blip r:embed=\"\(part.embed(picture))\">\(effects)</a:blip>"
            + "\(stretch(picture, in: image.frame, fit: image.objectFit))</p:blipFill>"
            + "<p:spPr>\(transform(image.frame))\(rectangle)</p:spPr></p:pic>"
    }

    /// A picture in its box: `cover` cuts off what does not fit, `contain` leaves a margin.
    private static func stretch(_ picture: PptxPicture, in box: SlideFrame, fit: String?) -> String {
        let whole = "<a:stretch><a:fillRect/></a:stretch>"
        guard fit != "fill", picture.width > 0, picture.height > 0, box.w > 0, box.h > 0 else { return whole }
        let ratio = (picture.width / picture.height) / (box.w * Double(slideWidth) / (box.h * Double(slideHeight)))
        let side = Int(((1 - min(ratio, 1 / ratio)) * 50_000).rounded())
        guard side > 0 else { return whole }
        let leftAndRight = " l=\"\(side)\" r=\"\(side)\"", topAndBottom = " t=\"\(side)\" b=\"\(side)\""
        if fit == "contain" {
            return "<a:stretch><a:fillRect\(ratio > 1 ? topAndBottom : leftAndRight)/></a:stretch>"
        }
        return "<a:srcRect\(ratio > 1 ? leftAndRight : topAndBottom)/>\(whole)"
    }

    /// Something PowerPoint has no form for, as what stands in for it there.
    private static func opaqueShape(_ opaque: OpaqueElement, _ element: SlideElement, _ part: SlideParts) -> String {
        guard let frame = opaque.frame else { return "" }
        let title = opaque.values["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        switch opaque.kind {
        case "video":
            let url = opaque.values["url"]?.stringValue ?? ""
            let isLink = url.range(of: "^https?://", options: [.regularExpression, .caseInsensitive]) != nil
            return standIn(element, frame, "\u{25B6} \(url)", part, fill: "000000", ink: "FFFFFF", link: isLink ? url : nil)
        case "sheetEmbed":
            let rows = (opaque.values["cachedData"]?.stringValue)
                .flatMap { try? JSONDecoder().decode([[JSONValue]].self, from: Data($0.utf8)) } ?? []
            let columns = min(26, rows.map(\.count).max() ?? 0)
            return columns > 0 ? table(rows, columns: columns, element, frame, part)
                : standIn(element, frame, title ?? "Spreadsheet", part)
        default:
            return standIn(element, frame, title ?? opaque.displayName, part)
        }
    }

    private static func standIn(_ element: SlideElement, _ frame: SlideFrame, _ label: String, _ part: SlideParts,
                                fill: String = "F9FAFB", ink: String = "6B7280", link: String? = nil) -> String {
        let id = part.nextID()
        let click = link.map { "<a:hlinkClick r:id=\"\(part.link($0))\"/>" } ?? ""
        return "<p:sp><p:nvSpPr><p:cNvPr id=\"\(id)\" name=\"Embed \(id)\">\(click)</p:cNvPr><p:cNvSpPr/>"
            + "\(tag(element, part))</p:nvSpPr><p:spPr>\(transform(frame))\(rectangle)"
            + "\(solidFill(.init(hex: fill, alpha: 1)))\(outline(color: "#d1d5db", width: 0.75, dash: nil))</p:spPr>"
            + "<p:txBody><a:bodyPr \(noInsets) anchor=\"ctr\"><a:normAutofit/></a:bodyPr><a:lstStyle/><a:p>"
            + "<a:pPr algn=\"ctr\"/><a:r><a:rPr lang=\"en-US\" sz=\"1200\" dirty=\"0\">\(solidFill(.init(hex: ink, alpha: 1)))"
            + "</a:rPr><a:t>\(XMLText.escape(label))</a:t></a:r></a:p></p:txBody></p:sp>"
    }

    private static func table(_ rows: [[JSONValue]], columns: Int, _ element: SlideElement, _ frame: SlideFrame,
                              _ part: SlideParts) -> String {
        let id = part.nextID()
        let rowHeight = 14 * Int(emuPerPoint)
        let shown = rows.prefix(max(1, emu(frame.h, of: slideHeight) / rowHeight))
        let rule = solidFill(.init(hex: "D1D5DB", alpha: 1))
        let properties = "<a:tcPr marL=\"36000\" marR=\"36000\" marT=\"0\" marB=\"0\" anchor=\"ctr\">"
            + ["L", "R", "T", "B"].map { "<a:ln\($0) w=\"6350\">\(rule)</a:ln\($0)>" }.joined()
            + "\(solidFill(.init(hex: "FFFFFF", alpha: 1)))</a:tcPr>"
        func cell(_ value: JSONValue?) -> String {
            let text: String
            switch value {
            case .string(let string): text = string
            case .number(let number): text = number == number.rounded() ? String(format: "%.0f", number) : "\(number)"
            case .bool(let bool):     text = "\(bool)"
            default:                  text = ""
            }
            let run = "lang=\"en-US\" sz=\"800\" dirty=\"0\""
            let body = text.isEmpty ? "<a:endParaRPr \(run)/>"
                : "<a:r><a:rPr \(run)>\(solidFill(.init(hex: "1F2937", alpha: 1)))</a:rPr><a:t>\(XMLText.escape(text))</a:t></a:r>"
            return "<a:tc><a:txBody><a:bodyPr/><a:lstStyle/><a:p>\(body)</a:p></a:txBody>\(properties)</a:tc>"
        }
        let grid = String(repeating: "<a:gridCol w=\"\(emu(frame.w, of: slideWidth) / columns)\"/>", count: columns)
        let body = shown.map { row in
            "<a:tr h=\"\(rowHeight)\">\((0..<columns).map { cell($0 < row.count ? row[$0] : nil) }.joined())</a:tr>"
        }.joined()
        return "<p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id=\"\(id)\" name=\"Sheet \(id)\"/><p:cNvGraphicFramePr>"
            + "<a:graphicFrameLocks noGrp=\"1\"/></p:cNvGraphicFramePr>\(tag(element, part))</p:nvGraphicFramePr>"
            + "<p:xfrm>\(offsetAndExtent(frame))</p:xfrm><a:graphic>"
            + "<a:graphicData uri=\"http://schemas.openxmlformats.org/drawingml/2006/table\"><a:tbl><a:tblPr/>"
            + "<a:tblGrid>\(grid)</a:tblGrid>\(body)</a:tbl></a:graphicData></a:graphic></p:graphicFrame>"
    }

    // MARK: - DrawingML pieces

    /// `a:xfrm` for a box in canvas percent.
    private static func transform(_ frame: SlideFrame, attributes: String = "") -> String {
        "<a:xfrm\(attributes)>\(offsetAndExtent(frame))</a:xfrm>"
    }

    private static func offsetAndExtent(_ frame: SlideFrame) -> String {
        "<a:off x=\"\(emu(frame.x, of: slideWidth))\" y=\"\(emu(frame.y, of: slideHeight))\"/>"
            + "<a:ext cx=\"\(max(1, emu(frame.w, of: slideWidth)))\" cy=\"\(max(1, emu(frame.h, of: slideHeight)))\"/>"
    }

    static func emu(_ percent: Double, of extent: Int) -> Int {
        guard percent.isFinite else { return 0 }
        return Int((percent / 100 * Double(extent)).rounded())
    }

    private static func solidFill(_ color: CSSPaint.RGBA) -> String {
        "<a:solidFill>\(colorXML(color))</a:solidFill>"
    }

    private static func colorXML(_ color: CSSPaint.RGBA) -> String {
        guard color.alpha < 1 else { return "<a:srgbClr val=\"\(color.hex)\"/>" }
        let alpha = Int((max(0, color.alpha) * 100_000).rounded())
        return "<a:srgbClr val=\"\(color.hex)\"><a:alpha val=\"\(alpha)\"/></a:srgbClr>"
    }

    private static func gradientFill(_ gradient: CSSPaint.Gradient) -> String {
        let stops = gradient.stops.map { stop in
            "<a:gs pos=\"\(Int((stop.position * 1000).rounded()))\">\(colorXML(stop.color))</a:gs>"
        }.joined()
        // CSS measures from "to top", clockwise; DrawingML from "to right", clockwise. The importer
        // adds 90 on the way in, so this takes it off on the way out.
        let degrees = (gradient.angle - 90).truncatingRemainder(dividingBy: 360)
        let angle = Int(((degrees < 0 ? degrees + 360 : degrees) * 60_000).rounded())
        return "<a:gradFill rotWithShape=\"1\"><a:gsLst>\(stops)</a:gsLst>"
            + "<a:lin ang=\"\(angle)\" scaled=\"0\"/></a:gradFill>"
    }

    private static func outline(color: String, width: Double, dash: String?, ends: String = "") -> String {
        guard width > 0, let stroke = CSSPaint.color(color) else {
            return "<a:ln><a:noFill/></a:ln>"
        }
        // A pattern that starts with a short stroke is dots.
        let dashXML = dash.flatMap { $0.isEmpty ? nil : $0 }.map { pattern in
            let first = pattern.split(whereSeparator: { " ,".contains($0) }).first.flatMap { Double($0) } ?? 8
            return "<a:prstDash val=\"\(first <= 3 ? "sysDot" : "dash")\"/>"
        } ?? ""
        // The deck's stroke width is what pptxgenjs is handed as points and what the importer reads
        // back as `w / 12700`, so it is converted as points here too.
        let w = Int((width * emuPerPoint).rounded())
        return "<a:ln w=\"\(w)\">\(solidFill(stroke))\(dashXML)\(ends)</a:ln>"
    }

    /// `PRESET` in the web's `mapping.ts`.
    static let presetGeometry: [String: String] = [
        "rect": "rect", "rounded-rect": "roundRect", "circle": "ellipse",
        "triangle": "triangle", "right-triangle": "rtTriangle",
        "parallelogram": "parallelogram", "trapezoid": "trapezoid", "diamond": "diamond",
        "pentagon": "pentagon", "hexagon": "hexagon", "octagon": "octagon",
        "cross": "plus", "heart": "heart",
        "star4": "star4", "star5": "star5", "star6": "star6",
        "arrow-right": "rightArrow", "arrow-left": "leftArrow",
        "arrow-up": "upArrow", "arrow-down": "downArrow",
        "arrow-lr": "leftRightArrow", "arrow-ud": "upDownArrow",
        "chevron-r": "chevron", "chevron-l": "chevron",
        "arrow-pentagon": "homePlate", "arrow-notched": "notchedRightArrow",
        "arrow-quad": "quadArrow",
        "callout-rect": "wedgeRectCallout", "callout-rounded": "wedgeRoundRectCallout",
        "callout-oval": "wedgeEllipseCallout", "callout-cloud": "cloudCallout",
    ]

    // MARK: - Notes

    /// A notes page. The slide-image placeholder comes first because older
    /// readers skip the first shape and take the notes from the next.
    private static func notesXML(_ notes: String) -> String {
        let paragraphs = notes.components(separatedBy: "\n").map { line in
            line.isEmpty
                ? "<a:p><a:endParaRPr lang=\"en-US\" dirty=\"0\"/></a:p>"
                : "<a:p><a:r><a:rPr lang=\"en-US\" dirty=\"0\"/><a:t>\(XMLText.escape(line))</a:t></a:r></a:p>"
        }.joined()
        return XMLText.declaration
            + "<p:notes \(namespaces)><p:cSld><p:spTree>\(groupProperties)"
            + "<p:sp><p:nvSpPr><p:cNvPr id=\"2\" name=\"Slide Image Placeholder 1\"/>"
            + "<p:cNvSpPr><a:spLocks noGrp=\"1\" noRot=\"1\" noChangeAspect=\"1\"/></p:cNvSpPr>"
            + "<p:nvPr><p:ph type=\"sldImg\"/></p:nvPr></p:nvSpPr><p:spPr/></p:sp>"
            + "<p:sp><p:nvSpPr><p:cNvPr id=\"3\" name=\"Notes Placeholder 2\"/>"
            + "<p:cNvSpPr><a:spLocks noGrp=\"1\"/></p:cNvSpPr>"
            + "<p:nvPr><p:ph type=\"body\" idx=\"1\"/></p:nvPr></p:nvSpPr><p:spPr/>"
            + "<p:txBody><a:bodyPr/><a:lstStyle/>\(paragraphs)</p:txBody></p:sp>"
            + "</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:notes>"
    }

    private static func notesSlideRels(slideNumber: Int) -> String {
        var rels = Relationships()
        rels.add(type: RelType.notesMaster, target: "../notesMasters/notesMaster1.xml")
        rels.add(type: RelType.slide, target: "../slides/slide\(slideNumber).xml")
        return rels.xml
    }

    // MARK: - Package parts

    private static func contentTypes(slideParts: [(xml: String, rels: String, notes: String?)],
                                     package: PackageParts) -> String {
        let pml = "application/vnd.openxmlformats-officedocument.presentationml"
        var overrides = [
            ("/ppt/presentation.xml", "\(pml).presentation.main+xml"),
            ("/ppt/presProps.xml", "\(pml).presProps+xml"),
            ("/ppt/viewProps.xml", "\(pml).viewProps+xml"),
            ("/ppt/tableStyles.xml", "\(pml).tableStyles+xml"),
            ("/ppt/slideMasters/slideMaster1.xml", "\(pml).slideMaster+xml"),
            ("/ppt/notesMasters/notesMaster1.xml", "\(pml).notesMaster+xml"),
            ("/ppt/theme/theme1.xml", "application/vnd.openxmlformats-officedocument.theme+xml"),
            ("/ppt/theme/theme2.xml", "application/vnd.openxmlformats-officedocument.theme+xml"),
            ("/docProps/core.xml", "application/vnd.openxmlformats-package.core-properties+xml"),
            ("/docProps/app.xml", "application/vnd.openxmlformats-officedocument.extended-properties+xml"),
        ]
        for index in layouts.indices {
            overrides.append(("/ppt/slideLayouts/slideLayout\(index + 1).xml", "\(pml).slideLayout+xml"))
        }
        for index in package.tags.indices {
            overrides.append(("/ppt/tags/tag\(index + 1).xml", "\(pml).tags+xml"))
        }
        for (index, part) in slideParts.enumerated() {
            overrides.append(("/ppt/slides/slide\(index + 1).xml", "\(pml).slide+xml"))
            if part.notes != nil {
                overrides.append(("/ppt/notesSlides/notesSlide\(index + 1).xml", "\(pml).notesSlide+xml"))
            }
        }

        var defaults = [
            ("rels", "application/vnd.openxmlformats-package.relationships+xml"),
            ("xml", "application/xml"),
        ]
        for (picture, _) in package.media where !defaults.contains(where: { $0.0 == picture.fileExtension }) {
            defaults.append((picture.fileExtension, picture.mimeType))
        }

        return XMLText.declaration
            + "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
            + defaults.map { "<Default Extension=\"\($0.0)\" ContentType=\"\($0.1)\"/>" }.joined()
            + overrides.map { "<Override PartName=\"\($0.0)\" ContentType=\"\($0.1)\"/>" }.joined()
            + "</Types>"
    }

    private static var rootRels: String {
        var rels = Relationships()
        rels.add(type: OOXMLRelationship.officeDocument, target: "ppt/presentation.xml")
        rels.add(type: OOXMLRelationship.coreProperties, target: "docProps/core.xml")
        rels.add(type: OOXMLRelationship.extendedProperties, target: "docProps/app.xml")
        return rels.xml
    }

    private static let coreProps = XMLText.declaration
        + "<cp:coreProperties xmlns:cp=\"\(OOXMLNamespace.cp)\" xmlns:dc=\"\(OOXMLNamespace.dc)\""
        + " xmlns:dcterms=\"\(OOXMLNamespace.dcterms)\" xmlns:xsi=\"\(OOXMLNamespace.xsi)\">"
        + "<dc:creator>Neutrino</dc:creator></cp:coreProperties>"

    private static func appProps(slideCount: Int) -> String {
        XMLText.declaration
            + "<Properties xmlns=\"http://schemas.openxmlformats.org/officeDocument/2006/extended-properties\""
            + " xmlns:vt=\"\(OOXMLNamespace.vt)\"><Application>Neutrino Slides</Application>"
            + "<PresentationFormat>On-screen Show (16:9)</PresentationFormat>"
            + "<Slides>\(slideCount)</Slides></Properties>"
    }

    private static func presentation(slideCount: Int) -> String {
        // Relationship ids are fixed for the shared parts and follow on for the slides; see
        // `presentationRels`, which must assign them in the same order.
        let slides = (0..<slideCount).map { index in
            "<p:sldId id=\"\(256 + index)\" r:id=\"rId\(firstSlideRelationship + index)\"/>"
        }.joined()
        return XMLText.declaration
            + "<p:presentation \(namespaces) saveSubsetFonts=\"1\">"
            + "<p:sldMasterIdLst><p:sldMasterId id=\"2147483648\" r:id=\"rId1\"/></p:sldMasterIdLst>"
            + "<p:notesMasterIdLst><p:notesMasterId r:id=\"rId2\"/></p:notesMasterIdLst>"
            + "<p:sldIdLst>\(slides)</p:sldIdLst>"
            + "<p:sldSz cx=\"\(slideWidth)\" cy=\"\(slideHeight)\"/>"
            + "<p:notesSz cx=\"6858000\" cy=\"9144000\"/>"
            + customData("rId\(firstSlideRelationship + slideCount)")
            + "</p:presentation>"
    }

    private static let firstSlideRelationship = 7

    private static func presentationRels(slideCount: Int, tag: String) -> String {
        var rels = Relationships()
        rels.add(type: RelType.slideMaster, target: "slideMasters/slideMaster1.xml")  // rId1
        rels.add(type: RelType.notesMaster, target: "notesMasters/notesMaster1.xml")  // rId2
        rels.add(type: RelType.theme, target: "theme/theme1.xml")                     // rId3
        rels.add(type: RelType.presProps, target: "presProps.xml")                    // rId4
        rels.add(type: RelType.viewProps, target: "viewProps.xml")                    // rId5
        rels.add(type: RelType.tableStyles, target: "tableStyles.xml")                // rId6
        for index in 0..<slideCount {
            rels.add(type: RelType.slide, target: "slides/slide\(index + 1).xml")
        }
        rels.add(type: RelType.tags, target: "tags/\(tag)")
        return rels.xml
    }

    private static let presProps = XMLText.declaration
        + "<p:presentationPr \(namespaces)/>"

    private static let viewProps = XMLText.declaration
        + "<p:viewPr \(namespaces)><p:gridSpacing cx=\"76200\" cy=\"76200\"/></p:viewPr>"

    private static let tableStyles = XMLText.declaration
        + "<a:tblStyleLst xmlns:a=\"\(OOXMLNamespace.a)\" def=\"{5C22544A-7EE6-4342-B048-85BDC9FD1C3A}\"/>"

    private static let colorMap = "bg1=\"lt1\" tx1=\"dk1\" bg2=\"lt2\" tx2=\"dk2\" accent1=\"accent1\""
        + " accent2=\"accent2\" accent3=\"accent3\" accent4=\"accent4\" accent5=\"accent5\""
        + " accent6=\"accent6\" hlink=\"hlink\" folHlink=\"folHlink\""

    private static func placeholder(_ id: Int, _ name: String, _ ph: String, _ frame: SlideFrame?, _ prompt: String) -> String {
        "<p:sp><p:nvSpPr><p:cNvPr id=\"\(id)\" name=\"\(name)\"/><p:cNvSpPr><a:spLocks noGrp=\"1\"/></p:cNvSpPr>"
            + "<p:nvPr><p:ph \(ph)/></p:nvPr></p:nvSpPr><p:spPr>\(frame.map { transform($0) + rectangle } ?? "")</p:spPr>"
            + "<p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang=\"en-US\"/><a:t>\(prompt)</a:t></a:r>"
            + "<a:endParaRPr lang=\"en-US\"/></a:p></p:txBody></p:sp>"
    }

    /// Layouts for a slide added in PowerPoint. Ours all use the blank one: every element places itself.
    private static let layouts: [(name: String, type: String, shapes: String)] = [
        ("Blank", "blank", ""),
        ("Title Slide", "title",
         placeholder(2, "Title 1", "type=\"ctrTitle\"", SlideFrame(x: 10, y: 30, w: 80, h: 20), "Click to add title")
            + placeholder(3, "Subtitle 2", "type=\"subTitle\" idx=\"1\"", SlideFrame(x: 15, y: 55, w: 70, h: 15),
                          "Click to add subtitle")),
        ("Title and Content", "obj",
         placeholder(2, "Title 1", "type=\"title\"", nil, "Click to add title")
            + placeholder(3, "Content Placeholder 2", "idx=\"1\"", nil, "Click to add text")),
    ]

    static func slideMaster(_ master: SlideMaster) -> String {
        func style(_ size: Double, _ bold: Bool, _ css: String) -> String {
            "<a:defRPr sz=\"\(Int((size * 75).rounded()))\" b=\"\(bold ? 1 : 0)\" kern=\"1200\">"
                + (CSSPaint.color(css).map(solidFill) ?? "")
                + "<a:latin typeface=\"+mn-lt\"/><a:ea typeface=\"+mn-ea\"/><a:cs typeface=\"+mn-cs\"/></a:defRPr>"
        }
        let background = CSSPaint.color(master.background).map(solidFill)
            ?? "<a:solidFill><a:schemeClr val=\"bg1\"/></a:solidFill>"
        let title = style(master.titleFontSize, master.titleBold, master.titleColor)
        let body = (1...5).map { level in
            "<a:lvl\(level)pPr marL=\"\(level * 228_600)\" indent=\"-228600\" algn=\"l\"><a:buFont typeface=\"Arial\"/>"
                + "<a:buChar char=\"\u{2022}\"/>\(style(master.bodyFontSize, master.bodyBold, master.bodyColor))</a:lvl\(level)pPr>"
        }.joined()
        let layoutIDs = layouts.indices.map { "<p:sldLayoutId id=\"\(2_147_483_649 + $0)\" r:id=\"rId\($0 + 1)\"/>" }.joined()
        return XMLText.declaration
            + "<p:sldMaster \(namespaces)><p:cSld><p:bg><p:bgPr>\(background)<a:effectLst/></p:bgPr></p:bg>"
            + "<p:spTree>\(groupProperties)"
            + placeholder(2, "Title Placeholder 1", "type=\"title\"", SlideFrame(x: 8, y: 6, w: 84, h: 16), "Click to add title")
            + placeholder(3, "Text Placeholder 2", "type=\"body\" idx=\"1\"", SlideFrame(x: 8, y: 26, w: 84, h: 64),
                          "Click to add text")
            + "</p:spTree></p:cSld><p:clrMap \(colorMap)/><p:sldLayoutIdLst>\(layoutIDs)</p:sldLayoutIdLst>"
            + "<p:txStyles><p:titleStyle><a:lvl1pPr algn=\"l\"><a:buNone/>\(title)</a:lvl1pPr></p:titleStyle>"
            + "<p:bodyStyle>\(body)</p:bodyStyle><p:otherStyle/></p:txStyles></p:sldMaster>"
    }

    private static var slideMasterRels: String {
        var rels = Relationships()
        for index in layouts.indices {
            rels.add(type: RelType.slideLayout, target: "../slideLayouts/slideLayout\(index + 1).xml")
        }
        rels.add(type: RelType.theme, target: "../theme/theme1.xml")
        return rels.xml
    }

    private static func slideLayout(_ layout: (name: String, type: String, shapes: String)) -> String {
        XMLText.declaration
            + "<p:sldLayout \(namespaces) type=\"\(layout.type)\" preserve=\"1\"><p:cSld name=\"\(layout.name)\">"
            + "<p:spTree>\(groupProperties)\(layout.shapes)</p:spTree></p:cSld>"
            + "<p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>"
    }

    private static var slideLayoutRels: String {
        var rels = Relationships()
        rels.add(type: RelType.slideMaster, target: "../slideMasters/slideMaster1.xml")
        return rels.xml
    }

    private static let notesMaster = XMLText.declaration
        + "<p:notesMaster \(namespaces)><p:cSld>"
        + "<p:bg><p:bgRef idx=\"1001\"><a:schemeClr val=\"bg1\"/></p:bgRef></p:bg>"
        + "<p:spTree>\(groupProperties)</p:spTree></p:cSld>"
        + "<p:clrMap \(colorMap)/></p:notesMaster>"

    private static var notesMasterRels: String {
        var rels = Relationships()
        rels.add(type: RelType.theme, target: "../theme/theme2.xml")
        return rels.xml
    }

    /// A complete Office theme with the deck's colours and font in it. Every list here is one the schema
    /// requires: a theme missing its format scheme is one PowerPoint offers to repair.
    static func themeXML(_ theme: SlideTheme) -> String {
        func rgb(_ key: String, _ css: String, _ otherwise: String = "") -> String {
            "<a:\(key)><a:srgbClr val=\"\(CSSPaint.color(css)?.hex ?? otherwise)\"/></a:\(key)>"
        }
        let family = firstFamily(theme.fontFamily)
        let face = XMLText.attributeValue(family.isEmpty ? "Inter" : family)
        func fonts(_ key: String) -> String {
            "<a:\(key)><a:latin typeface=\"\(face)\"/><a:ea typeface=\"\"/><a:cs typeface=\"\"/></a:\(key)>"
        }
        let name = XMLText.attributeValue(theme.name.isEmpty ? "Neutrino" : theme.name)
        let placeholderFill = "<a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill>"
        let line = "<a:ln w=\"6350\">\(placeholderFill)</a:ln>"
        let effect = "<a:effectStyle><a:effectLst/></a:effectStyle>"

        return XMLText.declaration
            + "<a:theme xmlns:a=\"\(OOXMLNamespace.a)\" name=\"\(name)\"><a:themeElements>"
            + "<a:clrScheme name=\"\(name)\">"
            + rgb("dk1", theme.textColor, "1F2937") + rgb("lt1", theme.backgroundColor, "FFFFFF")
            + rgb("dk2", theme.textColor, "1F2937") + rgb("lt2", "#f3f4f6")
            + rgb("accent1", theme.primaryColor, "4F46E5") + rgb("accent2", theme.accentColor, "818CF8")
            + rgb("accent3", "#ec4899") + rgb("accent4", "#f59e0b")
            + rgb("accent5", "#10b981") + rgb("accent6", "#3b82f6")
            + rgb("hlink", "#2563eb") + rgb("folHlink", "#7c3aed")
            + "</a:clrScheme><a:fontScheme name=\"\(name)\">\(fonts("majorFont"))\(fonts("minorFont"))</a:fontScheme>"
            + "<a:fmtScheme name=\"Neutrino\">"
            + "<a:fillStyleLst>\(placeholderFill)\(placeholderFill)\(placeholderFill)</a:fillStyleLst>"
            + "<a:lnStyleLst>\(line)\(line)\(line)</a:lnStyleLst>"
            + "<a:effectStyleLst>\(effect)\(effect)\(effect)</a:effectStyleLst>"
            + "<a:bgFillStyleLst>\(placeholderFill)\(placeholderFill)\(placeholderFill)</a:bgFillStyleLst>"
            + "</a:fmtScheme></a:themeElements><a:objectDefaults/><a:extraClrSchemeLst/></a:theme>"
    }

    // MARK: - Shared fragments

    static let namespaces = "xmlns:a=\"\(OOXMLNamespace.a)\" xmlns:r=\"\(OOXMLNamespace.r)\""
        + " xmlns:p=\"\(PresentationNamespace.p)\""

    private static let groupProperties =
        "<p:nvGrpSpPr><p:cNvPr id=\"1\" name=\"\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>"
        + "<p:grpSpPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"0\" cy=\"0\"/>"
        + "<a:chOff x=\"0\" y=\"0\"/><a:chExt cx=\"0\" cy=\"0\"/></a:xfrm></p:grpSpPr>"
}

// MARK: - PresentationML vocabulary

/// The PresentationML namespace. Not in `OOXMLNamespace`, which holds what the shared package's own
/// docx code uses; slides is the only app that speaks this one.
enum PresentationNamespace {
    static let p = "http://schemas.openxmlformats.org/presentationml/2006/main"
}

/// Relationship types for the parts a deck is made of.
enum RelType {
    private static let base = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    static let slide = "\(base)/slide"
    static let slideLayout = "\(base)/slideLayout"
    static let slideMaster = "\(base)/slideMaster"
    static let notesSlide = "\(base)/notesSlide"
    static let notesMaster = "\(base)/notesMaster"
    static let theme = "\(base)/theme"
    static let image = "\(base)/image"
    static let presProps = "\(base)/presProps"
    static let viewProps = "\(base)/viewProps"
    static let tableStyles = "\(base)/tableStyles"
    static let tags = "\(base)/tags"
    static let hyperlink = "\(base)/hyperlink"
}

// MARK: - Relationships

/// One `.rels` part being built, numbering its ids in the order relationships are added.
struct Relationships {

    private var entries: [(id: String, type: String, target: String, isExternal: Bool)] = []

    @discardableResult
    mutating func add(type: String, target: String, isExternal: Bool = false) -> String {
        let id = "rId\(entries.count + 1)"
        entries.append((id, type, target, isExternal))
        return id
    }

    var xml: String {
        XMLText.declaration
            + "<Relationships xmlns=\"\(OOXMLNamespace.packageRels)\">"
            + entries.map {
                "<Relationship Id=\"\($0.id)\" Type=\"\($0.type)\" Target=\"\(XMLText.attributeValue($0.target))\""
                    + ($0.isExternal ? " TargetMode=\"External\"/>" : "/>")
            }.joined()
            + "</Relationships>"
    }
}

// MARK: - Parts being written

/// What the whole package gathers while its slides are written: the pictures, each stored once however
/// often it is used, and the tags.
final class PackageParts {
    let pictures: DeckPictures
    private(set) var media: [(picture: PptxPicture, name: String)] = []
    private(set) var tags: [String] = []

    init(pictures: DeckPictures) { self.pictures = pictures }

    func mediaName(_ picture: PptxPicture) -> String {
        if let known = media.first(where: { $0.picture == picture }) { return known.name }
        let name = "image\(media.count + 1).\(picture.fileExtension)"
        media.append((picture, name))
        return name
    }

    func addTag(_ values: PptxTag.Values) -> String {
        tags.append(PptxTag.json(values))
        return "tag\(tags.count).xml"
    }
}

/// The same for one slide: its relationships and the ids of its shapes.
final class SlideParts {
    var rels = Relationships()
    private let package: PackageParts?
    private var lastID = 1

    /// Without a package nothing is kept: ``PptxReader`` writes a remembered element that way, to compare.
    init(package: PackageParts?) { self.package = package }

    func nextID() -> Int {
        lastID += 1
        return lastID
    }

    func picture(_ source: String) -> PptxPicture { package?.pictures[source] ?? .missing }

    func embed(_ picture: PptxPicture) -> String {
        guard let package else { return "r" }
        return rels.add(type: RelType.image, target: "../media/\(package.mediaName(picture))")
    }

    func link(_ url: String) -> String { rels.add(type: RelType.hyperlink, target: url, isExternal: true) }

    func tag(_ values: PptxTag.Values) -> String? {
        package.map { rels.add(type: RelType.tags, target: "../tags/\($0.addTag(values))") }
    }
}

// MARK: - CSSPaint

/// Turns the CSS a deck stores into colours DrawingML can carry.
///
/// A pared-down sibling of `CSSColor`, which is UIKit-backed and main-actor isolated because it
/// feeds the renderer. The codec has to run anywhere — in a test, off the main thread — and only
/// ever needs sRGB hex plus an alpha, so it parses that and nothing more.
enum CSSPaint {

    struct RGBA: Equatable {
        /// Six upper-case hex digits, no `#`.
        var hex: String
        var alpha: Double
    }

    struct Gradient: Equatable {
        struct Stop: Equatable {
            var color: RGBA
            /// 0…100.
            var position: Double
        }
        /// CSS degrees: 0 is "to top", 90 "to right".
        var angle: Double
        var stops: [Stop]
    }

    /// A CSS colour, or nil for `transparent`, `none` and anything unrecognised.
    static func color(_ css: String?) -> RGBA? {
        guard let css else { return nil }
        let value = css.trimmingCharacters(in: .whitespaces).lowercased()
        if value.hasPrefix("#") { return hexColor(String(value.dropFirst())) }
        if value.hasPrefix("rgb") { return functionalColor(value) }
        return named[value].flatMap { hexColor($0) }
    }

    /// A `linear-gradient(…)` with at least two stops it could read, or nil.
    static func gradient(_ css: String?) -> Gradient? {
        guard let css else { return nil }
        let value = css.trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("linear-gradient("), value.hasSuffix(")"),
              let open = value.firstIndex(of: "(") else { return nil }
        let inner = String(value[value.index(after: open)..<value.index(before: value.endIndex)])
        var parts = splitTopLevel(inner)
        guard !parts.isEmpty else { return nil }

        var angle = 180.0
        let first = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
        if first.hasSuffix("deg"), let degrees = Double(first.dropLast(3)) {
            angle = degrees
            parts.removeFirst()
        } else if first.hasPrefix("to ") {
            angle = directions[first] ?? 180
            parts.removeFirst()
        }

        var stops: [(RGBA, Double?)] = []
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            // The position is the last token when it ends in `%`; the colour is everything before
            // it, which keeps `rgb(1 2 3) 40%` intact.
            var colorText = trimmed
            var position: Double?
            if let space = trimmed.lastIndex(of: " "), trimmed.hasSuffix("%"),
               let percent = Double(trimmed[trimmed.index(after: space)...].dropLast()) {
                colorText = String(trimmed[..<space])
                position = percent
            }
            if let color = color(colorText) { stops.append((color, position)) }
        }
        guard stops.count >= 2 else { return nil }

        let resolved = stops.enumerated().map { index, stop in
            Gradient.Stop(color: stop.0,
                          position: stop.1 ?? Double(index) / Double(stops.count - 1) * 100)
        }
        return Gradient(angle: angle, stops: resolved)
    }

    private static func hexColor(_ digits: String) -> RGBA? {
        guard digits.allSatisfy(\.isHexDigit) else { return nil }
        let expanded: String
        switch digits.count {
        case 3, 4: expanded = digits.map { "\($0)\($0)" }.joined()
        case 6, 8: expanded = digits
        default:   return nil
        }
        let hex = String(expanded.prefix(6)).uppercased()
        guard expanded.count == 8, let alpha = UInt8(expanded.suffix(2), radix: 16) else {
            return RGBA(hex: hex, alpha: 1)
        }
        return RGBA(hex: hex, alpha: Double(alpha) / 255)
    }

    private static func functionalColor(_ css: String) -> RGBA? {
        guard let open = css.firstIndex(of: "("), let close = css.lastIndex(of: ")") else { return nil }
        let tokens = css[css.index(after: open)..<close]
            .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" })
            .map(String.init)
        guard tokens.count >= 3 else { return nil }
        func channel(_ token: String) -> Int? {
            if token.hasSuffix("%"), let percent = Double(token.dropLast()) {
                return Int((percent / 100 * 255).rounded())
            }
            return Double(token).map { Int($0.rounded()) }
        }
        guard let r = channel(tokens[0]), let g = channel(tokens[1]), let b = channel(tokens[2]) else {
            return nil
        }
        var alpha = 1.0
        if tokens.count >= 4 {
            let token = tokens[3]
            alpha = token.hasSuffix("%") ? (Double(token.dropLast()) ?? 100) / 100 : Double(token) ?? 1
        }
        let hex = [r, g, b].map { String(format: "%02X", min(255, max(0, $0))) }.joined()
        return RGBA(hex: hex, alpha: min(1, max(0, alpha)))
    }

    private static func splitTopLevel(_ string: String) -> [String] {
        var parts: [String] = []
        var depth = 0
        var current = ""
        for character in string {
            switch character {
            case "(": depth += 1; current.append(character)
            case ")": depth -= 1; current.append(character)
            case "," where depth == 0:
                parts.append(current)
                current = ""
            default: current.append(character)
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(current) }
        return parts
    }

    private static let directions: [String: Double] = [
        "to top": 0, "to right": 90, "to bottom": 180, "to left": 270,
        "to top right": 45, "to right top": 45, "to bottom right": 135, "to right bottom": 135,
        "to bottom left": 225, "to left bottom": 225, "to top left": 315, "to left top": 315,
    ]

    /// The named colours the web palette and the importer's `PRST_COLORS` actually produce.
    private static let named: [String: String] = [
        "white": "ffffff", "black": "000000", "red": "ff0000", "green": "008000",
        "blue": "0000ff", "yellow": "ffff00", "cyan": "00ffff", "magenta": "ff00ff",
        "orange": "ffa500", "purple": "800080", "gray": "808080", "grey": "808080",
        "darkgray": "a9a9a9", "lightgray": "d3d3d3", "brown": "a52a2a", "steelblue": "4682b4",
    ]
}
