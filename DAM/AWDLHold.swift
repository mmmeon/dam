//
//  AWDLHold.swift
//
//  Keeps AirDrop's peer-to-peer Wi-Fi (AWDL) off while DAM streams over Wi-Fi, through its
//  AWDL helper (DAMAWDLHelper/), a LaunchDaemon it installs with the administrator dialog.
//  AWDL takes the Wi-Fi radio to other channels to look for nearby Apple devices, and while
//  it is away a stream's frames wait: measured with the iPad on 2026-12-22, a stream lagging
//  50–214 ms with 2–4 stalls every 5 s ran at 30 ms with none once AWDL was held off.
//  Holding it off breaks AirDrop, wireless Sidecar, Universal Control and AirPlay to nearby
//  devices until the stream ends, so it is a setting, off at first, and it never holds while
//  wireless Sidecar is in use.
//

import Foundation
import Network
import os

private let awLog = Logger(subsystem: AppIdentity.bundleID, category: "AWDL")

final class AWDLHold {
    static let shared = AWDLHold()

    // MARK: Setting

    private static let enabledKey = "\(AppIdentity.shortID).awdl.holdWhileStreaming"

    /// Whether to hold AWDL off while streaming over Wi-Fi.
    static var isEnabled: Bool {
        get { UserDefaults.dam.bool(forKey: enabledKey) }
        set { UserDefaults.dam.set(newValue, forKey: enabledKey); shared.evaluate() }
    }

    // MARK: State

    /// Whether DAM streams over Wi-Fi now, by the rule the app gives.
    var streamsOverWiFi: () -> Bool = { false }
    /// Whether wireless Sidecar is in use, which needs AWDL.
    var sidecarOverWiFi: () -> Bool = { false }
    var onChange: (() -> Void)?

    private(set) var isHolding = false
    /// Whether AWDL was down at the last renewal.
    private(set) var isDown = false
    /// Times macOS turned AWDL back on during this hold, each undone by the helper.
    private(set) var revivals = 0
    private(set) var lastError: String?

    private var connection: NSXPCConnection?
    private var timer: Timer?
    private var wifiUp = false
    private let path = NWPathMonitor(requiredInterfaceType: .wifi)

    private init() {}

