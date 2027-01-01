import XCTest
@testable import NeutrinoSlides

/// Moving and resizing without dragging, for people who use VoiceOver or Switch Control.
final class ElementAccessibilityTests: XCTestCase {

    private let frame = SlideFrame(x: 10, y: 20, w: 30, h: 40)

    func testEachMoveGoesOneStepAndStaysOnTheSlide() {
        XCTAssertEqual(ElementAction.left.frame(from: frame)?.x, 5)
        XCTAssertEqual(ElementAction.right.frame(from: frame)?.x, 15)
        XCTAssertEqual(ElementAction.up.frame(from: frame)?.y, 15)
        XCTAssertEqual(ElementAction.down.frame(from: frame)?.y, 25)
        XCTAssertEqual(ElementAction.left.frame(from: SlideFrame(x: 2, y: 0, w: 30, h: 40))?.x, 0)
        XCTAssertNil(ElementAction.delete.frame(from: frame))
    }

    func testResizingKeepsTheMiddleAndTheShape() throws {
        let larger = try XCTUnwrap(ElementAction.larger.frame(from: frame))
        XCTAssertEqual(larger.w, 33, accuracy: 0.001)
        XCTAssertEqual(larger.h, 44, accuracy: 0.001)
        XCTAssertEqual(larger.x + larger.w / 2, 25, accuracy: 0.001)
        let back = try XCTUnwrap(ElementAction.smaller.frame(from: larger))
        XCTAssertEqual(back.x, frame.x, accuracy: 0.001)
        XCTAssertEqual(back.h, frame.h, accuracy: 0.001)
    }

    func testThePositionIsSaidInWords() {
        XCTAssertEqual(frame.spokenPosition, "10 percent from the left, 20 from the top, 30 wide, 40 high")
    }

    func testLessMovementMeansAFade() {
        XCTAssertEqual(SlideTransition.cube.calmer(if: true), .fade)
        XCTAssertEqual(SlideTransition.cube.calmer(if: false), .cube)
        XCTAssertEqual(SlideTransition.none.calmer(if: true), .none)
    }
}
