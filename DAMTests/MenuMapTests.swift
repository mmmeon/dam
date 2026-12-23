import AppKit
import XCTest
@testable import DAM

/// The map of the displays in the menu.
final class MenuMapTests: XCTestCase {

    private let layout = DisplayLayout(placements: [
        DisplayPlacement(id: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), names: ["lenovo"], isMain: true),
        DisplayPlacement(id: 2, frame: CGRect(x: 1920, y: 0, width: 1024, height: 768), names: ["iPad (OpenDisplay)"], isMain: false),
    ])

    /// A map in a window off screen, and what presses `points` in turn: down on the first,
    /// dragged through the rest and up on the last, as an open menu's events come.
    private func drag(_ points: [CGPoint], on map: DisplayMapView) throws {
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 260, height: 132), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        map.frame = NSRect(x: 0, y: 0, width: 260, height: 132)
        window.contentView?.addSubview(map)
        func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: map.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        for point in points.dropFirst() { window.postEvent(try event(.leftMouseDragged, point), atStart: false) }
        window.postEvent(try event(.leftMouseUp, points.last!), atStart: false)
        map.mouseDown(with: try event(.leftMouseDown, points[0]))
        XCTAssertFalse(map.isDragging, "let go, wherever that was")
    }

    private func map() -> DisplayMapView {
        let map = DisplayMapView(isCompact: true)
        map.layout = layout
        map.currentLayout = { [layout] in layout }
        return map
    }

    func testADragPastTheMapsEdgeIsFollowedToItsEnd() throws {
        let map = map()
        var arranged: DisplayLayout?
        map.onArrange = { layout, _ in arranged = layout }
        // From the iPad, right of the middle, out past the left edge.
        try drag([CGPoint(x: 190, y: 55), CGPoint(x: 100, y: 55), CGPoint(x: -60, y: 55)], on: map)
        XCTAssertEqual(arranged?[2]?.frame.maxX, arranged?[1]?.frame.minX)
    }

    func testTheSquareMakesAnotherDisplayMain() throws {
        let map = map()
        var main: CGDirectDisplayID?
        map.onArrange = { main = $1 }
        // From the corner of the main display to the iPad.
        try drag([CGPoint(x: 50, y: 40), CGPoint(x: 120, y: 50), CGPoint(x: 190, y: 55)], on: map)
        XCTAssertEqual(main, 2)
    }

    func testAPressChangesNothing() throws {
        let map = map()
        map.onArrange = { _, _ in XCTFail("arranged") }
        map.onMirror = { _, _ in XCTFail("mirrored") }
        try drag([CGPoint(x: 190, y: 55)], on: map)
    }

    func testTheMenuClosesWhenTheMenuBarLeavesIt() {
        XCTAssertFalse(MenuMapView.closesMenu(main: 1, was: 1, onScreen: true))
        XCTAssertTrue(MenuMapView.closesMenu(main: 2, was: 1, onScreen: true))
        XCTAssertTrue(MenuMapView.closesMenu(main: 1, was: 1, onScreen: false))
    }

    func testVoiceOverHearsTheDisplaysFromLeftToRight() {
        XCTAssertEqual(MenuMapView.summary(of: layout), "lenovo (main), iPad (OpenDisplay)")
    }
}
