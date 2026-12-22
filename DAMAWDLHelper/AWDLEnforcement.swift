//
//  AWDLEnforcement.swift
//
//  Holds awdl0 down while any lease is live and puts it back up after, with a marker on disk
//  so a crash can't leave it down. Adapted from Stop Stutter (SystemAWDLDriver.swift,
//  InterfaceMonitor.swift, RecoveryJournal.swift, EnforcementEngine.swift):
//  https://github.com/burakgon/stop-stutter
//
//  MIT License
//
//  Copyright (c) 2026 Ali Burak Goncu
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

import Darwin
import Foundation

enum InterfaceState { case up, down, unavailable }

enum AWDLError: LocalizedError {
    case interfaceMissing, verificationFailed, restoreFailed, invalidJournal
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .interfaceMissing: return "this Mac has no awdl0 interface now"
        case .verificationFailed: return "macOS turned AWDL back on while it was being turned off; trying again"
        case .restoreFailed: return "AWDL could not be turned back on yet; trying again"
        case .invalidJournal: return "the recovery folder has unsafe ownership or permissions"
        case .failed(let message): return message
        }
    }

    static func errno() -> AWDLError { .failed(String(cString: strerror(Darwin.errno))) }
}

/// Seconds that count through sleep and ignore clock changes.
enum MonotonicTime {
    static var now: TimeInterval {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(mach_continuous_time()) * Double(info.numer) / Double(info.denom) / 1_000_000_000
    }
}

/// awdl0's IFF_UP flag, through the ioctls `ifconfig awdl0 up|down` uses, without a fork.
struct AWDLDriver {
    static let interface = "awdl0"
    // <sys/sockio.h> defines these with _IOWR/_IOW, which Swift doesn't import.
    private static let getFlags: UInt = 0xC020_6911 // _IOWR('i', 17, struct ifreq)
    private static let setFlags: UInt = 0x8020_6910 // _IOW('i', 16, struct ifreq)

    func state() throws -> InterfaceState {
        try withRequest { socket, request in
            guard ioctl(socket, Self.getFlags, &request) == 0 else {
                if errno == ENXIO { return .unavailable }
                throw AWDLError.errno()
            }
            return request.ifr_ifru.ifru_flags & Int16(IFF_UP) != 0 ? .up : .down
        }
    }

    func setUp(_ up: Bool) throws {
        try withRequest { socket, request in
            guard ioctl(socket, Self.getFlags, &request) == 0 else {
                throw errno == ENXIO ? AWDLError.interfaceMissing : AWDLError.errno()
            }
            if up { request.ifr_ifru.ifru_flags |= Int16(IFF_UP) } else { request.ifr_ifru.ifru_flags &= ~Int16(IFF_UP) }
            guard ioctl(socket, Self.setFlags, &request) == 0 else { throw AWDLError.errno() }
        }
    }

    private func withRequest<T>(_ body: (Int32, inout ifreq) throws -> T) throws -> T {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard socket >= 0 else { throw AWDLError.errno() }
        defer { close(socket) }
        var request = ifreq()
        withUnsafeMutableBytes(of: &request.ifr_name) { name in
            name.copyBytes(from: Self.interface.utf8.prefix(name.count - 1))
        }
        return try body(socket, &request)
    }
}

/// Calls `handler` on `queue` soon after any interface's IFF_UP changes, as the kernel reports
/// on a routing socket (RTM_IFINFO), so a revival of AWDL is undone within milliseconds.
/// Bursts are coalesced and calls kept `minimumInterval` apart, so a daemon turning it back on
/// again and again can't make a busy loop.
final class InterfaceMonitor {
    private let queue: DispatchQueue
    private let minimumInterval: TimeInterval
    private let handler: () -> Void
    private let socket: Int32
    private let source: DispatchSourceRead
    private var lastRun = -TimeInterval.infinity
    private var scheduled = false

    init(queue: DispatchQueue, minimumInterval: TimeInterval = 0.02, handler: @escaping () -> Void) throws {
        let socket = Darwin.socket(PF_ROUTE, SOCK_RAW, AF_UNSPEC)
        guard socket >= 0 else { throw AWDLError.errno() }
        guard fcntl(socket, F_SETFL, fcntl(socket, F_GETFL) | O_NONBLOCK) == 0 else {
            let error = AWDLError.errno()
            close(socket)
            throw error
        }
        self.queue = queue
        self.minimumInterval = minimumInterval
        self.handler = handler
        self.socket = socket
        source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { close(socket) }
        source.resume()
    }