    /// Starts checking, every `renewInterval` and when asked, whether to hold.
    func start() {
        guard timer == nil else { return }
        path.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                self?.wifiUp = path.status == .satisfied
                self?.evaluate()
            }
        }
        path.start(queue: .main)
        timer = Timer.scheduledTimer(withTimeInterval: AWDLHoldService.renewInterval, repeats: true) { [weak self] _ in
            self?.evaluate()
        }
    }

    /// Lets go of AWDL, as DAM quits.
    func stop() {
        timer?.invalidate()
        timer = nil
        path.cancel()
        release()
    }

    /// Why it holds or doesn't, for Settings.
    var status: String {
        if !Self.isEnabled { return "Off" }
        switch Self.installStatus() {
        case .notInstalled: return "Needs its helper"
        case .needsUpdate: return "Its helper needs an update"
        case .current: break
        }
        if let lastError { return "Not holding: \(lastError)" }
        if isHolding {
            return "AirDrop off while streaming" + (revivals > 0 ? " · macOS turned it on \(Self.times(revivals)), undone" : "")
        }
        if sidecarOverWiFi() && streamsOverWiFi() { return "Not holding: wireless Sidecar is in use" }
        return "Ready · holds while a stream goes over Wi-Fi"
    }

    private static func times(_ n: Int) -> String { n == 1 ? "once" : "\(n) times" }

    /// Holds or lets go, as things stand now.
    func evaluate() {
        let wanted = Self.isEnabled && wifiUp && streamsOverWiFi() && !sidecarOverWiFi()
            && Self.installStatus() == .current
        if wanted { renew() } else if isHolding || connection != nil { release() }
    }

    private func renew() {
        let connection = self.connection ?? connect()
        guard let connection else { return }
        let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.connection === connection else { return }
                self.failed(error.localizedDescription)
            }
        } as? AWDLHoldProtocol
        proxy?.renew(true) { [weak self] isDown, revivals, error in
            DispatchQueue.main.async {
                guard let self, self.connection === connection else { return }
                let changed = !self.isHolding || self.isDown != isDown || self.revivals != revivals || self.lastError != error
                if !self.isHolding { awLog.notice("holding AWDL off while streaming over Wi-Fi") }
                self.isHolding = true
                self.isDown = isDown
                self.revivals = revivals
                self.lastError = error
                if changed { self.onChange?() }
            }
        }
    }

    private func release() {
        guard let connection else { return }
        (connection.remoteObjectProxy as? AWDLHoldProtocol)?.renew(false) { _, _, _ in }
        // Closing the connection lets go too, should the message above not arrive.
        connection.invalidate()
        self.connection = nil
        let changed = isHolding || lastError != nil
        if isHolding { awLog.notice("let go of AWDL") }
        isHolding = false
        isDown = false
        revivals = 0
        lastError = nil
        if changed { onChange?() }
    }

    private func connect() -> NSXPCConnection? {
        guard let requirement = AWDLHoldService.requirement(for: Self.helperID) else {
            failed("DAM isn't signed by a team, so its helper won't trust it")
            return nil
        }
        let connection = NSXPCConnection(machServiceName: Self.helperID, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: AWDLHoldProtocol.self)
        connection.setCodeSigningRequirement(requirement)
        connection.invalidationHandler = { [weak self, weak connection] in
            DispatchQueue.main.async {
                guard let self, let connection, self.connection === connection else { return }
                self.connection = nil
                self.failed("its helper went away")
            }
        }
        connection.resume()
        self.connection = connection
        return connection
    }

    private func failed(_ reason: String) {
        awLog.error("\(reason, privacy: .public)")
        connection?.invalidate()
        connection = nil
        let changed = lastError != reason || isHolding
        isHolding = false
        isDown = false
        lastError = reason
        if changed { onChange?() }
    }

    // MARK: Installing

    static let helperID = AWDLHoldService.helperID(appID: AppIdentity.bundleID)
    static let installedHelper = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/\(helperID)")
    static let launchDaemon = URL(fileURLWithPath: "/Library/LaunchDaemons/\(helperID).plist")

    /// The helper DAM carries, next to its own executable.
    static var bundledHelper: URL? {
        Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("DAMAWDLHelper")
    }

    enum InstallStatus { case notInstalled, needsUpdate, current }

    static func installStatus() -> InstallStatus {
        let fm = FileManager.default
        guard fm.fileExists(atPath: launchDaemon.path), fm.fileExists(atPath: installedHelper.path) else { return .notInstalled }
        guard let bundled = bundledHelper, fm.contentsEqual(atPath: bundled.path, andPath: installedHelper.path) else {
            return .needsUpdate
        }
        return .current
    }

    /// The LaunchDaemon: started on DAM's connection and at startup, so a hold a crash left
    /// is put back; started again after a crash, not after it exits idle.
    static func launchDaemonPlist(helper: URL = installedHelper) -> Data {
        let plist: [String: Any] = [
            "Label": helperID,
            "ProgramArguments": [helper.path],
            "MachServices": [helperID: true],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)) ?? Data()
    }

    static func installScript(staging: URL) -> String {
        let q = LoginAgentInstaller.quoted
        return [
            "set -e",
            // Stopping the old helper puts AWDL back up first.
            "launchctl bootout system/\(helperID) 2>/dev/null || true",
            "mkdir -p \(q(installedHelper.deletingLastPathComponent().path))",
            "install -o root -g wheel -m 755 \(q(staging.appendingPathComponent("DAMAWDLHelper").path)) \(q(installedHelper.path))",
            "install -o root -g wheel -m 644 \(q(staging.appendingPathComponent("daemon.plist").path)) \(q(launchDaemon.path))",
            "launchctl bootstrap system \(q(launchDaemon.path))",
        ].joined(separator: "\n")
    }

    static var uninstallScript: String {
        let q = LoginAgentInstaller.quoted
        return [
            "launchctl bootout system/\(helperID) 2>/dev/null || true",
            "rm -f \(q(launchDaemon.path)) \(q(installedHelper.path))",
            "rm -rf \(q("/private/var/db/\(helperID)"))",
        ].joined(separator: "\n")
    }

    /// Installs or updates the helper; `done` gets nil, or why not, on the main queue.
    static func install(done: @escaping (String?) -> Void) {
        guard let bundled = bundledHelper, FileManager.default.isExecutableFile(atPath: bundled.path) else {
            return done("DAM's copy of its AWDL helper is missing")
        }
        let staging: URL
        do {
            staging = try LoginAgentInstaller.makeStaging()
            try FileManager.default.copyItem(at: bundled, to: staging.appendingPathComponent("DAMAWDLHelper"))
            try launchDaemonPlist().write(to: staging.appendingPathComponent("daemon.plist"))
        } catch {
            return done(error.localizedDescription)
        }
        shared.release()
        LoginAgentInstaller.runAsRoot(installScript(staging: staging),
                                      prompt: "DAM wants to keep AirDrop's Wi-Fi off while it streams over Wi-Fi.") { error in
            try? FileManager.default.removeItem(at: staging)
            if error == nil { awLog.notice("helper installed") }
            shared.evaluate()
            shared.onChange?()
            done(error)
        }
    }

    static func uninstall(done: @escaping (String?) -> Void) {
        shared.release()
        LoginAgentInstaller.runAsRoot(uninstallScript, prompt: "DAM wants to remove its AWDL helper.") { error in
            if error == nil { awLog.notice("helper uninstalled") }
            shared.onChange?()
            done(error)
        }
    }
}
