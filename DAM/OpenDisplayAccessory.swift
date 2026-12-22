//
//  OpenDisplayAccessory.swift
//  DAM
//
//  Android receivers on a cable, through Android Open Accessory (AOA), as PROTOCOL.md
//  section 2 describes it: DAM asks the phone to become an accessory (GET_PROTOCOL,
//  SEND_STRING with OpenDisplay's identity, START), the phone comes back on the bus as
//  Google's accessory device and opens the receiver app, and the accessory interface's
//  bulk pair then carries the same byte stream a TCP connection does. No network, adb or
//  developer settings are involved. Written from the protocol document alone.
//
//  Rules from the spec kept here:
//  - Only devices that look like Android are asked: an adb interface (FF/42/01) or an
//    interface named MTP, or a serial that answered before. A USB Ethernet chip common in
//    docks drops its link on GET_PROTOCOL. A stall is final for that attachment.
//  - One attachment is one session: a session ends by resetting the device, which returns
//    it to its normal mode, and each dial starts with a fresh handshake.
//  - The receiver reads 16 KB at a time; DAM follows every write that is a multiple of the
//    endpoint's packet size with a zero-length packet.
//

import Foundation
import IOKit
import IOUSBHost

enum AndroidAccessory {
    static let googleVendor = 0x18D1
    /// Accessory, and accessory with adb.
    static let accessoryProducts: Set<Int> = [0x2D00, 0x2D01]
    /// Manufacturer, model, description, version, URI and serial, by string index. The
    /// first two must match the receiver's accessory filter.
    static let identity = ["OpenDisplay", "OpenDisplay Receiver", "Second display over USB", "1",
                           "https://opendisplay.app", "1"]

    static let getProtocol: UInt8 = 51
    static let sendString: UInt8 = 52
    static let start: UInt8 = 53

    /// What the receiver reads at a time, and so what DAM reads at a time too.
    static let readSize = 16 * 1024

    /// An Android device on a cable that may carry a receiver.
    struct Device: Equatable {
        let serial: String
        /// Whether it is in accessory mode now (a session's, or one left over).
        let isAccessory: Bool
    }

    /// One USB interface as the registry describes it.
    struct Interface: Equatable {
        let interfaceClass: Int
        let subclass: Int
        let `protocol`: Int
        let name: String?
    }

    enum AccessoryError: LocalizedError {
        case notOnCable
        case notAndroid
        case noAccessory
        case noInterface
        case usb(String)

        var errorDescription: String? {
            switch self {
            case .notOnCable: return "it is no longer on the cable"
            case .notAndroid: return "the device on the cable doesn't take Android accessories"
            case .noAccessory: return "the phone didn't come back as an accessory"
            case .noInterface: return "the accessory has no interface to stream over"
            case .usb(let why): return "USB: \(why)"
            }
        }
    }

    static func isAccessory(vendor: Int, product: Int) -> Bool {
        vendor == googleVendor && accessoryProducts.contains(product)
    }

    /// Whether a device with these interfaces exposes an Android USB function, and so may be
    /// asked for accessory mode: adb, or an interface named MTP (06/01/01, or FF/FF/00 on
    /// older kernels). A camera is 06/01/01 too, but its interface isn't named MTP.
    static func looksLikeAndroid(_ interfaces: [Interface]) -> Bool {
        interfaces.contains { interface in
            if (interface.interfaceClass, interface.subclass, interface.protocol) == (0xFF, 0x42, 0x01) { return true }
            return interface.name?.range(of: "MTP", options: .caseInsensitive) != nil
        }
    }

    // MARK: Serials that answered

    private static let answeredKey = "\(AppIdentity.shortID).opendisplay.androidSerials"

    /// Serials that answered GET_PROTOCOL once, which may be asked whatever they expose
    /// (a phone set to charge only shows no adb or MTP interface).
    static var answered: Set<String> {
        get { Set(UserDefaults.dam.stringArray(forKey: answeredKey) ?? []) }
        set { UserDefaults.dam.set(newValue.sorted(), forKey: answeredKey) }
    }

