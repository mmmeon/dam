import XCTest
@testable import DAM

/// The commands that change displays and sound: reading them, matching names and picking modes.
final class ControlActionsTests: XCTestCase {

    private func parse(_ words: String...) throws -> ControlRequest { try ControlCLI.request(from: words, environment: [:]) }

    private func mode(_ w: Int, _ h: Int, hz: Double = 60, hiDPI: Bool = false) -> DisplayMode {
        DisplayMode(id: "\(w)x\(h)@\(hz)\(hiDPI)", ioModeID: 0, width: w, height: h, pixelWidth: hiDPI ? w * 2 : w,
                    pixelHeight: hiDPI ? h * 2 : h, refreshRate: hz, isHiDPI: hiDPI)
    }

    // MARK: Reading

    func testParsesEveryCommand() throws {
        XCTAssertEqual(try parse("setup", "list"), ControlRequest(command: "setup.list"))
        XCTAssertEqual(try parse("setup", "apply", "My Desk"), ControlRequest(command: "setup.apply", name: "My Desk"))
        XCTAssertEqual(try parse("setup", "save", "Desk"), ControlRequest(command: "setup.save", name: "Desk"))
        XCTAssertEqual(try parse("audio", "list"), ControlRequest(command: "audio.list"))
        XCTAssertEqual(try parse("audio", "set", "TV"), ControlRequest(command: "audio.set", name: "TV"))
        XCTAssertEqual(try parse("display", "main", "TV"), ControlRequest(command: "display.main", name: "TV"))
        XCTAssertEqual(try parse("display", "extend", "TV"), ControlRequest(command: "display.extend", name: "TV"))
        XCTAssertEqual(try parse("display", "mirror", "main", "TV", "iPad"),
                       ControlRequest(command: "display.mirror", name: "main", others: ["TV", "iPad"]))
        XCTAssertEqual(try parse("display", "resolution", "TV"), ControlRequest(command: "display.resolution", name: "TV"))
        XCTAssertEqual(try parse("display", "resolution", "TV", "1920x1080", "--hz", "59.94", "--hidpi", "no"),
                       ControlRequest(command: "display.resolution", width: 1920, height: 1080, name: "TV", hz: 59.94, hiDPI: false))
        XCTAssertEqual(try parse("display", "resolution", "TV", "1920×1080").height, 1080)
        XCTAssertEqual(try parse("connect"), ControlRequest(command: "connect"))
        XCTAssertEqual(try parse("connect", "iPad"), ControlRequest(command: "connect", name: "iPad"))
        XCTAssertEqual(try parse("disconnect", "iPad"), ControlRequest(command: "disconnect", name: "iPad"))
        for command in ["setup", "audio", "connect", "disconnect"] { XCTAssertTrue(ControlCLI.isCommand(["DAM", command])) }
    }

    func testRefusesWhatItCantRead() {
        for bad in [["setup"], ["setup", "apply"], ["setup", "apply", " "], ["setup", "apply", "My", "Desk"], ["setup", "remove", "x"],
                    ["setup", "list", "x"], ["audio", "set"], ["display", "main"], ["display", "mirror", "TV"], ["disconnect"],
                    ["display", "resolution", "TV", "1080"], ["display", "resolution", "TV", "1920x"],
                    ["display", "resolution", "TV", "0x0"], ["display", "resolution", "TV", "1920x1080x2"],
                    ["display", "resolution", "TV", "1920x1080", "--hz", "fast"], ["display", "resolution", "TV", "1920x1080", "--hz", "nan"],
                    ["display", "resolution", "TV", "--hz", "60"], ["display", "resolution", "TV", "1920x1080", "--hidpi", "maybe"],
                    ["setup", "apply", "Desk", "--width", "3"], ["setup", "apply", "Desk", "--all"]] {
            XCTAssertThrowsError(try ControlCLI.request(from: bad, environment: [:]), bad.joined(separator: " "))
        }
    }

    /// The socket's requests come as JSON, held to the same rules.
    func testProblems() {
        XCTAssertNotNil(ControlRequest(command: "setup.apply").problem)
        XCTAssertNotNil(ControlRequest(command: "display.mirror", name: "TV").problem)
        XCTAssertNotNil(ControlRequest(command: "display.resolution", width: 1920, name: "TV").problem)
        XCTAssertNotNil(ControlRequest(command: "display.resolution", width: 1920, height: 1080, name: "TV", hz: 0).problem)
        XCTAssertNil(ControlRequest(command: "display.resolution", name: "TV").problem)
    }

