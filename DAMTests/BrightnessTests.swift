import IOKit.i2c
import XCTest
@testable import DAM

/// Dimming displays, and what is sent to a monitor and when. Nothing here reaches a display.
final class BrightnessTests: XCTestCase {

    // MARK: - Packets

    func testBrightnessPackets() {
        // 0x6E ^ 0x51 ^ 0x84 ^ 0x03 ^ 0x10 ^ 0x00 ^ 0x32 = 0x9A
        XCTAssertEqual(DDC.setBrightness(0.5), [0x51, 0x84, 0x03, 0x10, 0x00, 0x32, 0x9A])
        XCTAssertEqual(Array(DDC.setBrightness(2)[4...5]), [0, 100], "never past full")
        XCTAssertEqual(Array(DDC.setBrightness(-1)[4...5]), [0, 0])
        XCTAssertEqual(Array(DDC.setVCP(DDC.brightness, value: 0x0102)[4...5]), [0x01, 0x02])
    }

    func testOnlyAPortThatListsPlainMessagesIsUsed() {
        XCTAssertTrue(DDC.takesPlainMessages(types: 19), "none, plain and DisplayPort")
        XCTAssertFalse(DDC.takesPlainMessages(types: 0))
        XCTAssertFalse(DDC.takesPlainMessages(types: 1 << UInt32(kIOI2CDDCciReplyTransactionType)))
    }

    // MARK: - Sending

    private final class Port: DDCTransport {
        var sent: [UInt8] = []
        var noted: [Bool] = []
        var isNoted: () -> Bool = { false }
        var answer = kIOReturnSuccess
        let hang = DispatchSemaphore(value: 0)
        var hangs = false

        func send(_ packet: [UInt8]) -> IOReturn {
            noted.append(isNoted())
            if hangs { hang.wait() }
            sent.append(packet[5])
            return answer
        }
    }

