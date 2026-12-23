import XCTest
@testable import DAM

/// When a broken built-in screen goes black, and what it mirrors.
final class BuiltInScreenTests: XCTestCase {

    private typealias Screen = BuiltInScreen.Screen
    private typealias Plan = BuiltInScreen.Plan

    private let monitor = Screen(id: 2, isSeen: true, isMain: false, isMirroring: false)
    private let main = Screen(id: 3, isSeen: true, isMain: true, isMirroring: false)
    private let unseen = Screen(id: 4, isSeen: false, isMain: true, isMirroring: false)

    func testItMirrorsTheMainDisplayFirstAndGoesBlackOnceItDoes() {
        XCTAssertEqual(BuiltInScreen.plan(keptOff: true, mirrors: false, others: [monitor, main]), Plan(isBlack: false, mirror: 3))
        XCTAssertEqual(BuiltInScreen.plan(keptOff: true, mirrors: true, others: [monitor, main]), Plan(isBlack: true))
    }

    func testItMirrorsAnotherWhenItIsMainItself() {
        XCTAssertEqual(BuiltInScreen.plan(keptOff: true, mirrors: false, others: [monitor]).mirror, 2)
        // One that mirrors the built-in screen is all there is.
        let mirroring = Screen(id: 5, isSeen: true, isMain: false, isMirroring: true)
        XCTAssertEqual(BuiltInScreen.plan(keptOff: true, mirrors: false, others: [mirroring]).mirror, 5)
        XCTAssertEqual(BuiltInScreen.plan(keptOff: true, mirrors: false, others: [mirroring, monitor]).mirror, 2)
    }

    func testItIsLitWithNoOtherDisplaySomeoneCanSee() {
        for mirrors in [true, false] {
            XCTAssertEqual(BuiltInScreen.plan(keptOff: true, mirrors: mirrors, others: []), Plan())
            XCTAssertEqual(BuiltInScreen.plan(keptOff: true, mirrors: mirrors, others: [unseen]), Plan())
        }
        XCTAssertEqual(BuiltInScreen.plan(keptOff: true, mirrors: false, others: [unseen, monitor]).mirror, 2)
    }

    func testItIsLeftAloneWhenNotAskedOrNotOn() {
        XCTAssertEqual(BuiltInScreen.plan(keptOff: false, mirrors: true, others: [main]), Plan())
        XCTAssertEqual(BuiltInScreen.plan(keptOff: true, mirrors: nil, others: [main]), Plan())
    }
}
