import SwiftUI

// MARK: - ElementAccessibilityLayer

/// What VoiceOver, Voice Control and Switch Control find on the slide being edited: one element for each
/// thing on it, where it is drawn. Dragging a shape or its handles can't be done with any of them, so
/// moving and resizing are actions here.
///
/// Invisible and out of the way of a finger; ``SelectionOverlay`` is for those.
struct ElementAccessibilityLayer: View {

    let slide: Slide
    let selectedID: String?
    let canvasSize: CGSize
    let onSelect: (String) -> Void
    let onAction: (ElementAction, String) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(ElementAction.readingOrder(slide.elements), id: \.id) { element in
                if let frame = element.frame { node(element, frame) }
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .allowsHitTesting(false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(slide.elements.isEmpty ? "Empty slide" : "Slide")
    }

    private func node(_ element: SlideElement, _ frame: SlideFrame) -> some View {
        let rect = frame.rect(in: canvasSize)
        return Color.clear
            // A line has no height of its own to be found by.
            .frame(width: max(rect.width, 24), height: max(rect.height, 24))
            .accessibilityElement()
            .accessibilityLabel(element.accessibilityName)
            .accessibilityValue(frame.spokenPosition)
            .accessibilityAddTraits(element.id == selectedID ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { onSelect(element.id) }
            .accessibilityActions {
                ForEach(ElementAction.allCases.filter { $0.applies(to: element) }) { action in
                    Button(action.title) { onAction(action, element.id) }
                }
            }
            .offset(x: rect.minX, y: rect.minY)
    }
}

// MARK: - ElementAction

/// What can be done to an element without touching the canvas.
enum ElementAction: String, CaseIterable, Identifiable {
    case editText, left, right, up, down, larger, smaller, delete

    /// How far one action goes, in percent of the slide.
    static let step = 5.0

    var id: String { rawValue }

    var title: String {
        switch self {
        case .editText: return "Edit Text"
        case .left:     return "Move Left"
        case .right:    return "Move Right"
        case .up:       return "Move Up"
        case .down:     return "Move Down"
        case .larger:   return "Make Larger"
        case .smaller:  return "Make Smaller"
        case .delete:   return "Delete"
        }
    }

    func applies(to element: SlideElement) -> Bool { self != .editText || element.text != nil }

    /// Where the action puts an element, or nil for one that doesn't move it.
    func frame(from frame: SlideFrame) -> SlideFrame? {
        let step = Self.step
        switch self {
        case .left:  return frame.offset(by: -step, 0).clampedToCanvas()
        case .right: return frame.offset(by: step, 0).clampedToCanvas()
        case .up:    return frame.offset(by: 0, -step).clampedToCanvas()
        case .down:  return frame.offset(by: 0, step).clampedToCanvas()
        case .larger, .smaller:
            // Keeps its shape and its middle.
            let factor = self == .larger ? 1.1 : 1 / 1.1
            let (w, h) = (min(100, frame.w * factor), min(100, frame.h * factor))
            return SlideFrame(x: frame.x + (frame.w - w) / 2, y: frame.y + (frame.h - h) / 2, w: w, h: h).clampedToCanvas()
        case .editText, .delete: return nil
        }
    }

    /// Top to bottom and then left to right, as someone looking would. The order they are stored in is
    /// the order they were added.
    static func readingOrder(_ elements: [SlideElement]) -> [SlideElement] {
        elements.sorted { a, b in
            guard let a = a.frame, let b = b.frame else { return false }
            return abs(a.y - b.y) > 3 ? a.y < b.y : a.x < b.x
        }
    }
}

// MARK: - Names

extension SlideElement {

    /// All of the text, where ``displayName`` has room for the beginning.
    var accessibilityName: String {
        guard case .text(let element) = self else { return displayName }
        let text = element.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Empty text box" : text
    }
}

extension SlideFrame {

    /// "10 percent from the left, 20 from the top, 30 wide, 40 high".
    var spokenPosition: String {
        "\(Int(x.rounded())) percent from the left, \(Int(y.rounded())) from the top, "
            + "\(Int(w.rounded())) wide, \(Int(h.rounded())) high"
    }
}
