//
//  main.swift
//
//  DAM's AWDL helper: a LaunchDaemon, so root, that keeps awdl0 down while DAM holds a lease
//  over XPC, and puts it back up when the last lease is given back, runs out or its
//  connection goes. Only DAM, signed by the same team, may connect. It exits when idle;
//  launchd starts it again on DAM's next connection, and at startup, so a marker left by a
//  crash is acted on. It logs to the unified log, subsystem mmmeon.dam.awdl.
//

import Darwin
import Foundation
import os

private let helperID = Bundle.main.bundleIdentifier ?? "mmmeon.dam.awdl"
private let appID = String(helperID.dropLast(".awdl".count))
private let log = Logger(subsystem: helperID, category: "AWDL")

final class HelperService: NSObject, NSXPCListenerDelegate {
    let queue = DispatchQueue(label: helperID + ".enforcement", qos: .userInitiated)
    private let engine: AWDLEnforcement
    private var monitor: InterfaceMonitor?
    private var timer: DispatchSourceTimer?
    private var signals: [DispatchSourceSignal] = []
    private var connections = 0
    private var idleSince = MonotonicTime.now
    private var loggedHolding = false
    private var loggedRevivals = 0
    private var loggedExpiries = 0
    private var loggedError: String?

    /// How long it stays with nothing to do before exiting.
    static let idleExit: TimeInterval = 60

    init(engine: AWDLEnforcement) {
        self.engine = engine
        super.init()
        queue.sync { perform { $0.tick(now: MonotonicTime.now) } }
        do {
            monitor = try InterfaceMonitor(queue: queue) { [weak self] in
                self?.perform { $0.tick(now: MonotonicTime.now) }
            }
        } catch {
            log.error("no interface events, so only the check every second: \(error.localizedDescription, privacy: .public)")
        }
        // What the events miss, and the clock leases run out by.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.perform { $0.tick(now: MonotonicTime.now) }
            self.exitIfIdle()
        }
        timer.resume()
        self.timer = timer
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [weak self] in
                self?.perform { $0.shutdown(now: MonotonicTime.now) }
                exit(0)
            }
            source.resume()
            signals.append(source)
        }
    }

    /// Every call on the engine, on `queue`, logging what changed.
    @discardableResult
    func perform<T>(_ body: (AWDLEnforcement) -> T) -> T {
        let result = body(engine)
        if engine.isHolding != loggedHolding {
            loggedHolding = engine.isHolding
            log.notice("\(self.loggedHolding ? "holding AWDL down" : "let go of AWDL", privacy: .public)")
        }
        if engine.revivals > loggedRevivals {
            log.notice("macOS turned AWDL back on; turned it off again (\(self.engine.revivals, privacy: .public) so far)")
        }
        loggedRevivals = engine.revivals
        if engine.expiredLeases > loggedExpiries {
            log.error("a lease ran out: DAM stopped renewing it")
            loggedExpiries = engine.expiredLeases
        }
        if let error = engine.lastError, error != loggedError { log.error("\(error, privacy: .public)") }
        loggedError = engine.lastError
        if !engine.isIdle || connections > 0 { idleSince = MonotonicTime.now }
        return result
    }

    private func exitIfIdle() {
        guard engine.isIdle, connections == 0, MonotonicTime.now - idleSince > Self.idleExit else { return }
        log.notice("idle; exiting")
        exit(0)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The listener has checked the signature: DAM, by this team.
        let session = HelperSession(service: self)
        connection.exportedInterface = NSXPCInterface(with: AWDLHoldProtocol.self)
        connection.exportedObject = session
        connection.invalidationHandler = { [weak self] in
            self?.queue.async {
                self?.connections -= 1
                self?.perform { $0.disconnect(session.id, now: MonotonicTime.now) }
            }
        }
        queue.async { [weak self] in self?.connections += 1 }
        connection.resume()
        return true
    }
}

final class HelperSession: NSObject, AWDLHoldProtocol {
    let id = UUID()
    private let service: HelperService
    init(service: HelperService) { self.service = service }

    func renew(_ hold: Bool, reply: @escaping (Bool, Int, String?) -> Void) {
        service.queue.async { [self] in
            let result = service.perform { engine -> (Bool, Int, String?) in
                engine.renew(id, hold: hold, now: MonotonicTime.now)
                return (engine.isDown, engine.revivals, engine.lastError)
            }
            reply(result.0, result.1, result.2)
        }
    }
}

guard geteuid() == 0 else {
    log.error("must run as root, from launchd")
    exit(1)
}
guard let requirement = AWDLHoldService.requirement(for: appID) else {
    // Unsigned, or ad hoc: anyone could pass as DAM, so nobody may connect.
    log.error("not signed by a team; not serving")
    exit(1)
}
do {
    let engine = try AWDLEnforcement(driver: AWDLDriver(), journal: RecoveryJournal(directory: "/private/var/db/\(helperID)"))
    let service = HelperService(engine: engine)
    let listener = NSXPCListener(machServiceName: helperID)
    listener.setConnectionCodeSigningRequirement(requirement)
    listener.delegate = service
    listener.resume()
    log.notice("ready for \(appID, privacy: .public)")
    withExtendedLifetime((service, listener)) { RunLoop.current.run() }
} catch {
    log.error("could not start: \(error.localizedDescription, privacy: .public)")
    exit(1)
}
