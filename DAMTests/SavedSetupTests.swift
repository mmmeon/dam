import CoreGraphics
import XCTest
@testable import DAM

/// What saved setups keep, match and take to apply.
final class SavedSetupTests: XCTestCase {

    override func tearDown() {
        SavedSetups.all = []
        super.tearDown()
    }

    private func display(_ id: String, streaming: Bool = false, rotation: Int? = nil) -> SavedSetup.Display {
        SavedSetup.Display(id: id, name: id, isStreaming: streaming, rotation: rotation)
    }

    private func mode(_ w: Int, _ h: Int, scale: Int = 1, hz: Double = 60, virtual: Bool = false) -> SavedSetup.Mode {
        SavedSetup.Mode(width: w, height: h, pixelWidth: w * scale, pixelHeight: h * scale, refreshRate: hz, isVirtual: virtual)
    }

    private func offered(_ w: Int, _ h: Int, scale: Int = 1, hz: Double = 60) -> DisplayMode {
        DisplayMode(id: "\(w)x\(h)@\(hz)@\(scale)", ioModeID: 0, width: w, height: h, pixelWidth: w * scale,
                    pixelHeight: h * scale, refreshRate: hz, isHiDPI: scale > 1)
    }

    private func desktop(_ ids: [String], x: Double = 0, main: Bool = false, mode: SavedSetup.Mode? = nil) -> SavedSetup.Desktop {
        SavedSetup.Desktop(displays: ids.map { display($0) }, x: x, y: 0, isMain: main, mode: mode)
    }

    private func setup(_ name: String, _ desktops: [SavedSetup.Desktop], automatic: Bool = false) -> SavedSetup {
        SavedSetup(name: name, desktops: desktops, isAutomatic: automatic)
    }

    // MARK: Modes

    func testMode_ownRatesAreExact_virtualOnesRounded() {
        XCTAssertTrue(mode(1920, 1080, hz: 59.94).matches(offered(1920, 1080, hz: 59.94)))
        XCTAssertFalse(mode(1920, 1080, hz: 59.94).matches(offered(1920, 1080, hz: 60)))
        XCTAssertTrue(mode(1920, 1080, hz: 120, virtual: true).matches(offered(1920, 1080, hz: 119.88)))
        XCTAssertFalse(mode(1920, 1080).matches(offered(1920, 1080, scale: 2)))
    }

    func testMode_bestIsTheSameSizeAtTheNearestRate() {
        let modes = [offered(1920, 1080, hz: 30), offered(1920, 1080, hz: 75), offered(1280, 720)]
        XCTAssertEqual(mode(1920, 1080).best(in: modes)?.refreshRate, 75)
        XCTAssertNil(mode(1600, 900).best(in: modes))
    }

    // MARK: Displays away

    func testDesktops_leaveOutDisplaysAway() {
        let saved = setup("Desk", [desktop(["a", "b"], main: true, mode: mode(1920, 1080)), desktop(["c"], x: 1920)])
        XCTAssertEqual(saved.desktops(connected: ["a", "b"]).map(\.ids), [["a", "b"]])
        XCTAssertNotNil(saved.desktops(connected: ["a", "c"])[0].mode)
        // The mode is the first display's; the next one's isn't known.
        let without = saved.desktops(connected: ["b", "c"])
        XCTAssertEqual(without.map(\.ids), [["b"], ["c"]])
        XCTAssertNil(without[0].mode)
    }

    // MARK: Mirroring

    func testMirrorSteps_noneWhenAlreadySo() {
        XCTAssertEqual(SavedSetup.mirrorSteps(from: [["a", "b", "c"], ["d"]], to: [["a", "c", "b"], ["d"]]), [])
    }

    func testMirrorSteps_extendsAndMirrors() {
        XCTAssertEqual(SavedSetup.mirrorSteps(from: [["a", "b"]], to: [["a"], ["b"]]), [.extend("a")])
        XCTAssertEqual(SavedSetup.mirrorSteps(from: [["a"], ["b"]], to: [["b", "a"]]), [.mirror(master: "b", slaves: ["a"])])
        XCTAssertEqual(SavedSetup.mirrorSteps(from: [["a", "b"]], to: [["b", "a"]]), [.mirror(master: "b", slaves: ["a"])])
    }

    func testMirrorSteps_oneLeavingASetLeavesTheRestMirrored() {
        XCTAssertEqual(SavedSetup.mirrorSteps(from: [["a", "b", "c"]], to: [["a", "b"], ["c"]]), [.extend("c")])
        XCTAssertEqual(SavedSetup.mirrorSteps(from: [["a", "b", "c"]], to: [["a"], ["b", "c"]]),
                       [.extend("a"), .mirror(master: "b", slaves: ["c"])])
    }

    func testMirrorSteps_leaveUnlistedDisplaysAlone() {
        XCTAssertEqual(SavedSetup.mirrorSteps(from: [["x", "y"], ["a"]], to: [["a"]]), [])
    }

    // MARK: In effect

    func testInEffect_comparesPlacesModesMirroringAndSound() {
        let desk = setup("Desk", [desktop(["a"], main: true, mode: mode(1920, 1080)), desktop(["b"], x: 1920, mode: mode(1440, 900, scale: 2))])
        XCTAssertTrue(desk.isInEffect(setup("", desk.desktops.reversed())))
        var moved = desk
        moved.desktops[1].x = -1440
        XCTAssertFalse(desk.isInEffect(moved))
        var resized = desk
        resized.desktops[1].mode = mode(1440, 900)
        XCTAssertFalse(desk.isInEffect(resized))
        var loud = desk
        loud.audio = SavedSetup.Audio(uid: "tv", name: "TV")
        XCTAssertTrue(desk.isInEffect(loud), "one without a sound output fits any")
        XCTAssertFalse(loud.isInEffect(desk))
    }

