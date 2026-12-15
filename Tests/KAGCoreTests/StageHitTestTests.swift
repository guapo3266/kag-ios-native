import XCTest
@testable import KAGCore

final class StageHitTestTests: XCTestCase {
    private func touch(_ x: Double, _ y: Double, width: Double = 750, height: Double = 369) -> StageHitTest {
        StageHitTest(x: x, y: y, canvasWidth: 1600, canvasHeight: 900, viewWidth: width, viewHeight: height)
    }

    private func assertMinimumTarget(width: Double, height: Double, scale: Double,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let frame = KAGRect(x: 790, y: 445, width: 20, height: 10)
        // Probe each side just inside and just outside 22 screen points from the centre.
        for (dx, dy) in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)] {
            for distance in [21.99, 22.01] {
                var hit = touch(800 + dx * distance / scale, 450 + dy * distance / scale,
                                width: width, height: height)
                hit.consider(.button("menu"), frame: frame)
                XCTAssertEqual(hit.target, distance < 22 ? .button("menu") : nil, file: file, line: line)
            }
        }
    }

    func testLandscapeIPhone12FitsCanvasToSafeHeight() {
        assertMinimumTarget(width: 750, height: 369, scale: 369.0 / 900)
    }

    func testIPadFitsCanvasToWidth() {
        assertMinimumTarget(width: 1024, height: 768, scale: 1024.0 / 1600)
    }

    func testAdjacentControlDirectHitOutranksPaddingAndKeepsFrontmostExactHit() {
        let left = KAGRect(x: 100, y: 100, width: 20, height: 20)
        let right = KAGRect(x: 120, y: 100, width: 20, height: 20)
        var hit = touch(120, 110)
        XCTAssertFalse(hit.consider(.button("left"), frame: left))
        XCTAssertEqual(hit.target, .button("left"))
        XCTAssertTrue(hit.consider(.clickable("right"), frame: right))
        XCTAssertFalse(hit.consider(.link("behind"), frame: right))
        XCTAssertEqual(hit.target, .clickable("right"))
    }

    func testOverlappingPaddingPrefersNearestEdgeAndBreaksTiesByOrder() {
        let left = KAGRect(x: 100, y: 100, width: 40, height: 20)
        let right = KAGRect(x: 160, y: 100, width: 10, height: 20)
        for x in [149.0, 150.0, 151.0] {
            var hit = touch(x, 110)
            XCTAssertFalse(hit.consider(.link("left"), frame: left))
            XCTAssertFalse(hit.consider(.edit("right"), frame: right))
            XCTAssertEqual(hit.target, x <= 150 ? .link("left") : .edit("right"))
        }
    }

    func testCornerTargetsShiftInwardWithoutExtendingOutsideCanvas() {
        // At 0.41 points per canvas unit the 44-point target spans 107.32 units.
        let topLeft = KAGRect(x: -10, y: -10, width: 20, height: 20)
        let bottomRight = KAGRect(x: 1590, y: 890, width: 20, height: 20)
        func target(_ x: Double, _ y: Double) -> StageHitTarget? {
            var hit = touch(x, y)
            hit.consider(.button("top"), frame: topLeft)
            hit.consider(.button("bottom"), frame: bottomRight)
            return hit.target
        }
        XCTAssertEqual(target(107, 107), .button("top"))
        XCTAssertEqual(target(1493, 793), .button("bottom"))
        XCTAssertNil(target(108, 107))
        XCTAssertNil(target(1493, 792))
        XCTAssertNil(target(-1, 0))
        XCTAssertNil(target(1599, 900))
    }

    func testOffscreenAndEmptyControlsNeverGainTouchPadding() {
        var hit = touch(1, 1)
        hit.consider(.button("left"), frame: KAGRect(x: -20, y: 0, width: 20, height: 20))
        hit.consider(.link("above"), frame: KAGRect(x: 0, y: -20, width: 20, height: 20))
        hit.consider(.edit("empty"), frame: KAGRect(x: 0, y: 0, width: 0, height: 20))
        XCTAssertNil(hit.target)

        var opposite = touch(1599, 899)
        opposite.consider(.button("right"), frame: KAGRect(x: 1600, y: 880, width: 20, height: 20))
        opposite.consider(.link("below"), frame: KAGRect(x: 1580, y: 900, width: 20, height: 20))
        XCTAssertNil(opposite.target)
    }

    private func makeButton() -> ButtonState {
        let geometry = ImageGeometry(origW: 300, origH: 90, cropX: 40, cropY: 20, cropW: 220, cropH: 50)
        return ButtonState(
            id: "menu", names: [], graphic: ImageRef(key: "menu.png", geometry: geometry),
            enterImage: nil, clickImage: nil, x: 25, y: 40, width: 150, height: nil, fix: false,
            role: "", storage: nil, target: nil, exp: "", preexpValue: "", hint: "", clickse: "",
            enterse: "", leavese: "", autoNext: "yes", savesnap: false, visible: true, clicked: false,
            zIndex: 0, order: 0, text: nil, font: nil, backgroundColor: nil, clearMessages: false,
            tip: nil, exEnterImage: nil, exClickImage: nil, disableExp: "")
    }

    func testSingleExplicitButtonDimensionPreservesUntrimmedAspectRatio() {
        var button = makeButton()
        XCTAssertEqual(button.frame, KAGRect(x: 25, y: 40, width: 150, height: 45))
        button.width = nil
        button.height = 180
        XCTAssertEqual(button.frame, KAGRect(x: 25, y: 40, width: 600, height: 180))
        button.width = 450
        XCTAssertEqual(button.frame, KAGRect(x: 25, y: 40, width: 450, height: 180))
    }

    func testMovingAndHiddenButtonsUseOnlyTheVisibleFrame() {
        var state = StageState(config: TJSConfig())
        var button = makeButton()
        button.fix = true
        state.fix.buttons = [button]
        let rect = KAGRect(x: 900, y: 600, width: 72, height: 40)
        func target(_ x: Double, _ y: Double) -> StageHitTarget? {
            state.hitTarget(x: x, y: y, viewWidth: 750, viewHeight: 369, displayedFrame: { _ in rect })
        }
        XCTAssertNil(target(50, 50))
        XCTAssertEqual(target(940, 620), .button("menu"))
        state.messagesHidden = true
        XCTAssertNil(target(940, 620))
        state.messagesHidden = false
        state.fix.buttons[0].visible = false
        XCTAssertNil(target(940, 620))
    }

    func testHiddenAndExpiredLinksCannotInterceptTouches() {
        var state = StageState(config: TJSConfig())
        state.fore.messages[0].visible = true
        state.free.visible = true
        state.free.links = [TextLinkState(id: "link", messageIndex: 0, storage: nil, target: nil,
                                          exp: "", clickse: "", color: nil)]
        func target() -> StageHitTarget? {
            state.hitTarget(x: 203, y: 301, viewWidth: 750, viewHeight: 369,
                            linkHitAreas: [("link", KAGRect(x: 200, y: 300, width: 60, height: 25))])
        }
        XCTAssertEqual(target(), .link("link"))
        state.fore.messages[0].visible = false
        XCTAssertNil(target())
        state.fore.messages[0].visible = true
        state.messagesHidden = true
        XCTAssertNil(target())
        state.messagesHidden = false
        state.free.visible = false
        XCTAssertNil(target())
        state.free.visible = true
        state.free.links = []
        XCTAssertNil(target())
    }

    func testEditAndNextButtonInDemoStayIndependentlySelectable() {
        var state = StageState(config: TJSConfig())
        state.width = 1600
        state.height = 900
        state.free.visible = true
        state.free.edits = [EditState(id: "name", name: "f.player.name",
                                      rect: KAGRect(x: 900, y: 649, width: 420, height: 42),
                                      value: "", placeholder: "", maxChars: 20, fontSize: 24, color: .white, face: "")]
        var next = makeButton()
        next.x = 1340
        next.y = 648
        next.id = "next"
        state.free.buttons = [next]
        func target(_ x: Double, _ y: Double) -> StageHitTarget? {
            state.hitTarget(x: x, y: y, viewWidth: 750, viewHeight: 369)
        }
        XCTAssertEqual(target(1319, 670), .edit("name"))
        XCTAssertEqual(target(1319, 620), .edit("name"))
        XCTAssertNil(target(1330, 670))
        XCTAssertEqual(target(1340, 670), .button("next"))
        XCTAssertEqual(target(1340, 620), .button("next"))
        state.free.visible = false
        XCTAssertNil(target(1340, 670))
        XCTAssertNil(target(1319, 670))
    }
}
