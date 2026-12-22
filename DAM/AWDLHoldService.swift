//
//  AWDLHoldService.swift
//
//  What DAM and its AWDL helper (DAMAWDLHelper/) share: the helper's name, its XPC interface
//  and how each end checks the other's signature. While DAM streams over Wi-Fi it holds a
//  lease on the helper, which keeps awdl0 (AirDrop's peer-to-peer link) down so the radio
//  stays on the network's channel (docs/root-and-login-window.md).
//

import Foundation
import Security

enum AWDLHoldService {
    /// The helper's identifier: its Mach service, launchd label and signing identifier.
    static func helperID(appID: String) -> String { "\(appID).awdl" }

    /// How long a lease holds AWDL down without being renewed, and how often DAM renews it.
    /// A DAM that stops renewing, frozen or gone, lets AWDL back within this.
    static let leaseDuration: TimeInterval = 10
    static let renewInterval: TimeInterval = 2

    /// The requirement a peer signed as `identifier` by this executable's team meets. Nil when
    /// this executable is unsigned or signed ad hoc: then neither end trusts the other.
    static func requirement(for identifier: String) -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let values = information as? [String: Any],
              let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              identifier.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil
        else { return nil }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }
}

/// The helper's XPC interface.
@objc protocol AWDLHoldProtocol {
    /// With `hold`, keeps AWDL down for `leaseDuration` more seconds; without, lets go of this
    /// connection's lease. Replies whether AWDL is down now, how often macOS has turned it back
    /// on while held, and what went wrong, if anything did.
    func renew(_ hold: Bool, reply: @escaping (_ isDown: Bool, _ revivals: Int, _ error: String?) -> Void)
}