    func testInEffect_ignoresStreamingDisplays() {
        let desk = setup("Desk", [desktop(["a"], main: true, mode: mode(1920, 1080))])
        var streaming = desk
        streaming.desktops.append(SavedSetup.Desktop(displays: [display("phone", streaming: true)], x: 1920, y: 0, isMain: false))
        XCTAssertTrue(desk.isInEffect(streaming))
        XCTAssertTrue(streaming.isInEffect(desk))
        XCTAssertEqual(streaming.requiredIDs, ["a"])
    }

    // MARK: Places

    private func layout(_ frames: [(CGDirectDisplayID, CGRect)]) -> DisplayLayout {
        DisplayLayout(placements: frames.map { DisplayPlacement(id: $0.0, frame: $0.1, names: ["\($0.0)"], isMain: $0.0 == 1) })
    }

    func testPlacing_putsListedDisplaysAndMovesOthersOutOfTheWay() {
        let now = layout([(3, CGRect(x: -800, y: 0, width: 800, height: 600)), (1, CGRect(x: 0, y: 0, width: 1920, height: 1080)),
                          (2, CGRect(x: 1920, y: 0, width: 1440, height: 900))])
        let placed = now.placing(at: [1: .zero, 2: CGPoint(x: -1440, y: 90)])
        XCTAssertEqual(placed[1]?.frame.origin, .zero)
        XCTAssertEqual(placed[2]?.frame.origin, CGPoint(x: -1440, y: 90))
        XCTAssertEqual(placed.placements.map(\.id), [3, 1, 2])
        XCTAssertTrue(placed.isConnected)
        XCTAssertFalse([1, 2].contains { DisplayLayout.overlaps(placed[3]!.frame, placed[$0]!.frame) })
    }

    func testPlacing_closesTheGapADisplayAwayLeaves() {
        let now = layout([(1, CGRect(x: 0, y: 0, width: 1000, height: 1000)), (2, CGRect(x: 1000, y: 0, width: 1000, height: 1000))])
        // Another display was between the two.
        let placed = now.placing(at: [1: .zero, 2: CGPoint(x: 3000, y: 0)])
        XCTAssertEqual(placed[2]?.frame.origin, CGPoint(x: 1000, y: 0))
    }

    // MARK: The saved ones

    func testStore_keepsSetups() {
        var desk = setup("Desk", [desktop(["a", "b"], main: true, mode: mode(1920, 1080, hz: 59.94))], automatic: true)
        desk.audio = SavedSetup.Audio(uid: "u", name: "Speakers")
        SavedSetups.all = [desk]
        XCTAssertEqual(SavedSetups.all, [desk])
    }

    func testSaving_underANameInUseReplacesThatSetup() {
        let old = setup("Desk", [desktop(["a"])], automatic: true), other = setup("Couch", [desktop(["b"])])
        let saved = SavedSetups.saving(setup("desk", [desktop(["a"], main: true)]), in: [old, other])
        XCTAssertEqual(saved.map(\.id), [old.id, other.id])
        XCTAssertTrue(saved[0].isAutomatic)
        XCTAssertTrue(saved[0].desktops[0].isMain)
    }

    func testAutomatic_oneSetupPerSetOfDisplays() {
        let a = setup("A", [desktop(["x"])], automatic: true), b = setup("B", [desktop(["x"])]), c = setup("C", [desktop(["y"])], automatic: true)
        let set = SavedSetups.settingAutomatic(true, id: b.id, in: [a, b, c])
        XCTAssertEqual(set.map(\.isAutomatic), [false, true, true])
        XCTAssertEqual(SavedSetups.automatic(for: ["x"], in: set)?.id, b.id)
        XCTAssertNil(SavedSetups.automatic(for: ["x", "y"], in: set), "with other displays too, it is another set")
    }

    func testNames() {
        let a = setup("Setup 1", [desktop(["x"])]), b = setup("Desk", [desktop(["x"])])
        XCTAssertEqual(SavedSetups.freeName(in: []), "Setup 1")
        XCTAssertEqual(SavedSetups.freeName(in: [a, b]), "Setup 2")
        XCTAssertEqual(SavedSetups.renaming(id: a.id, to: "desk", in: [a, b]), [a, b])
        XCTAssertEqual(SavedSetups.renaming(id: a.id, to: "  ", in: [a, b]), [a, b])
        XCTAssertEqual(SavedSetups.renaming(id: b.id, to: " DESK ", in: [a, b]).map(\.name), ["Setup 1", "DESK"])
    }

    // MARK: Trigger

    func testTrigger_onlyWhenTheDisplaysChange() {
        var trigger = SetupTrigger()
        XCTAssertEqual(trigger.look(at: ["a", "b"]), .same, "what is there at the start stays as it is")
        XCTAssertEqual(trigger.look(at: ["a"]), .changed)
        XCTAssertEqual(trigger.look(at: ["a", "b"]), .same, "gone and back before it settled")
        XCTAssertEqual(trigger.look(at: []), .same)
        XCTAssertEqual(trigger.look(at: ["a"]), .changed)
        trigger.settle(on: ["a"])
        XCTAssertEqual(trigger.look(at: ["a"]), .same)
        XCTAssertEqual(trigger.look(at: ["a", "b"]), .changed)
    }
}
