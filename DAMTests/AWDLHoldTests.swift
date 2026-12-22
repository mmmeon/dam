import XCTest
@testable import DAM

final class AWDLHoldTests: XCTestCase {
    func testHelperIDFollowsTheApp() {
        XCTAssertEqual(AWDLHoldService.helperID(appID: "mmmeon.dam"), "mmmeon.dam.awdl")
    }

    func testRequirementNamesTheIdentifierAndTeamOrNothing() {
        // The test host may be signed by a team or ad hoc; either way no identifier can inject.
        XCTAssertNil(AWDLHoldService.requirement(for: "x\" or anchor apple"))
        if let requirement = AWDLHoldService.requirement(for: "mmmeon.dam.awdl") {
            XCTAssertTrue(requirement.hasPrefix("anchor apple generic and identifier \"mmmeon.dam.awdl\""))
            XCTAssertTrue(requirement.contains("certificate leaf[subject.OU] = \""))
        }
    }

    func testLaunchDaemonServesItsMachNameAndRestartsOnlyAfterACrash() throws {
        let data = AWDLHold.launchDaemonPlist(helper: URL(fileURLWithPath: "/tmp/h"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["Label"] as? String, AWDLHold.helperID)
        XCTAssertEqual(plist["ProgramArguments"] as? [String], ["/tmp/h"])
        XCTAssertEqual((plist["MachServices"] as? [String: Bool])?[AWDLHold.helperID], true)
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual((plist["KeepAlive"] as? [String: Bool])?["SuccessfulExit"], false)
    }

    func testInstallStopsTheOldHelperFirstAndUninstallRemovesEverything() {
        let script = AWDLHold.installScript(staging: URL(fileURLWithPath: "/tmp/it's"))
        let lines = script.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "set -e")
        XCTAssertTrue(lines[1].hasPrefix("launchctl bootout system/\(AWDLHold.helperID)"))
        XCTAssertTrue(lines.last!.hasPrefix("launchctl bootstrap system"))
        XCTAssertTrue(script.contains("'/tmp/it'\\''s/DAMAWDLHelper'"))
        XCTAssertTrue(AWDLHold.uninstallScript.contains("rm -rf '/private/var/db/\(AWDLHold.helperID)'"))
    }
}