    /// Attachments (registry entry IDs) that stalled GET_PROTOCOL: never asked again.
    private static let lock = NSLock()
    private static var refusedEntries: Set<UInt64> = []

    static func refused(_ entry: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return refusedEntries.contains(entry)
    }

    private static func refuse(_ entry: UInt64) {
        lock.lock()
        refusedEntries.insert(entry)
        lock.unlock()
    }

    // MARK: The registry

    /// A USB device in the registry, retained until `release`.
    fileprivate struct Service {
        let service: io_service_t
        let entry: UInt64
        let vendor: Int
        let product: Int
        let serial: String?

        var isAccessory: Bool { AndroidAccessory.isAccessory(vendor: vendor, product: product) }
        func release() { IOObjectRelease(service) }
    }

    private static func number(_ service: io_registry_entry_t, _ key: String) -> Int? {
        (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber)?.intValue
    }

    private static func string(_ service: io_registry_entry_t, _ keys: String...) -> String? {
        for key in keys {
            if let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String, !value.isEmpty { return value }
        }
        return nil
    }

    /// Every USB device now, each retained: the caller releases them.
    fileprivate static func services() -> [Service] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator)
                == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var out: [Service] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            var entry: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(service, &entry)
            out.append(Service(service: service, entry: entry,
                               vendor: number(service, "idVendor") ?? 0, product: number(service, "idProduct") ?? 0,
                               serial: string(service, "USB Serial Number", "kUSBSerialNumberString")))
        }
        return out
    }

    /// The interfaces published under `device`, each retained: the caller releases them.
    private static func interfaceServices(of device: io_service_t) -> [io_service_t] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(device, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively),
                                            &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var out: [io_service_t] = []
        while case let child = IOIteratorNext(iterator), child != 0 {
            if IOObjectConformsTo(child, "IOUSBHostInterface") != 0 { out.append(child) } else { IOObjectRelease(child) }
        }
        return out
    }

    private static func interfaces(of device: io_service_t) -> [Interface] {
        interfaceServices(of: device).map { child in
            defer { IOObjectRelease(child) }
            return Interface(interfaceClass: number(child, "bInterfaceClass") ?? -1,
                             subclass: number(child, "bInterfaceSubClass") ?? -1,
                             protocol: number(child, "bInterfaceProtocol") ?? -1,
                             name: string(child, "kUSBString", "USB Interface Name"))
        }
    }

    /// The Android devices on the cables now: those in accessory mode, those that look like
    /// Android, and those that answered before, unless their attachment stalled.
    static func devices() -> [Device] {
        let known = answered
        var bySerial: [String: Device] = [:]
        for service in services() {
            defer { service.release() }
            guard let serial = service.serial, !refused(service.entry) else { continue }
            if service.isAccessory {
                bySerial[serial] = Device(serial: serial, isAccessory: true)
            } else if known.contains(serial) || looksLikeAndroid(interfaces(of: service.service)) {
                if bySerial[serial] == nil { bySerial[serial] = Device(serial: serial, isAccessory: false) }
            }
        }
        return bySerial.values.sorted { $0.serial < $1.serial }
    }

    // MARK: The handshake

    private static func request(_ type: UInt8, _ code: UInt8, index: UInt16 = 0, length: UInt16 = 0) -> IOUSBDeviceRequest {
        IOUSBDeviceRequest(bmRequestType: type, bRequest: code, wValue: 0, wIndex: index, wLength: length)
    }

    /// Asks `service` to become an accessory. A device that stalls or says protocol 0 is
    /// refused for this attachment.
    private static func handshake(_ service: Service) throws {
        let device: IOUSBHostDevice
        do {
            device = try IOUSBHostDevice(__ioService: service.service, options: [], queue: nil, interestHandler: nil)
        } catch {
            throw AccessoryError.usb("can't open the device: \(error.localizedDescription)")
        }
        defer { device.destroy() }
        let answer = NSMutableData(length: 2)!
        var count = 0
        do {
            // Device to host, vendor, device.
            try device.__send(request(0xC0, getProtocol, length: 2), data: answer, bytesTransferred: &count,
                              completionTimeout: 1)
        } catch {
            refuse(service.entry)
            throw AccessoryError.notAndroid
        }
        let version = count >= 2 ? Int(answer.bytes.load(as: UInt8.self)) | Int(answer.bytes.load(fromByteOffset: 1, as: UInt8.self)) << 8 : 0
        guard version >= 1 else {
            refuse(service.entry)
            throw AccessoryError.notAndroid
        }
        if let serial = service.serial, !answered.contains(serial) { answered.insert(serial) }
        do {
            for (index, text) in identity.enumerated() {
                let bytes = NSMutableData(data: Data(text.utf8) + [0])
                try device.__send(request(0x40, sendString, index: UInt16(index), length: UInt16(bytes.length)),
                                  data: bytes, bytesTransferred: nil, completionTimeout: 1)
            }
            try device.__send(request(0x40, start), data: nil, bytesTransferred: nil, completionTimeout: 1)
        } catch {
            throw AccessoryError.usb("the accessory handshake failed: \(error.localizedDescription)")
        }
    }

    /// Resets `service`; an accessory drops back to its normal mode. IOUSBHost may report
    /// an error even when it worked, the device having gone.
    fileprivate static func reset(_ service: io_service_t) {
        guard let device = try? IOUSBHostDevice(__ioService: service, options: [], queue: nil, interestHandler: nil) else { return }
        try? device.reset()
        device.destroy()
    }

    /// Waits up to `seconds` for a device that `matches`, retained; blocking.
    private static func wait(_ seconds: TimeInterval, for matches: (Service) -> Bool,
                             cancelled: () -> Bool) -> Service? {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            var found: Service?
            for service in services() {
                if found == nil, matches(service) { found = service } else { service.release() }
            }
            if let found { return found }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline && !cancelled()
        return nil
    }

    // MARK: A link

    /// The accessory interface's bulk pair, open.
    final class Link {
        fileprivate let device: io_service_t
        let interface: IOUSBHostInterface
        let input: IOUSBHostPipe
        let output: IOUSBHostPipe
        let maxPacket: Int

        fileprivate init(device: io_service_t, interface: IOUSBHostInterface, input: IOUSBHostPipe,
                         output: IOUSBHostPipe, maxPacket: Int) {
            self.device = device
            self.interface = interface
            self.input = input
            self.output = output
            self.maxPacket = maxPacket
        }

        /// Stops the reads and writes under way.
        func abort() {
            try? input.__abort(with: .asynchronous)
            try? output.__abort(with: .asynchronous)
        }

        /// Lets the interface go and resets the device, ending the attachment.
        func close() {
            abort()
            interface.destroy()
            AndroidAccessory.reset(device)
            IOObjectRelease(device)
        }
    }

    /// The first interface under `device` with a bulk IN and OUT pair, opened.
    private static func claim(_ device: io_service_t) throws -> Link? {
        for child in interfaceServices(of: device) {
            defer { IOObjectRelease(child) }
            guard let interface = try? IOUSBHostInterface(__ioService: child, options: [], queue: nil, interestHandler: nil) else { continue }
            var inAddress: Int?
            var outAddress: Int?
            var current: UnsafePointer<IOUSBDescriptorHeader>?
            while let endpoint = IOUSBGetNextEndpointDescriptor(interface.configurationDescriptor,
                                                                 interface.interfaceDescriptor, current) {
                let address = Int(endpoint.pointee.bEndpointAddress)
                if endpoint.pointee.bmAttributes & 0x03 == 0x02 {
                    if address & 0x80 != 0 { inAddress = inAddress ?? address } else { outAddress = outAddress ?? address }
                }
                current = UnsafeRawPointer(endpoint).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
            }
            guard let inAddress, let outAddress,
                  let input = try? interface.copyPipe(withAddress: inAddress),
                  let output = try? interface.copyPipe(withAddress: outAddress) else {
                interface.destroy()
                continue
            }
            let maxPacket = Int(output.originalDescriptors.pointee.descriptor.wMaxPacketSize & 0x7FF)
            IOObjectRetain(device)
            return Link(device: device, interface: interface, input: input, output: output, maxPacket: max(maxPacket, 1))
        }
        return nil
    }

    /// Makes the phone with `serial` an accessory and opens its stream: a fresh attachment
    /// each time, so one left in accessory mode is reset first. Blocking; give up between
    /// steps when `cancelled`.
    static func open(serial: String, cancelled: @escaping () -> Bool) throws -> Link {
        guard var device = wait(0, for: { $0.serial == serial }, cancelled: cancelled) else { throw AccessoryError.notOnCable }
        if device.isAccessory {
            reset(device.service)
            device.release()
            guard let normal = wait(5, for: { $0.serial == serial && !$0.isAccessory }, cancelled: cancelled) else {
                throw AccessoryError.notOnCable
            }
            device = normal
        }
        guard !refused(device.entry) else {
            device.release()
            throw AccessoryError.notAndroid
        }
        // Accessories already on the bus, so one that comes back with another serial is known.
        let before = Set(services().map { service -> UInt64 in
            defer { service.release() }
            return service.isAccessory ? service.entry : 0
        })
        do {
            try handshake(device)
        } catch {
            device.release()
            throw error
        }
        device.release()
        guard !cancelled(),
              let accessory = wait(5, for: { $0.isAccessory && ($0.serial == serial || !before.contains($0.entry)) },
                                   cancelled: cancelled) else { throw AccessoryError.noAccessory }
        defer { accessory.release() }
        // Its interfaces come a moment after it.
        let deadline = Date().addingTimeInterval(3)
        repeat {
            if let link = try claim(accessory.service) { return link }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline && !cancelled()
        reset(accessory.service)
        throw AccessoryError.noInterface
    }

    // MARK: Watching

    /// Watches USB devices come and go: `changed` gets the Android devices on the main
    /// queue each time the bus changes.
    final class Watcher {
        var changed: (([Device]) -> Void)?
        private var port: IONotificationPortRef?
        private var iterators: [io_iterator_t] = []
        private let scan = DispatchQueue(label: "\(AppIdentity.bundleID).android-usb", qos: .utility)
        private var pending = false

        func start() {
            guard port == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
            self.port = port
            IONotificationPortSetDispatchQueue(port, .main)
            let context = Unmanaged.passUnretained(self).toOpaque()
            let callback: IOServiceMatchingCallback = { context, iterator in
                // Drained, or it fires no more.
                while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
                guard let context else { return }
                Unmanaged<Watcher>.fromOpaque(context).takeUnretainedValue().rescan()
            }
            // Devices and interfaces both: a device's interfaces, which say whether it looks
            // like Android, come after it.
            for (type, notification) in [("IOUSBHostDevice", kIOFirstMatchNotification),
                                         ("IOUSBHostDevice", kIOTerminatedNotification),
                                         ("IOUSBHostInterface", kIOFirstMatchNotification)] {
                var iterator: io_iterator_t = 0
                guard IOServiceAddMatchingNotification(port, notification, IOServiceMatching(type), callback,
                                                       context, &iterator) == KERN_SUCCESS else { continue }
                while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
                iterators.append(iterator)
            }
            rescan()
        }

        func stop() {
            for iterator in iterators { IOObjectRelease(iterator) }
            iterators = []
            if let port { IONotificationPortDestroy(port) }
            port = nil
        }

        /// Lists the devices off the main queue, a burst of changes at once.
        private func rescan() {
            guard !pending else { return }
            pending = true
            scan.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                let devices = AndroidAccessory.devices()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pending = false
                    guard self.port != nil else { return }
                    self.changed?(devices)
                }
            }
        }

        deinit { stop() }
    }
}

