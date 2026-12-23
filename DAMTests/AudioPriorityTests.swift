import XCTest
@testable import DAM

/// Which output the priority list picks, and when it leaves the choice alone.
final class AudioPriorityTests: XCTestCase {

    private let order = ["dac", "tv", "speakers"]
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    private func tracker(_ present: Set<String>, on current: String) -> AudioPriorityTracker {
        AudioPriorityTracker(present: present, current: current)
    }

    func testABetterOutputTakesOverAsItConnects() {
        var t = tracker(["speakers"], on: "speakers")
        XCTAssertEqual(t.changed(present: ["speakers", "tv"], current: "speakers", order: order, now: start), "tv")
        XCTAssertEqual(t.changed(present: ["speakers", "tv", "dac"], current: "tv", order: order, now: start + 60), "dac")
    }

    func testALowerOneDoesNotEvenIfMacOSSwitchesToIt() {
        var t = tracker(["dac"], on: "dac")
        XCTAssertEqual(t.changed(present: ["dac", "tv"], current: "tv", order: order, now: start), "dac")
        // macOS switching a moment after the device shows up is undone once, not fought.
        t = tracker(["dac"], on: "dac")
        XCTAssertEqual(t.changed(present: ["dac", "tv"], current: "dac", order: order, now: start), "dac")
        XCTAssertEqual(t.changed(present: ["dac", "tv"], current: "tv", order: order, now: start + 0.5), "dac")
        XCTAssertNil(t.changed(present: ["dac", "tv"], current: "tv", order: order, now: start + 1))
    }

    func testTheNextBestTakesOverWhenTheOneInUseDrops() {
        var t = tracker(["dac", "tv", "speakers"], on: "dac")
        XCTAssertEqual(t.changed(present: ["tv", "speakers"], current: "speakers", order: order, now: start), "tv")
        // macOS may leave it just before it drops.
        t = tracker(["dac", "tv", "speakers"], on: "dac")
        XCTAssertNil(t.changed(present: ["dac", "tv", "speakers"], current: "speakers", order: order, now: start))
        XCTAssertEqual(t.changed(present: ["tv", "speakers"], current: "speakers", order: order, now: start + 0.2), "tv")
    }

    func testAChoiceStandsUntilADeviceChanges() {
        var t = tracker(["dac", "speakers"], on: "dac")
        XCTAssertNil(t.changed(present: ["dac", "speakers"], current: "speakers", order: order, now: start), "picked in macOS")
        XCTAssertNil(t.changed(present: ["dac", "speakers"], current: "speakers", order: order, now: start + 5))
        // Another output dropping isn't about the one in use.
        XCTAssertNil(t.changed(present: ["speakers"], current: "speakers", order: order, now: start + 10))
    }

    func testAChoiceInDAMEndsTheHold() {
        var t = tracker(["speakers"], on: "speakers")
        XCTAssertEqual(t.changed(present: ["speakers", "tv"], current: "speakers", order: order, now: start), "tv")
        t.chose("speakers")
        XCTAssertNil(t.changed(present: ["speakers", "tv"], current: "speakers", order: order, now: start + 0.5))
    }

    func testAnOutputBackAtOnceIsUsedAgain() {
        // The TV was picked over the better DAC; its sound drops as its resolution changes.
        var t = tracker(["dac", "tv"], on: "tv")
        XCTAssertEqual(t.changed(present: ["dac"], current: "dac", order: order, now: start), "dac")
        XCTAssertEqual(t.changed(present: ["dac", "tv"], current: "dac", order: order, now: start + 3), "tv")
        // Back much later, it takes its place on the list.
        t = tracker(["dac", "tv"], on: "tv")
        XCTAssertEqual(t.changed(present: ["dac"], current: "dac", order: order, now: start), "dac")
        XCTAssertEqual(t.changed(present: ["dac", "tv"], current: "tv", order: order, now: start + 60), "dac")
    }

    func testOutputsNotListedAreLeftToMacOS() {
        var t = tracker(["speakers"], on: "speakers")
        XCTAssertNil(t.changed(present: ["speakers", "airpods"], current: "airpods", order: order, now: start))
        // A listed one still comes before it.
        XCTAssertEqual(t.changed(present: ["speakers", "airpods", "tv"], current: "airpods", order: order, now: start + 60), "tv")
        // Nothing listed is left to use.
        t = tracker(["dac", "airpods"], on: "dac")
        XCTAssertNil(t.changed(present: ["airpods"], current: "airpods", order: order, now: start))
    }

    func testAnEmptyListDoesNothing() {
        var t = tracker(["dac"], on: "dac")
        XCTAssertNil(t.changed(present: ["dac", "tv"], current: "tv", order: [], now: start))
        XCTAssertNil(t.changed(present: ["tv"], current: "tv", order: [], now: start + 1))
    }

    func testTheListIsKept() {
        let kept = AudioPriorityList.entries
        defer { AudioPriorityList.entries = kept }
        AudioPriorityList.entries = [AudioPriorityEntry(uid: "dac", name: "DAC")]
        XCTAssertEqual(AudioPriorityList.entries, [AudioPriorityEntry(uid: "dac", name: "DAC")])
    }
}
