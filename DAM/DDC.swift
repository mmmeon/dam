//
//  DDC.swift
//
//  Sets a monitor's own brightness, by DDC/CI over its video cable. This can go badly wrong: on
//  some Intel Macs a request can hang in the kernel, and WindowServer and the whole Mac with
//  it. So it is used only for monitors the user turned it on for, and only ever sends: the
//  hang came with asking a monitor to reply, which many ports don't support. A note is on disk
//  while anything is being sent; one found at launch means the Mac went down meanwhile, and
//  turns DDC off for that monitor.
//

import CoreGraphics
import Foundation
import IOKit
import IOKit.graphics
import IOKit.i2c
import os.log

private let ddcLog = Logger(subsystem: AppIdentity.bundleID, category: "DDC")

/// DDC/CI packets, for the VESA MCCS "VCP" features.
enum DDC {
    static let brightness: UInt8 = 0x10
    /// The monitor's address on the bus: 0x37, shifted left for writing.
    static let displayAddress: UInt8 = 0x6E
    /// The host's sub-address, which starts every packet sent to a monitor.
    static let hostAddress: UInt8 = 0x51
    /// What nearly every monitor counts its brightness to. Asking it would take a reply.
    static let maximum = 100.0

    /// Set VCP Feature: sub-address, length, opcode 0x03, feature, value, and the checksum, an
    /// XOR of the address with every byte before it.
    static func setVCP(_ code: UInt8, value: UInt16) -> [UInt8] {
        let bytes = [hostAddress, 0x84, 0x03, code, UInt8(value >> 8), UInt8(value & 0xFF)]
        return bytes + [bytes.reduce(displayAddress, ^)]
    }

    static func setBrightness(_ level: Double) -> [UInt8] {
        setVCP(brightness, value: UInt16((min(max(level, 0), 1) * maximum).rounded()))
    }

    /// Whether a port that lists transaction `types`, a bit for each, takes plain messages.
    static func takesPlainMessages(types: UInt32) -> Bool { types & (1 << UInt32(kIOI2CSimpleTransactionType)) != 0 }

    /// What DDC and its settings know a monitor by. Monitors of a model that report no serial
    /// number share one, and none of several connected at once is sent anything.
    static func key(for id: CGDirectDisplayID) -> String {
        String(format: "%08x-%08x-%08x", CGDisplayVendorNumber(id), CGDisplayModelNumber(id), CGDisplaySerialNumber(id))
    }
}

/// Sends packets to one monitor, and never asks for a reply.
protocol DDCTransport: AnyObject {
    /// What IOKit answered: `kIOReturnSuccess` when the port took it, which isn't to say that
    /// the monitor did.
    func send(_ packet: [UInt8]) -> IOReturn
}

#if arch(arm64)

/// DDC on Apple silicon, through the monitor's AV service. IOAVService is private API in
/// IOKit, so it is looked up at run time.
final class DDCPort: DDCTransport {
    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias Write = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
    private static let create = symbol("IOAVServiceCreateWithService", as: Create.self)
    private static let write = symbol("IOAVServiceWriteI2C", as: Write.self)

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let iokit, let pointer = dlsym(iokit, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }

    private let service: CFTypeRef

    /// Nil when no one port is the monitor's. Finding it sends nothing.
    init?(display id: CGDirectDisplayID) {
        guard let create = Self.create, Self.write != nil else { return nil }
        let framebuffers = DisplayRegistry.framebuffersWithAVServices().filter { $0.avService != 0 }
        guard let index = DisplayRegistry.uniqueMatch(vendor: CGDisplayVendorNumber(id), product: CGDisplayModelNumber(id),
                                                      serial: CGDisplaySerialNumber(id), in: framebuffers.map(\.attributes)),
              let service = create(kCFAllocatorDefault, framebuffers[index].avService)?.takeRetainedValue()
        else { return nil }
        self.service = service
    }

    func send(_ packet: [UInt8]) -> IOReturn {
        guard let write = Self.write else { return kIOReturnUnsupported }
        // The service takes the host's sub-address on its own, not in the packet.
        var body = Array(packet.dropFirst())
        return body.withUnsafeMutableBytes {
            write(service, UInt32(DDC.displayAddress >> 1), UInt32(DDC.hostAddress), $0.baseAddress!, UInt32($0.count))
        }
    }
}

#else

/// DDC on Intel Macs, through the I2C bus of the monitor's framebuffer.
final class DDCPort: DDCTransport {
    private let interface: io_service_t