    private var folder: URL!
    private var notes: DDCNotes { DDCNotes(folder: folder) }

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private var noted: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []) }

    func testEachSendIsNotedOnDiskWhileItLasts() {
        let port = Port()
        port.isNoted = { [unowned self] in self.noted == ["ddc-sending-tv"] }
        let done = expectation(description: "sent")
        DDCSender(key: "tv", transport: port, notes: notes).set(0.4) { XCTAssertEqual($0, kIOReturnSuccess); done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(port.sent, [40])
        XCTAssertEqual(port.noted, [true])
        XCTAssertEqual(noted, [])
    }

    func testNothingIsSentThatCannotBeNoted() throws {
        // A file where the folder would be.
        try Data().write(to: folder)
        let port = Port()
        let done = expectation(description: "refused")
        DDCSender(key: "tv", transport: port, notes: notes).set(0.4) { XCTAssertEqual($0, kIOReturnNoResources); done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(port.sent, [])
    }

    func testAPortsRefusalIsPassedOnAndTheNextIsStillSent() {
        let port = Port(), done = expectation(description: "both answered")
        done.expectedFulfillmentCount = 2
        port.answer = kIOReturnNoDevice
        let sender = DDCSender(key: "tv", transport: port, notes: notes)
        sender.set(0.1) { answer in
            XCTAssertEqual(answer, kIOReturnNoDevice)
            sender.set(0.2) { _ in done.fulfill() }
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(port.sent, [10, 20])
        XCTAssertEqual(noted, [])
    }

    func testTheMenusSliderFillsItsRow() throws {
        let view = BrightnessSliderView(display: DisplayInfo(id: "tv", name: "tv", isConnected: true, cgDisplayID: 0,
                                                             isMirroring: false, isBuiltIn: false), level: 0.5)
        view.setFrameSize(NSSize(width: 280, height: 26))
        view.layoutSubtreeIfNeeded()
        let slider = try XCTUnwrap(view.subviews.first?.subviews.compactMap { $0 as? NSSlider }.first)
        XCTAssertGreaterThan(slider.frame.width, 150)
        XCTAssertEqual(slider.doubleValue, 0.5)
    }

    func testOnlyTheLatestLevelWaits() {
        let port = Port(), done = expectation(description: "all answered")
        done.expectedFulfillmentCount = 4
        let sender = DDCSender(key: "tv", transport: port, notes: notes)
        for level in [0.1, 0.2, 0.3, 0.9] { sender.set(level) { _ in done.fulfill() } }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(port.sent, [10, 90])
    }

    func testARequestThatNeverReturnsIsTheLast() {
        let port = Port()
        port.hangs = true
        let sender = DDCSender(key: "tv", transport: port, notes: notes, timeout: 0.2)
        let stuck = expectation(description: "stuck"), refused = expectation(description: "refused")
        refused.expectedFulfillmentCount = 2
        sender.onStuck = { stuck.fulfill() }
        for level in [0.1, 0.2] { sender.set(level) { XCTAssertEqual($0, kIOReturnTimeout); refused.fulfill() } }
        wait(for: [stuck, refused], timeout: 2)
        XCTAssertTrue(sender.isStuck)
        sender.set(0.5) { XCTAssertEqual($0, kIOReturnTimeout) }
        // The Mac going down now leaves the note, which the next launch finds, once.
        XCTAssertEqual(notes.takeAll(), ["tv"])
        XCTAssertEqual(notes.takeAll(), [])
        port.hang.signal()
    }

    // MARK: - One switch for all monitors

    private let tv = DisplayInfo(id: "tv", name: "tv", isConnected: true, cgDisplayID: 0xFFFF_FFF0, isMirroring: false, isBuiltIn: false)

    /// Brightness whose monitors are all reached by `port`, and dimmed as `shown`.
    private func brightness(_ port: Port?) -> Brightness {
        let dimmer = dimmer()
        addTeardownBlock { ["on", "stopped", "levels"].forEach { UserDefaults.dam.removeObject(forKey: "\(AppIdentity.shortID).ddc.\($0)") } }
        return Brightness(notes: notes, findPort: { _ in port }, makeDimmer: { _ in dimmer }, isAsleep: { _ in false })
    }

    private func set(_ level: Double, _ brightness: Brightness) -> String? {
        let done = expectation(description: "answered")
        var failure: String?
        brightness.set(level, for: tv) { failure = $0; done.fulfill() }
        wait(for: [done], timeout: 2)
        return failure
    }

    func testMonitorsAreDimmedUnlessDDCIsTurnedOn() {
        let port = Port(), brightness = brightness(port)
        XCTAssertEqual(brightness.method(for: tv), .dimming)
        XCTAssertNil(set(0.5, brightness))
        XCTAssertEqual(port.sent, [])
        brightness.useDDC(true)
        XCTAssertEqual(brightness.method(for: tv), .ddc)
        XCTAssertEqual(brightness.level(of: tv), 0.5, "still dimmed")
        XCTAssertNil(set(0.8, brightness))
        XCTAssertEqual(port.sent, [80])
        XCTAssertEqual(shown, own, "no longer dimmed as well")
        XCTAssertEqual(brightness.level(of: tv), 0.8)
        brightness.useDDC(false)
        XCTAssertEqual(brightness.method(for: tv), .dimming)
    }

    func testAMonitorWithoutAPortIsDimmed() {
        let brightness = brightness(nil)
        brightness.useDDC(true)
        XCTAssertEqual(brightness.method(for: tv), .dimming)
    }

    func testAMonitorThatRefusesIsDimmedUntilConnectedAgain() {
        let port = Port(), brightness = brightness(port)
        port.answer = kIOReturnNotReady
        brightness.useDDC(true)
        XCTAssertNil(set(0.5, brightness), "dimmed to the level asked for")
        XCTAssertTrue(shown.isClose(to: own.scaled(by: 0.575)))
        XCTAssertEqual(brightness.method(for: tv), .dimming)
        XCTAssertNil(set(0.4, brightness))
        XCTAssertEqual(port.sent, [50], "not sent any more")
        XCTAssertTrue(DDCSettings.isOn, "other monitors may take it")
        brightness.forgetAllBut(online: [tv.cgDisplayID])
        XCTAssertEqual(brightness.method(for: tv), .dimming)
        brightness.forgetAllBut(online: [])
        port.answer = kIOReturnSuccess
        XCTAssertNil(set(0.6, brightness))
        XCTAssertEqual(port.sent, [50, 60])
        XCTAssertEqual(shown, own)
    }

    func testOneRefusalAfterOthersWereTakenIsAnError() {
        let port = Port(), brightness = brightness(port)
        brightness.useDDC(true)
        XCTAssertNil(set(0.5, brightness))
        port.answer = kIOReturnNotReady
        XCTAssertEqual(set(0.6, brightness), "its port refused (0xe00002d8)")
        XCTAssertEqual(brightness.method(for: tv), .ddc)
        XCTAssertEqual(brightness.level(of: tv), 0.5)
    }

    func testDDCFoundInUseAtLaunchIsTurnedOffUntilTurnedOnAgain() {
        let brightness = brightness(Port())
        brightness.useDDC(true)
        brightness.stopIfNoted()
        XCTAssertTrue(DDCSettings.isOn, "nothing was being sent")
        XCTAssertTrue(notes.add("tv"))
        brightness.stopIfNoted()
        XCTAssertFalse(DDCSettings.isOn)
        XCTAssertTrue(DDCSettings.wasStopped)
        brightness.useDDC(true)
        XCTAssertFalse(DDCSettings.wasStopped)
    }

    // MARK: - Dimming

    private let own = GammaTables(red: [0, 0.5, 1], green: [0, 0.4, 0.9], blue: [0.1, 0.5, 1])
    private let black = GammaTables(red: [0, 0, 0], green: [0, 0, 0], blue: [0, 0, 0])
    private var shown = GammaTables(red: [], green: [], blue: [])
    private var isBlack = false

    private func dimmer() -> DisplayDimmer {
        shown = own
        return DisplayDimmer(read: { self.shown }, write: { self.shown = $0; return true }, isBlack: { self.isBlack })
    }

    func testDimmingDarkensNeverToBlackAndGoesBack() {
        let dimmer = dimmer()
        XCTAssertTrue(dimmer.set(0))
        XCTAssertTrue(shown.isClose(to: own.scaled(by: DisplayDimmer.floor)))
        XCTAssertTrue(dimmer.set(0.5))
        XCTAssertTrue(shown.isClose(to: own.scaled(by: 0.575)), "from its own tables, not the dimmed ones")
        XCTAssertTrue(dimmer.set(1))
        XCTAssertEqual(shown, own)
    }

    func testDimmingComesBackWhenMacOSPutsTheTablesBack() {
        let dimmer = dimmer()
        _ = dimmer.set(0.5)
        // To another profile's, which are its own from then on.
        let other = own.scaled(by: 0.8)
        shown = other
        dimmer.keep()
        XCTAssertTrue(shown.isClose(to: other.scaled(by: 0.575)))
        _ = dimmer.set(1)
        XCTAssertEqual(shown, other)
        dimmer.keep()
        XCTAssertEqual(shown, other)
    }

    func testABlackedOutDisplayStaysBlackAndIsDimmedOnceLit() {
        let dimmer = dimmer()
        shown = black
        isBlack = true
        XCTAssertTrue(dimmer.set(0.5))
        dimmer.keep()
        XCTAssertEqual(shown, black)
        isBlack = false
        shown = own
        dimmer.keep()
        XCTAssertTrue(shown.isClose(to: own.scaled(by: 0.575)))
    }

    // MARK: - The script command

    func testTheBrightnessCommand() throws {
        func parse(_ words: String...) throws -> ControlRequest { try ControlCLI.request(from: words, environment: [:]) }
        XCTAssertEqual(try parse("display", "brightness", "TV"), ControlRequest(command: "display.brightness", name: "TV"))
        XCTAssertEqual(try parse("display", "brightness", "TV", "60%").percent, 60)
        for words in [["TV", "bright"], ["TV", "101"], ["TV", "-1"], ["TV", "50", "60"]] {
            XCTAssertThrowsError(try ControlCLI.request(from: ["display", "brightness"] + words, environment: [:]), "\(words)")
        }
        XCTAssertFalse(ControlRequest.linkCommands.contains("display.brightness"))
    }
}