    /// Any page can open a link, so none may change the displays or the sound.
    func testLinksCantGiveThem() {
        XCTAssertTrue(ControlRequest.linkCommands.isDisjoint(with: ControlActions.commands))
        for command in ControlActions.commands {
            let url = "dam://" + command.replacingOccurrences(of: ".", with: "/") + "?name=x"
            XCTAssertNil(ControlHandler.request(from: URL(string: url)!), url)
        }
    }

    // MARK: Matching

    func testMatch_byIDThenByNameInAnyCase() {
        let items = [("1", "TV"), ("2", "Desk"), ("3", "desk"), ("4", "2")]
        func match(_ text: String) -> Result<String, ControlMatch.Failure> {
            ControlMatch.one(text, in: items, id: { $0.0 }, names: { [$0.1] }).map(\.0)
        }
        XCTAssertEqual(match(" tv "), .success("1"))
        XCTAssertEqual(match("2"), .success("2"), "an ID wins over a name")
        XCTAssertEqual(match("Desk"), .failure(.several))
        XCTAssertEqual(match("Couch"), .failure(.none))
    }

    func testMode_hiDPIFirstUnlessTold() {
        let listed = [mode(1920, 1080, hiDPI: true), mode(1920, 1080), mode(1280, 720)]
        func pick(_ w: Int, _ h: Int, _ hiDPI: Bool? = nil) -> DisplayMode? {
            ControlMatch.mode(width: w, height: h, hz: nil, hiDPI: hiDPI, listed: listed, all: [], currentHz: 60)
        }
        XCTAssertEqual(pick(1920, 1080), listed[0])
        XCTAssertEqual(pick(1920, 1080, false), listed[1])
        XCTAssertEqual(pick(1280, 720), listed[2])
        XCTAssertNil(pick(1280, 720, true))
        XCTAssertNil(pick(1600, 900))
    }

    func testMode_rates() {
        let listed = [mode(1920, 1080)]
        let all = [mode(1920, 1080), mode(1920, 1080, hz: 59.94), mode(1920, 1080, hz: 30), mode(1024, 768, hz: 75), mode(1024, 768, hz: 50)]
        func pick(_ w: Int, _ h: Int, hz: Double?) -> Double? {
            ControlMatch.mode(width: w, height: h, hz: hz, hiDPI: nil, listed: listed, all: all, currentHz: 60)?.refreshRate
        }
        XCTAssertEqual(pick(1920, 1080, hz: nil), 60)
        XCTAssertEqual(pick(1920, 1080, hz: 30), 30)
        XCTAssertEqual(pick(1920, 1080, hz: 59.94), 59.94, "not the listed 60")
        XCTAssertNil(pick(1920, 1080, hz: 120))
        XCTAssertEqual(pick(1024, 768, hz: nil), 50, "not in the menu, at the nearest rate")
        XCTAssertEqual(ControlMatch.mode(width: 1920, height: 1080, hz: 59.94, hiDPI: nil, listed: [], all: all, currentHz: 60)?.refreshRate, 59.94)
    }

    // MARK: Printing

    func testPrintsLists() {
        func text(_ response: ControlResponse) -> String { ControlCLI.text(for: response, to: ControlRequest(command: "x")) }
        XCTAssertEqual(text(ControlResponse(ok: true, setups: [.init(name: "Desk", current: true, automatic: true), .init(name: "Couch", current: false, automatic: false)])),
                       "Desk\t(current, applied on connect)\nCouch")
        XCTAssertEqual(text(ControlResponse(ok: true, setups: [])), "No saved setups.")
        XCTAssertEqual(text(ControlResponse(ok: true, outputs: [.init(name: "TV", uid: "u", current: true)])), "TV\tu\t(current)")
        XCTAssertEqual(text(ControlResponse(ok: true, modes: [.init(width: 1920, height: 1080, hz: 59.9401, hiDPI: true, current: false)])),
                       "1920x1080\t59.94 Hz\t(HiDPI)")
        XCTAssertEqual(text(ControlResponse(ok: true, devices: [.init(name: "iPad", kind: "sidecar", connected: false)])), "iPad\tsidecar")
    }
}