    /// Nil when no one port is the monitor's, or the port doesn't list plain messages. Finding
    /// it reads the registry and sends nothing.
    init?(display id: CGDirectDisplayID) {
        let vendor = CGDisplayVendorNumber(id), product = CGDisplayModelNumber(id), serial = CGDisplaySerialNumber(id)
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var framebuffers: [io_service_t] = []
        defer { framebuffers.forEach { IOObjectRelease($0) } }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let info = IODisplayCreateInfoDictionary(service, IOOptionBits(kIODisplayOnlyPreferredName))?
                .takeRetainedValue() as? [String: Any] else { continue }
            let number = { (key: String) in (info[key] as? NSNumber)?.uint32Value ?? 0 }
            guard number(kDisplayVendorID) == vendor, number(kDisplayProductID) == product,
                  serial == 0 || number(kDisplaySerialNumber) == serial else { continue }
            var parent: io_service_t = 0
            if IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS { framebuffers.append(parent) }
        }
        var found: io_service_t = 0
        guard framebuffers.count == 1, IOFBCopyI2CInterfaceForBus(framebuffers[0], 0, &found) == KERN_SUCCESS else { return nil }
        let types = IORegistryEntryCreateCFProperty(found, kIOI2CTransactionTypesKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber
        guard DDC.takesPlainMessages(types: types?.uint32Value ?? 0) else {
            ddcLog.debug("display \(id): its port lists transaction types \(types?.uint32Value ?? 0), not plain messages")
            IOObjectRelease(found)
            return nil
        }
        interface = found
    }

    deinit { IOObjectRelease(interface) }

    func send(_ packet: [UInt8]) -> IOReturn {
        var connect: IOI2CConnectRef?
        let opened = IOI2CInterfaceOpen(interface, 0, &connect)
        guard opened == kIOReturnSuccess, let connect else { return opened == kIOReturnSuccess ? kIOReturnNotOpen : opened }
        defer { IOI2CInterfaceClose(connect, 0) }
        var request = IOI2CRequest()
        request.sendAddress = UInt32(DDC.displayAddress)
        request.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
        request.replyTransactionType = IOOptionBits(kIOI2CNoTransactionType)
        var packet = packet
        return packet.withUnsafeMutableBytes {
            request.sendBuffer = vm_address_t(bitPattern: $0.baseAddress)
            request.sendBytes = UInt32($0.count)
            let asked = IOI2CSendRequest(connect, 0, &request)
            return asked == kIOReturnSuccess ? request.result : asked
        }
    }
}

#endif

/// The notes on disk of the monitors something is being sent to.
struct DDCNotes {
    var folder: URL = ControlSocketPath.defaultURL.deletingLastPathComponent()
    private static let prefix = "ddc-sending-"

    private func url(_ key: String) -> URL { folder.appendingPathComponent(Self.prefix + key) }

    /// Notes `key`, down to the disk itself, as a Mac that hangs writes nothing more; false
    /// when it couldn't, and then nothing is to be sent.
    func add(_ key: String) -> Bool {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(url(key).path, O_WRONLY | O_CREAT, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return fcntl(fd, F_FULLFSYNC) != -1 || fsync(fd) == 0
    }

    func remove(_ key: String) { try? FileManager.default.removeItem(at: url(key)) }

    /// The monitors noted, whose notes are then gone: at launch, those the Mac went down with.
    func takeAll() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let keys = files.filter { $0.hasPrefix(Self.prefix) }.map { String($0.dropFirst(Self.prefix.count)) }
        keys.forEach(remove)
        return keys
    }
}

/// Sets one monitor's brightness, on a queue of its own as a request can take a tenth of a
/// second, or never return. Of the levels asked for while one is being sent only the latest is.
final class DDCSender {
    /// Called when a request hasn't returned in time. Nothing more is sent.
    var onStuck: (() -> Void)?
    private(set) var isStuck = false

    private let key: String
    private let notes: DDCNotes
    private let transport: DDCTransport
    private let timeout: TimeInterval
    private let queue: DispatchQueue
    private var next: (level: Double, completions: [(IOReturn) -> Void])?
    private var isSending = false

    init(key: String, transport: DDCTransport, notes: DDCNotes = DDCNotes(), timeout: TimeInterval = 3) {
        self.key = key
        self.transport = transport
        self.notes = notes
        self.timeout = timeout
        queue = DispatchQueue(label: "\(AppIdentity.bundleID).ddc.\(key)", qos: .userInitiated)
    }

    /// `completion` gets what the monitor's port answered.
    func set(_ level: Double, completion: ((IOReturn) -> Void)? = nil) {
        guard !isStuck else { completion?(kIOReturnTimeout); return }
        next = (level, (next?.completions ?? []) + [completion].compactMap { $0 })
        if !isSending { sendNext() }
    }

    private func sendNext() {
        guard let (level, completions) = next else { return }
        next = nil
        isSending = true
        var isOver = false
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard !isOver, let self else { return }
            isOver = true
            self.isStuck = true
            ddcLog.error("\(self.key, privacy: .public): a request didn't return; sending no more")
            (completions + (self.next?.completions ?? [])).forEach { $0(kIOReturnTimeout) }
            self.next = nil
            self.onStuck?()
        }
        queue.async { [key, notes, transport] in
            // What can't be noted isn't sent.
            let answer = notes.add(key) ? transport.send(DDC.setBrightness(level)) : kIOReturnNoResources
            // DDC/CI asks for a pause between commands.
            usleep(50_000)
            notes.remove(key)
            DispatchQueue.main.async {
                guard !isOver else { return }
                isOver = true
                if answer != kIOReturnSuccess {
                    ddcLog.error("\(key, privacy: .public): refused, \(String(format: "0x%08x", answer), privacy: .public)")
                }
                self.isSending = false
                completions.forEach { $0(answer) }
                self.sendNext()
            }
        }
    }
}