    deinit { source.cancel() }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var changed = false
        while true {
            let count = read(socket, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                if errno == ENOBUFS { changed = true; continue } // Messages were dropped: check anyway.
                break
            }
            if count == 0 { break }
            // Each routing message starts with its length (2 bytes), version (1) and type (1).
            if count > 3 && Int32(buffer[3]) == RTM_IFINFO { changed = true }
        }
        if changed { schedule() }
    }

    private func schedule() {
        guard !scheduled else { return }
        let delay = lastRun + minimumInterval - MonotonicTime.now
        guard delay > 0 else { return run() }
        scheduled = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.scheduled = false
            self?.run()
        }
    }

    private func run() {
        lastRun = MonotonicTime.now
        handler()
    }
}

/// A marker, written before AWDL is first taken down and removed only once it is verified back
/// up, so the helper starting again after a crash knows to put it back.
final class RecoveryJournal {
    private let directory: String
    private var marker: String { directory + "/restore-awdl" }

    init(directory: String) throws {
        self.directory = directory
        if mkdir(directory, 0o700) != 0 && errno != EEXIST { throw AWDLError.errno() }
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == 0,
              info.st_mode & 0o077 == 0 else { throw AWDLError.invalidJournal }
    }

    func needsRestore() throws -> Bool {
        var info = stat()
        if lstat(marker, &info) != 0 {
            if errno == ENOENT { return false }
            throw AWDLError.errno()
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == 0, info.st_mode & 0o077 == 0 else {
            throw AWDLError.invalidJournal
        }
        return true
    }

    func markForRestore() throws {
        if try needsRestore() { return }
        let fd = open(marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw AWDLError.errno() }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw AWDLError.errno() }
        try syncDirectory()
    }

    func clear() throws {
        if unlink(marker) != 0 && errno != ENOENT { throw AWDLError.errno() }
        try syncDirectory()
    }

    private func syncDirectory() throws {
        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw AWDLError.errno() }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw AWDLError.errno() }
    }
}

/// The leases and what they ask of AWDL. Every method runs on one serial queue.
final class AWDLEnforcement {
    private let driver: AWDLDriver
    private let journal: RecoveryJournal
    private var leases: [UUID: TimeInterval] = [:]
    /// Whether AWDL is DAM's to put back: taken down by it, or owed from before a crash.
    private var managing: Bool
    private(set) var lastError: String?
    /// Times macOS turned AWDL back on while it was held; from 0 each time holding starts.
    private(set) var revivals = 0
    /// Leases that ran out without being renewed or given back.
    private(set) var expiredLeases = 0

    init(driver: AWDLDriver, journal: RecoveryJournal) throws {
        self.driver = driver
        self.journal = journal
        managing = try journal.needsRestore()
    }

    /// No lease and nothing owed: the helper can exit without leaving AWDL down.
    var isIdle: Bool { leases.isEmpty && !managing }
    var isHolding: Bool { !leases.isEmpty }

    func renew(_ id: UUID, hold: Bool, now: TimeInterval) {
        if hold { leases[id] = now + AWDLHoldService.leaseDuration } else { leases.removeValue(forKey: id) }
        // A renewal enforces too, so its reply never reports a revival not yet undone.
        reconcile(now: now)
    }

    func disconnect(_ id: UUID, now: TimeInterval) {
        leases.removeValue(forKey: id)
        reconcile(now: now)
    }

    /// On every interface event and every second.
    func tick(now: TimeInterval) { reconcile(now: now) }

    func shutdown(now: TimeInterval) {
        leases.removeAll()
        reconcile(now: now)
    }

    var isDown: Bool { (try? driver.state()) == .down }

    private func reconcile(now: TimeInterval) {
        let live = leases.filter { $0.value > now }
        expiredLeases += leases.count - live.count
        leases = live
        do {
            let current = try driver.state()
            if !leases.isEmpty {
                guard current != .unavailable else { throw AWDLError.interfaceMissing }
                if !managing {
                    try journal.markForRestore()
                    managing = true
                } else if current == .up {
                    revivals += 1
                }
                if current == .up { try holdDown() }
            } else if managing {
                if current != .up {
                    try driver.setUp(true)
                    guard try driver.state() == .up else { throw AWDLError.restoreFailed }
                }
                try journal.clear()
                managing = false
                revivals = 0
            }
            lastError = nil
        } catch {
            // Still DAM's to put back: tried again on the next event or tick.
            lastError = error.localizedDescription
        }
    }

    /// Writes only when AWDL is up: each write makes the kernel tell the Wi-Fi daemons of a
    /// change, even when nothing changed. More tries cover macOS turning it on mid-check.
    private func holdDown() throws {
        for _ in 0..<3 {
            try driver.setUp(false)
            if try driver.state() == .down { return }
        }
        throw AWDLError.verificationFailed
    }
}