// MARK: - The channel

/// A receiver's byte stream over the accessory interface. Ready once the receiver's first
/// bytes (its hello) come, since opening the attachment says nothing of the app: the phone
/// may be asking whether to open it.
final class OpenDisplayAccessoryChannel: OpenDisplayChannel {
    var onReady: (() -> Void)?
    var onReceive: ((Data) -> Void)?
    var onClose: ((String) -> Void)?
    let transport = OpenDisplayTransport.usb
    /// Long enough for the phone to ask whether to open the app, the first time.
    let dialTimeout: TimeInterval = 30

    private let serial: String
    private let worker = DispatchQueue(label: "\(AppIdentity.bundleID).accessory.open", qos: .userInitiated)
    private let reader = DispatchQueue(label: "\(AppIdentity.bundleID).accessory.read", qos: .userInteractive)
    private let writes = DispatchQueue(label: "\(AppIdentity.bundleID).accessory.write", qos: .userInteractive)
    private let backlog = OpenDisplayBacklog()
    private let lock = NSLock()
    private var link: AndroidAccessory.Link?
    private var closed = false
    private var ready = false

    init(serial: String) {
        self.serial = serial
    }

    var pendingBytes: Int { backlog.pendingBytes }
    var pendingSends: Int { backlog.pendingSends }

    private var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    func start() {
        worker.async { [weak self, serial] in
            let result = Result { try AndroidAccessory.open(serial: serial) { [weak self] in self?.isClosed ?? true } }
            guard let self else {
                if case .success(let link) = result { link.close() }
                return
            }
            switch result {
            case .failure(let error):
                DispatchQueue.main.async { self.finish(error.localizedDescription) }
            case .success(let link):
                self.lock.lock()
                let closed = self.closed
                if !closed { self.link = link }
                self.lock.unlock()
                if closed { link.close(); return }
                odLog.debug("accessory \(self.serial, privacy: .public): open, packets of \(link.maxPacket)")
                self.reader.async { [weak self] in self?.read(link) }
            }
        }
    }

    /// Reads until the link fails or closes.
    private func read(_ link: AndroidAccessory.Link) {
        let buffer = NSMutableData(length: AndroidAccessory.readSize)!
        while !isClosed {
            var count = 0
            do {
                try link.input.__sendIORequest(with: buffer, bytesTransferred: &count, completionTimeout: 0)
            } catch {
                let reason = error.localizedDescription
                if !isClosed { DispatchQueue.main.async { [weak self] in self?.finish("the cable: \(reason)") } }
                return
            }
            // A zero-length packet is a packet, not the end.
            guard count > 0 else { continue }
            let data = Data(bytes: buffer.bytes, count: count)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isClosed else { return }
                if !self.ready {
                    self.ready = true
                    self.onReady?()
                }
                self.onReceive?(data)
            }
        }
    }

    func send(_ data: Data) {
        guard !isClosed else { return }
        backlog.add(data)
        writes.async { [weak self, backlog] in
            defer { backlog.remove(data) }
            guard let self else { return }
            self.lock.lock()
            let link = self.link
            let closed = self.closed
            self.lock.unlock()
            guard !closed, let link else { return }
            do {
                try link.output.__sendIORequest(with: NSMutableData(data: data), bytesTransferred: nil, completionTimeout: 0)
                // Or the end of the write waits in the device's request for more.
                if data.count % link.maxPacket == 0 {
                    try link.output.__sendIORequest(with: nil, bytesTransferred: nil, completionTimeout: 0)
                }
            } catch {
                let reason = error.localizedDescription
                if !self.isClosed { DispatchQueue.main.async { self.finish("the cable: \(reason)") } }
            }
        }
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
        teardown()
    }

    private func teardown() {
        lock.lock()
        let link = self.link
        self.link = nil
        lock.unlock()
        guard let link else { return }
        // The reads and writes under way end now; the rest after the writes queued.
        link.abort()
        writes.async { link.close() }
    }

    private func finish(_ reason: String) {
        guard let handler = onClose else { return }
        onClose = nil
        lock.lock()
        closed = true
        lock.unlock()
        teardown()
        handler(reason)
    }
}
