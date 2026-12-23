//
//  OpenDisplaySender.swift
//  DAM
//
//  DAM as an OpenDisplay sender: it dials the receivers turned on in Settings, over WiFi
//  (Bonjour) or a cable (usbmuxd for iPhones and iPads, Android Open Accessory for Android,
//  OpenDisplayAccessory.swift), makes a display at the size each one's hello asks for,
//  and streams it to that receiver, taking its touches and scrolls as the mouse. A receiver
//  serves one sender at a time and takes the newest, so DAM dials only receivers turned on.
//

#if LOGIN_AGENT
import Foundation
#else
import AppKit
#endif
import CoreMedia
import Network

final class OpenDisplaySender {

    /// A receiver DAM knows of: found now, turned on, or both.
    struct Receiver: Hashable {
        /// Its ID from Bonjour or its hello, or "usb:" and its UDID until its hello gives one.
        let key: String
        var name: String
        var transports: [OpenDisplayTransport]
        var isOn: Bool
        var status: String
        /// The display streamed to it, once made.
        var displayID: CGDirectDisplayID? = nil
        /// What it streams over, while it does.
        var transport: OpenDisplayTransport? = nil

        /// Whether it is streaming.
        var isConnected: Bool { transport != nil }
    }

    // MARK: Settings

    private static let enabledKey = "\(AppIdentity.shortID).opendisplay.enabled"
    static let receiversKey = "\(AppIdentity.shortID).opendisplay.receivers"
    private static let bitrateKey = "\(AppIdentity.shortID).opendisplay.bitrateKbps"
    private static let pointerUDPKey = "\(AppIdentity.shortID).opendisplay.pointerUDP"

    /// Whether DAM sends to receivers at all.
    static var isEnabled: Bool {
        get { UserDefaults.dam.bool(forKey: enabledKey) }
        set { UserDefaults.dam.set(newValue, forKey: enabledKey) }
    }

    /// The video's bitrate; a change goes to the streams under way at once.
    static var bitrateKbps: Int {
        get {
            let set = UserDefaults.dam.integer(forKey: bitrateKey)
            return set > 0 ? set : 20_000
        }
        set { UserDefaults.dam.set(newValue, forKey: bitrateKey) }
    }

    /// The bitrates Settings offers, in kbit/s.
    static let bitrateChoices = [10_000, 15_000, 20_000, 30_000, 40_000, 60_000]

    /// Sets the bitrate, for the streams under way too.
    func setBitrate(kbps: Int) {
        store.bitrateKbps = kbps
        for session in sessions.values { session.bitrateChanged() }
    }

    /// Whether the pointer may go over UDP where a receiver offers it; on unless set off,
    /// for comparing the two.
    static var pointerOverUDP: Bool {
        UserDefaults.dam.object(forKey: pointerUDPKey) as? Bool ?? true
    }

    /// What it keeps and reads as it sends (OpenDisplayStore.swift).
    let store: OpenDisplayStore

    init(store: OpenDisplayStore = DefaultsOpenDisplayStore()) {
        self.store = store
    }

    // MARK: Hooks

    var makeDisplay: ((StreamingDisplayModes.Mode, StreamingDisplayIdentity,
                       @escaping (CGDirectDisplayID?) -> Void) -> Void)?
    var removeDisplay: ((CGDirectDisplayID) -> Void)?
    var resizeDisplay: ((CGDirectDisplayID, StreamingDisplayModes.Mode, @escaping (Bool) -> Void) -> Void)?
    /// Called on the main queue when the receivers or their sessions change.
    var onChange: (() -> Void)?
    /// Whether the Mac has a display of its own, for receivers listed "only without".
    var hasOwnDisplay: () -> Bool = { false }

    // MARK: State

    private(set) var isRunning = false
    private var browser: NWBrowser?
    /// Receivers advertising on the network, by key.
    private var wifi: [String: (name: String, endpoint: NWEndpoint)] = [:]
    private let usbWatcher = Usbmuxd.Watcher()
    private var usbDevices: [Usbmuxd.Device] = []
    private let androidWatcher = AndroidAccessory.Watcher()
    private var androidDevices: [AndroidAccessory.Device] = []
    /// Android devices whose receiver quit while on the cable: each dial there opens the
    /// app, so they aren't dialed again until unplugged or turned on again (PROTOCOL.md 2).
    private var androidDeclined: Set<String> = []
    /// The last list from the watcher, and when each serial was last in one.
    private var androidScan: [AndroidAccessory.Device] = []
    /// When a listed phone first went missing from a scan; it stays listed for `androidGrace`.
    private var androidMissingSince: [String: Date] = [:]
    /// Phones that quit while still listed on the network: their listing is from before the quit.
    private var androidQuitWhileListed: Set<String> = []
    private var sessions: [String: OpenDisplaySession] = [:]
    /// When each key may be dialed again, after a dial that failed.
    private var retryAt: [String: Date] = [:]
    private var failures: [String: Int] = [:]
    private var lastErrors: [String: String] = [:]
    /// Where each receiver was last reached over Wi-Fi, to dial when its Bonjour name
    /// doesn't resolve, as after a cable is pulled.
    private var lastAddress: [String: NWEndpoint] = [:]
    /// Until when a receiver whose cable keeps failing is dialed over WiFi instead.
    private var preferWiFiUntil: [String: Date] = [:]
    private var dialTimer: Timer?

    func start() {
        guard !isRunning else { return }
        isRunning = true
        if !store.usbOnly { browse() }
        usbWatcher.changed = { [weak self] devices in
            guard let self, self.isRunning, self.usbDevices != devices else { return }
            self.usbDevices = devices
            odLog.debug("usb: \(devices.map(\.serial), privacy: .public)")
            self.dialWhatIsOn()
            self.onChange?()
        }
        usbWatcher.start()
        androidWatcher.changed = { [weak self] devices in
            guard let self, self.isRunning else { return }
            self.androidScan = devices
            self.androidSeen()
        }
        androidWatcher.start()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.dialWhatIsOn() }
        RunLoop.main.add(timer, forMode: .common)
        dialTimer = timer
        odLog.debug("sending to OpenDisplay receivers")
        onChange?()
    }

    /// Takes the watcher's last list. A phone leaves the bus for a moment on each handshake
    /// and reset, so one counts as unplugged only once it has been away for 3 s.
    private func androidSeen() {
        let now = Date()
        let scanned = Set(androidScan.map(\.serial))
        for serial in androidDevices.map(\.serial) where !scanned.contains(serial) && androidMissingSince[serial] == nil {
            androidMissingSince[serial] = now
        }
        androidMissingSince = androidMissingSince.filter { !scanned.contains($0.key) && now.timeIntervalSince($0.value) < Self.androidGrace }
        let present = scanned.union(androidMissingSince.keys).sorted()
        androidDeclined.formIntersection(present)
        if !androidMissingSince.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.androidGrace + 0.1) { [weak self] in
                guard let self, self.isRunning else { return }
                self.androidSeen()
            }
        }
        guard androidDevices.map(\.serial) != present else { return }
        androidDevices = present.map { AndroidAccessory.Device(serial: $0, isAccessory: false) }
        odLog.debug("android usb: \(present, privacy: .public)")
        dialWhatIsOn()
        onChange?()
    }

    static let androidGrace: TimeInterval = 3

    /// Looks for receivers on the network.
    private func browse() {
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: OpenDisplayWire.serviceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in self?.found(results) }
        browser.stateUpdateHandler = { state in
            if case .failed(let error) = state { odLog.error("browse: \(error.localizedDescription, privacy: .public)") }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        browser?.cancel()
        browser = nil
        usbWatcher.stop()
        androidWatcher.stop()
        dialTimer?.invalidate()
        dialTimer = nil
        for session in sessions.values { session.end(reason: "sending stopped") }
        sessions = [:]
        wifi = [:]
        usbDevices = []
        androidDevices = []
        androidScan = []
        androidMissingSince = [:]
        androidQuitWhileListed = []
        onChange?()
    }

    /// Every receiver found now or turned on, by name.
    var receivers: [Receiver] {
        let on = store.turnedOn
        var keys = on.union(wifi.keys)
        for serial in cableSerials { keys.insert(key(forSerial: serial)) }
        return keys.map { key in
            var transports: [OpenDisplayTransport] = []
            if isOnCable(key) { transports.append(.usb) }
            if wifi[key] != nil { transports.append(.wifi) }
            return Receiver(key: key, name: name(of: key), transports: transports, isOn: on.contains(key),
                            status: status(of: key, on: on.contains(key), found: !transports.isEmpty),
                            displayID: sessions[key]?.displayID, transport: sessions[key]?.transport)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func setOn(_ on: Bool, key: String) {
        var set = store.turnedOn
        if on { set.insert(key) } else { set.remove(key) }
        store.turnedOn = set
        if on {
            retryAt[key] = nil
            failures[key] = nil
            if let serial = serial(of: key) { androidDeclined.remove(serial) }
            dialWhatIsOn()
        } else if let session = sessions.removeValue(forKey: key) {
            session.end(reason: "turned off")
        }
        onChange?()
    }

    /// Forgets a receiver turned off and not found, so it leaves the list.
    func forget(key: String) {
        setOn(false, key: key)
        store.names[key] = nil
        store.usbIDs = store.usbIDs.filter { $0.value != key }
        onChange?()
    }

    // MARK: Finding

    private func key(forSerial serial: String) -> String { store.usbIDs[serial] ?? "usb:\(serial)" }

    /// The serials of the devices on cables: UDIDs from usbmuxd, USB serials of Android ones.
    private var cableSerials: [String] { usbDevices.map(\.serial) + androidDevices.map(\.serial) }

    /// The USB serial a receiver is known by on a cable, if it has been on one.
    private func serial(of key: String) -> String? {
        key.hasPrefix("usb:") ? String(key.dropFirst(4)) : store.usbIDs.first { $0.value == key }?.key
    }

    private func isOnCable(_ key: String) -> Bool { cableSerials.contains { self.key(forSerial: $0) == key } }

    private func name(of key: String) -> String {
        if let found = wifi[key]?.name { return found }
        if let name = store.names[key] { return name }
        guard key.hasPrefix("usb:") else { return "Receiver" }
        return androidDevices.contains { "usb:\($0.serial)" == key } ? "Android device on USB" : "iPhone or iPad on USB"
    }

    private func status(of key: String, on: Bool, found: Bool) -> String {
        if let status = sessions[key]?.status { return status }
        if !on { return found ? "Off" : "Not found" }
        if let error = lastErrors[key] { return found ? "Waiting: \(error)" : "Not found" }
        return found ? "Connecting…" : "Not found"
    }

    private func found(_ results: Set<NWBrowser.Result>) {
        var known = store.bonjourIDs
        // A receiver can be found once for each network it is on, not each with its TXT record.
        var byName: [String: (id: String?, endpoint: NWEndpoint)] = [:]
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            var id: String?
            if case let .bonjour(txt) = result.metadata { id = txt["id"].flatMap { $0.isEmpty ? nil : $0 } }
            if byName[name]?.id == nil || id != nil { byName[name] = (id ?? byName[name]?.id, result.endpoint) }
        }
        for (name, result) in byName { if let id = result.id { known[name] = id } }
        let found = Self.receivers(byName, known: known, names: store.names) { key, names in
            odLog.error("\(names.sorted(), privacy: .public) all say they are \(key, privacy: .public); none dialed")
        }
        if known != store.bonjourIDs {
            store.bonjourIDs = known
            for (name, id) in known {
                // A receiver known by its name is the same one by its ID.
                rekey(from: "bonjour:\(name)", to: id)
                // And its session goes with it, as when a hello gives the ID, or the next dial
                // would make it a second one.
                guard let session = sessions.removeValue(forKey: "bonjour:\(name)") else { continue }
                if sessions[id] == nil {
                    session.rekey(id, name: name)
                    sessions[id] = session
                } else {
                    // The receiver keeps the newest connection.
                    session.end(reason: "the same receiver is connected by its ID")
                }
            }
        }
        cableReceiversReturned(found)
        guard found.mapValues(\.name) != wifi.mapValues(\.name) || found.count != wifi.count else {
            wifi = found
            return
        }
        wifi = found
        var saved = store.names
        for (key, value) in found { saved[key] = value.name }
        store.names = saved
        odLog.debug("found: \(found.map { "\($0.value.name) (\($0.key))" }, privacy: .public)")
        dialWhatIsOn()
        onChange?()
    }

    // MARK: Dialing

    /// Dials each receiver turned on and found that has no live connection, by cable if it
    /// has one, as a cable is the better path and the receiver keeps the newest; in the
    /// list's order. One whose condition stops holding isn't hung up, only not dialled again.
    private func dialWhatIsOn() {
        guard isRunning, store.isEnabled else { return }
        let now = Date()
        for key in store.toDial(hasOwnDisplay: hasOwnDisplay()) {
            if let at = retryAt[key], at > now { continue }
            let device = usbDevices.first { self.key(forSerial: $0.serial) == key }
            let android = androidDevices.first { self.key(forSerial: $0.serial) == key && !androidDeclined.contains($0.serial) }
            let cable = (device != nil || android != nil) && (preferWiFiUntil[key] ?? .distantPast) < now
            var takeOver = false
            if let session = sessions[key] {
                if session.isDialing { continue }
                // A cable plugged in mid-session takes the stream over from WiFi.
                if session.hasLink && !(cable && session.transport == .wifi) { continue }
                takeOver = session.hasLink
            }
            let channel: OpenDisplayChannel
            if cable, let device {
                channel = OpenDisplaySocketChannel { done in
                    DispatchQueue.global(qos: .userInitiated).async {
                        done(Result { try Usbmuxd.connect(to: device, port: OpenDisplayWire.port) })
                    }
                }
            } else if cable, let android {
                channel = OpenDisplayAccessoryChannel(serial: android.serial)
            } else if !store.usbOnly, let endpoint = wifi[key]?.endpoint {
                channel = OpenDisplayTCPChannel(endpoint: Self.wifiEndpoint(found: endpoint, lastReached: lastAddress[key],
                                                                            failures: failures[key] ?? 0))
            } else {
                continue
            }
            let session = sessions[key] ?? makeSession(key: key)
            odLog.debug("dialing \(self.name(of: key), privacy: .public) over \(channel.transport.rawValue, privacy: .public)\((channel as? OpenDisplayTCPChannel)?.endpointDescription ?? "", privacy: .public)")
            if takeOver { session.takeOver(with: channel) } else { session.attach(channel) }
        }
    }

    /// Where to dial a receiver found at `found` over Wi-Fi: every other dial after one fails
    /// goes to the address it was reached at last, for a Bonjour name that doesn't resolve.
    static func wifiEndpoint(found: NWEndpoint, lastReached: NWEndpoint?, failures: Int) -> NWEndpoint {
        failures % 2 == 1 ? lastReached ?? found : found
    }

    private func makeSession(key: String) -> OpenDisplaySession {
        let session = OpenDisplaySession(key: key, name: name(of: key), sender: self)
        sessions[key] = session
        return session
    }

    // MARK: From sessions

    fileprivate func sessionConnected(_ session: OpenDisplaySession, over channel: OpenDisplayChannel) {
        if let address = (channel as? OpenDisplayTCPChannel)?.reachedAddress { lastAddress[session.key] = address }
        failures[session.key] = nil
        retryAt[session.key] = nil
        lastErrors[session.key] = nil
        onChange?()
    }

    /// A dial or link that failed; dials come again after a second, then slower.
    fileprivate func sessionLostLink(_ session: OpenDisplaySession, reason: String, connected: Bool) {
        let count = connected ? 0 : (failures[session.key] ?? 0) + 1
        failures[session.key] = count
        if !connected, count >= 2, isOnCable(session.key), wifi[session.key] != nil {
            preferWiFiUntil[session.key] = Date().addingTimeInterval(30)
        }
        retryAt[session.key] = Date().addingTimeInterval(count < 3 ? 1 : 5)
        lastErrors[session.key] = reason
        onChange?()
    }

    fileprivate func sessionEnded(_ session: OpenDisplaySession) {
        if sessions[session.key] === session { sessions[session.key] = nil }
        onChange?()
    }

    /// What a receiver's hello says of it: a USB device's receiver ID, which then keys it.
    /// The receivers found, by key, from the services found, by name. One with no ID (before
    /// pv 2) is known by its name until a hello gives one. OpenDisplay has no authentication,
    /// and an ID is in its receiver's Bonjour record, so another device can say it too: when
    /// several names claim one ID, only the name known for it is taken, and none when it
    /// isn't among them. A lone claimant is taken, as a receiver may have been renamed.
    static func receivers<Endpoint>(_ byName: [String: (id: String?, endpoint: Endpoint)], known: [String: String],
                                    names: [String: String],
                                    ambiguous: (String, [String]) -> Void = { _, _ in })
        -> [String: (name: String, endpoint: Endpoint)] {
        var claims: [String: [(name: String, endpoint: Endpoint)]] = [:]
        for (name, result) in byName {
            claims[result.id ?? known[name] ?? "bonjour:\(name)", default: []].append((name, result.endpoint))
        }
        var found: [String: (name: String, endpoint: Endpoint)] = [:]
        for (key, claimants) in claims {
            if claimants.count == 1 {
                found[key] = claimants[0]
            } else if let known = claimants.first(where: { $0.name == names[key] }) {
                found[key] = known
            } else {
                ambiguous(key, claimants.map(\.name))
            }
        }
        return found
    }

    fileprivate func session(_ session: OpenDisplaySession, saidID id: String?, device: String?) {
        if store.names[session.key] == nil, let device { store.names[session.key] = device }
        guard let id, session.key != id else { return }
        if session.key.hasPrefix("usb:") {
            var ids = store.usbIDs
            ids[String(session.key.dropFirst(4))] = id
            store.usbIDs = ids
        } else if session.key.hasPrefix("bonjour:") {
            var ids = store.bonjourIDs
            ids[String(session.key.dropFirst(8))] = id
            store.bonjourIDs = ids
            if let found = wifi.removeValue(forKey: session.key) { wifi[id] = found }
        } else if session.transport == .usb, let serial = store.usbIDs.first(where: { $0.value == session.key })?.key {
            // Over a cable the device is known by its UDID, whatever the receiver says: one
            // installed again gives a new ID, which keys it from now on.
            odLog.debug("\(session.name, privacy: .public): the receiver on the cable has a new ID")
            var ids = store.usbIDs
            ids[serial] = id
            store.usbIDs = ids
        } else {
            // Another receiver than the one turned on, as when the address it was last reached
            // at is another device's after a network change: it mustn't get the screen and
            // the pointer. The link goes, and the display waits for the right one as for a
            // link lost; that address isn't dialed again.
            odLog.error("\(session.name, privacy: .public): a receiver with another ID answered")
            lastAddress[session.key] = nil
            session.wrongReceiver()
            return
        }
        rekey(from: session.key, to: id)
        sessions[session.key] = nil
        sessions[id]?.end(reason: "the same receiver came over USB")
        session.rekey(id, name: name(of: id))
        sessions[id] = session
        onChange?()
    }

    /// Moves what is kept of the receiver keyed `old` to `new`, its ID once known: whether it
    /// is on, its name, and how dials to it went, as the last address reached. Its session is
    /// the caller's to move.
    private func rekey(from old: String, to new: String) {
        // In place: the receiver keeps its rank on the list.
        if store.turnedOn.contains(old) { store.rename(old, to: new) }
        var saved = store.names
        if saved[new] == nil { saved[new] = wifi[new]?.name ?? saved[old] }
        saved[old] = nil
        if saved != store.names { store.names = saved }
        func move<Value>(_ values: inout [String: Value]) {
            if let value = values.removeValue(forKey: old) { values[new] = value }
        }
        move(&retryAt)
        move(&failures)
        move(&lastErrors)
        move(&lastAddress)
        move(&preferWiFiUntil)
    }

    /// Turns off the receiver streaming display `id`, ending its session, which removes the
    /// display; false when no session has it.
    func turnOff(displayID id: CGDirectDisplayID) -> Bool {
        guard id != 0, let key = sessions.first(where: { $0.value.displayID == id })?.key else { return false }
        setOn(false, key: key)
        return true
    }

    /// Ends the session whose display `id` went without it asking, as when removed from the
    /// menu or ended by the system, rather than streaming a display that isn't there.
    func displayGone(_ id: CGDirectDisplayID) {
        sessions.values.first { $0.displayID == id }?.displayGone()
    }

    fileprivate func changed() { onChange?() }

    /// An Android receiver that quit on its cable: its phone isn't dialed there again until
    /// unplugged or turned on again.
    /// A phone whose receiver quit is left alone on its cable, but a receiver that announces itself
    /// again was opened again: folding a foldable quits it on one screen and opens it on the other.
    private func cableReceiversReturned(_ found: [String: (name: String, endpoint: NWEndpoint)]) {
        androidQuitWhileListed.formIntersection(found.keys)
        for serial in androidDeclined {
            let key = key(forSerial: serial)
            guard found[key] != nil, !androidQuitWhileListed.contains(key) else { continue }
            androidDeclined.remove(serial)
            odLog.debug("\(self.name(of: key), privacy: .public): the receiver is back; dialed over USB again")
            retryAt[key] = nil
        }
    }

    fileprivate func receiverQuitOnCable(_ key: String) {
        guard let serial = serial(of: key) else { return }
        androidDeclined.insert(serial)
        if wifi[key] != nil { androidQuitWhileListed.insert(key) }
        odLog.debug("\(self.name(of: key), privacy: .public): the receiver quit; not dialed over USB until unplugged")
    }

    fileprivate func holdDialing(_ key: String, for seconds: TimeInterval) {
        retryAt[key] = Date().addingTimeInterval(seconds)
    }
}

// MARK: - A session

/// One receiver's stream: its display, capture and encoder, and the connection to it,
/// which may drop and come back while the display waits.
final class OpenDisplaySession {
    private(set) var key: String
    private(set) var name: String
    private weak var sender: OpenDisplaySender?
    /// The sender's, for the bitrate and pointer setting read while streaming.
    private let store: OpenDisplayStore

    /// How long the display waits for a lost connection to come back.
    static let grace: TimeInterval = 10

    private var link: OpenDisplayChannel?
    /// A cable being dialed to take the link over; see `takeOver(with:)`.
    private var candidate: OpenDisplayChannel?
    private var linkReady = false
    private var deframer = OpenDisplayDeframer()
    private var lastHeard = Date()
    private(set) var displayID: CGDirectDisplayID?
    private var desktop: OpenDisplayHello.Desktop?
    /// A hello waiting out the debounce, as the receiver turns.
    private var pendingHello: DispatchWorkItem?
    /// Whether it waits out a lone change, and the desktop it then asks for: the last hello's.
    private var pendingIsLone = false
    private var pendingDesktop: OpenDisplayHello.Desktop?
    /// When the last hello came.
    private var lastHelloAt: Date?
    static let loneChangeDelay: TimeInterval = 0.025
    static let burstSettleDelay: TimeInterval = 0.15
    /// Whether the display is being made or resized; a hello meanwhile waits in `queued`.
    private var settingUp = false
    private var queued: OpenDisplayHello.Desktop?
    private var ended = false
    private var lostAt: Date?
    private var timers: [DispatchSourceTimer] = []
    #if !LOGIN_AGENT
    private var injector: MoonlightInputInjector?
    #endif
    private var capture: SharedScreenCapture.Subscription?
    #if !LOGIN_AGENT
    private var cursor = OpenDisplayCursor()
    #endif
    /// Where the receiver last touched or hovered, from 0 to 1 across the display.
    private var lastTouch: (x: Double, y: Double)?
    /// The pointer's positions over UDP, while the receiver offers a port (Wi-Fi only).
    private var cursorUDP: NWConnection?
    private var cursorUDPPort: UInt16?
    /// When the first datagram went, which the receiver has a few seconds to acknowledge.
    private var cursorUDPFirstSent: Date?
    private var cursorAcked = false
    /// The last pointer message's number on this connection; positions over UDP and TCP share it.
    private var cursorSequence = 0

    /// Shared with the encoder's and capture's threads.
    private let lock = NSLock()
    private var encoder: MoonlightVideoEncoder?
    private var sendLink: OpenDisplayChannel?
    private var needsKeyFrame = true
    private let keyFrames = MoonlightKeyFrameRequester(retryingOn: .main)
    private var lastFrame: (buffer: CVPixelBuffer, time: CMTime)?
    private var netDrops = 0
    private var captured = 0
    /// Frames dropped by encoders this session had before the one it has.
    private var earlierEncDrops = 0
    /// How long input took to arrive since the last ping, in milliseconds.
    private var inputDelays: [Double] = []

    init(key: String, name: String, sender: OpenDisplaySender) {
        self.key = key
        self.name = name
        self.sender = sender
        store = sender.store
    }

    var hasLink: Bool { link != nil && linkReady }
    /// Dialing, or dialing a cable to take a WiFi link over.
    var isDialing: Bool { (link != nil && !linkReady) || candidate != nil }

    /// What it is doing, or nil while it only dials.
    var status: String? {
        if let desktop, displayID != nil {
            if let link, linkReady { return "Streaming \(desktop.streamWidth)×\(desktop.streamHeight) over \(link.transport.rawValue)" }
            return "Waiting to reconnect"
        }
        return hasLink ? "Setting up…" : nil
    }

    var transport: OpenDisplayTransport? { linkReady ? link?.transport : nil }

    fileprivate func rekey(_ key: String, name: String) {
        self.key = key
        self.name = name
    }

    // MARK: Connection

    func attach(_ channel: OpenDisplayChannel) {
        guard !ended else { return }
        adopt(channel)
        channel.start()
        if timers.isEmpty { startTimers() }
        // A dial to a Bonjour name that has gone never ends of itself.
        let timeout = channel.dialTimeout
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self, weak channel] in
            guard let self, let channel, self.link === channel, !self.linkReady else { return }
            if let tcp = channel as? OpenDisplayTCPChannel { odLog.debug("\(self.name, privacy: .public): dial stuck: \(tcp.pathDescription, privacy: .public)") }
            self.lose(channel, "no answer in \(Int(timeout)) s")
        }
    }

    /// Dials `channel` beside the live link, and moves the stream to it only once it is
    /// connected: one that fails leaves the live link as it was.
    func takeOver(with channel: OpenDisplayChannel) {
        guard !ended, candidate == nil else { return }
        candidate = channel
        let failed = { [weak self, weak channel] (reason: String) in
            guard let self, let channel, self.candidate === channel else { return }
            self.candidate = nil
            channel.close()
            odLog.debug("\(self.name, privacy: .public): \(channel.transport.rawValue, privacy: .public) dial failed, staying as it is: \(reason, privacy: .public)")
            self.sender?.sessionLostLink(self, reason: reason, connected: false)
        }
        channel.onReady = { [weak self, weak channel] in
            guard let self, let channel, self.candidate === channel else { return }
            self.candidate = nil
            self.adopt(channel)
            self.connected(channel)
        }
        channel.onClose = { reason in failed(reason) }
        channel.start()
        let timeout = channel.dialTimeout
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            failed("no answer in \(Int(timeout)) s")
        }
    }

    /// Makes `channel` the link, in place of any other.
    private func adopt(_ channel: OpenDisplayChannel) {
        // As when a link is lost.
        if link != nil { dropLink() }
        link = channel
        linkReady = false
        deframer = OpenDisplayDeframer()
        // The receiver numbers pointer messages afresh on each connection.
        closeCursorUDP()
        cursorSequence = 0
        channel.onReady = { [weak self, weak channel] in
            guard let self, let channel, self.link === channel else { return }
            self.connected(channel)
        }
        channel.onReceive = { [weak self, weak channel] data in
            guard let self, let channel, self.link === channel else { return }
            self.lastHeard = Date()
            guard let payloads = self.deframer.append(data) else {
                return self.lose(channel, "the receiver broke the framing")
            }
            for payload in payloads {
                guard let message = OpenDisplayMessage.parse(payload) else { continue }
                self.handle(message)
                if self.link !== channel { return }
            }
        }
        channel.onClose = { [weak self, weak channel] reason in
            guard let self, let channel else { return }
            self.lose(channel, reason)
        }
    }

    private func connected(_ channel: OpenDisplayChannel) {
        linkReady = true
        lastHeard = Date()
        lostAt = nil
        // A cable taking over a link lost meanwhile finds them stopped.
        if timers.isEmpty { startTimers() }
        odLog.debug("\(self.name, privacy: .public): connected over \(channel.transport.rawValue, privacy: .public)")
        sender?.sessionConnected(self, over: channel)
    }

    static let dialTimeout: TimeInterval = 5

    private func lose(_ channel: OpenDisplayChannel, _ reason: String) {
        guard link === channel else { return }
        let wasReady = linkReady
        dropLink()
        odLog.debug("\(self.name, privacy: .public): \(wasReady ? "lost" : "dial failed", privacy: .public): \(reason, privacy: .public)")
        // A display on its way waits as one already made does.
        if displayID != nil || settingUp, lostAt == nil { lostAt = Date() }
        if displayID == nil && !settingUp {
            // Nothing to keep for it.
            stopTimers()
        }
        sender?.sessionLostLink(self, reason: reason, connected: wasReady)
    }

    /// Closes the link: nothing more to it, and nothing left held.
    private func dropLink() {
        let old = link
        link = nil
        linkReady = false
        old?.close()
        closeCursorUDP()
        lock.lock()
        sendLink = nil
        lock.unlock()
        #if !LOGIN_AGENT
        injector?.releaseAll()
        #endif
    }

    /// Lets go of a link whose hello came from another receiver than this session's; dials
    /// wait a while, so one that reaches it again doesn't connect every second.
    fileprivate func wrongReceiver() {
        guard let link else { return }
        lose(link, "another receiver answered")
        sender?.holdDialing(key, for: 5)
    }

    fileprivate func displayGone() {
        // Gone already: nothing to remove, nor an ID to keep, which another display may take.
        displayID = nil
        fail("its display was removed")
    }

    /// Ends a session whose setup failed. The receiver is dialed again only after the
    /// slower retry's wait, so a failure that persists (no Screen Recording permission, say)
    /// doesn't connect and remake the display every second.
    private func fail(_ reason: String) {
        sender?.holdDialing(key, for: 5)
        end(reason: reason)
    }

    /// Ends the session: closes the connection and removes the display.
    func end(reason: String) {
        guard !ended else { return }
        ended = true
        odLog.debug("\(self.name, privacy: .public): ended: \(reason, privacy: .public)")
        pendingHello?.cancel()
        candidate?.close()
        candidate = nil
        link?.close()
        link = nil
        closeCursorUDP()
        stopMedia()
        stopTimers()
        if let displayID { sender?.removeDisplay?(displayID) }
        displayID = nil
        desktop = nil
        sender?.sessionEnded(self)
    }

    // MARK: Messages

    private func handle(_ message: OpenDisplayMessage) {
        switch message {
        case .hello(let hello):
            // Its version isn't checked here: the welcome gives the oldest DAM takes, and
            // the receiver goes by that.
            odLog.debug("\(self.name, privacy: .public): hello, protocol \(hello.pv)\(hello.device.map { " from \($0)" } ?? "", privacy: .public)")
            let link = self.link
            sender?.session(self, saidID: hello.id, device: hello.device)
            // Another receiver's, whose link is gone now.
            guard self.link === link, !ended else { return }
            send(OpenDisplayReply.welcome())
            offerCursorUDP(hello.cursorPort)
            guard let wanted = hello.desktop() else {
                odLog.error("\(self.name, privacy: .public): a hello with no size")
                return
            }
            let now = Date()
            defer { lastHelloAt = now }
            if displayID == nil && !settingUp && pendingHello == nil {
                return apply(wanted)
            }
            // As the reference sender (PROTOCOL.md 6.1): a lone change is rebuilt 25 ms on,
            // hellos within those 25 ms being the same change; a burst (a change within
            // 0.5 s of the last, as turning, folding or dragging a window sends) waits until
            // 0.15 s after its last hello, to settle into one rebuild.
            pendingDesktop = wanted
            if pendingHello != nil && pendingIsLone { return }
            pendingHello?.cancel()
            let burst = lastHelloAt.map { now.timeIntervalSince($0) < 0.5 } ?? false
            let delay = burst ? Self.burstSettleDelay : Self.loneChangeDelay
            let work = DispatchWorkItem { [weak self] in
                guard let self, let desktop = self.pendingDesktop else { return }
                self.pendingHello = nil
                self.pendingDesktop = nil
                self.apply(desktop)
            }
            pendingHello = work
            pendingIsLone = !burst
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        case .ping(let t):
            send(OpenDisplayReply.pong(t: t))
        case .keyFrame:
            requestKeyFrame()
        case .cursorAck:
            if cursorUDP != nil, !cursorAcked {
                cursorAcked = true
                odLog.debug("\(self.name, privacy: .public): pointer over UDP")
            }
        #if LOGIN_AGENT
        case .touch, .pencil, .scroll:
            // No input at the login window (docs/root-and-login-window.md).
            break
        #else
        case .touch(_, let x, let y, let t?), .pencil(_, let x, let y, let t?):
            if inputDelays.count < 1000 { inputDelays.append(max(Double(OpenDisplayWire.nowMs()) - t, 0)) }
            lastTouch = (x, y)
            injector?.handle(OpenDisplayTouches.events(for: message))
        case .touch(_, let x, let y, .none), .pencil(_, let x, let y, .none):
            lastTouch = (x, y)
            injector?.handle(OpenDisplayTouches.events(for: message))
        case let .scroll(dx, dy):
            guard let desktop, let displayID else { return }
            // A scroll says no place: it goes where the pointer is, so onto this display
            // first if the Mac's own mouse took it elsewhere, where the receiver last touched.
            if let pointer = CGEvent(source: nil)?.location, !CGDisplayBounds(displayID).contains(pointer) {
                let (x, y) = lastTouch ?? (0.5, 0.5)
                injector?.handle([OpenDisplayTouches.move(x, y)])
            }
            // Video pixels to the display's points, the display's way up when it is turned.
            let rotation = StreamRotations.shared.rotation(of: displayID)
            let captured = rotation.inverse.size(width: desktop.streamWidth, height: desktop.streamHeight)
            let factor = CGDisplayBounds(displayID).width / CGFloat(max(captured.width, 1))
            let turned = OpenDisplayTouches.scroll(dx: dx, dy: dy, rotation: rotation)
            // Clamped, since Int32(_:) traps on a delta out of its range.
            func points(_ v: Double) -> Int32 { Int32(min(max((CGFloat(v) * factor).rounded(), CGFloat(Int32.min)), CGFloat(Int32.max))) }
            injector?.scrollPixels(dx: points(turned.dx), dy: points(turned.dy))
        #endif
        case .sleeping, .closing:
            // It closes the connection next; dialing again at once would find it still there.
            // Over an Android cable each dial opens the app again: one that quit isn't dialed
            // there until unplugged, and one asleep is dialed less often.
            let cable = link is OpenDisplayAccessoryChannel
            if cable && message == .closing { sender?.receiverQuitOnCable(key) }
            sender?.holdDialing(key, for: cable ? 10 : 3)
            end(reason: message == .closing ? "the receiver app quit" : "the receiver went to sleep")
        case .stats(let text):
            odLog.debug("\(self.name, privacy: .public) stats: \(text, privacy: .public)")
        case .other:
            break
        }
    }

    private func send(_ data: Data?) {
        guard let data, let link, linkReady else { return }
        link.send(data)
    }

    // MARK: Display and stream

    /// Makes the display for `wanted`, or changes it to that, then streams it.
    private func apply(_ wanted: OpenDisplayHello.Desktop) {
        guard !ended, let sender else { return }
        // One change at a time; the newest asked for comes next.
        if settingUp { queued = wanted; return }
        if let displayID, let desktop {
            if desktop == wanted {
                // The same picture over a new connection: say how it comes, then a keyframe.
                startStream()
                return
            }
            settingUp = true
            stopMedia()
            sender.resizeDisplay?(displayID, wanted.mode) { [weak self] done in
                guard let self, !self.ended else { return }
                self.settingUp = false
                guard done else { return self.fail("the display could not be resized") }
                self.desktop = wanted
                self.startMedia()
                self.applyQueued()
            }
            return
        }
        settingUp = true
        let identity = StreamingDisplayIdentity(device: name, through: "OpenDisplay", seed: "opendisplay:\(key)", formerName: name)
        odLog.debug("\(self.name, privacy: .public): making a display \(wanted.mode.width)×\(wanted.mode.height)\(wanted.mode.hiDPI ? " HiDPI" : "") for a \(wanted.streamWidth)×\(wanted.streamHeight)@\(wanted.fps) stream")
        guard let makeDisplay = sender.makeDisplay else { return fail("no displays") }
        makeDisplay(wanted.mode, identity) { [weak self, weak sender] id in
            // Ended and freed while it was being made: nothing else would remove it.
            guard let self else {
                if let id { sender?.removeDisplay?(id) }
                return
            }
            self.settingUp = false
            guard !self.ended else {
                if let id { self.sender?.removeDisplay?(id) }
                return
            }
            guard let id else { return self.fail("no display could be made") }
            self.displayID = id
            self.desktop = wanted
            self.startMedia()
            self.sender?.changed()
            self.applyQueued()
        }
    }

    private func applyQueued() {
        guard let next = queued else { return }
        queued = nil
        apply(next)
    }

    private func startMedia() {
        guard let displayID, let desktop else { return }
        let encoder: MoonlightVideoEncoder
        do {
            encoder = try MoonlightVideoEncoder(settings: .init(width: desktop.streamWidth, height: desktop.streamHeight,
                                                                fps: desktop.fps, bitrateKbps: store.bitrateKbps)) {
                [weak self] frame in self?.took(frame)
            }
        } catch {
            return fail("the encoder could not start")
        }
        #if !LOGIN_AGENT
        injector = MoonlightInputInjector(displayID: displayID, streamWidth: desktop.streamWidth,
                                          streamHeight: desktop.streamHeight)
        #endif
        lock.lock()
        self.encoder = encoder
        lock.unlock()
        let key = SharedScreenCapture.Key(displayID: displayID, width: desktop.streamWidth, height: desktop.streamHeight,
                                          fps: desktop.fps, showsCursor: Self.drawsPointerInFrames)
        capture = SharedScreenCapture.subscribe(key, frame: { [weak self] buffer, time in
            guard let self else { return }
            self.lock.lock()
            self.lastFrame = (buffer, time)
            self.captured += 1
            let encoder = self.encoder
            self.lock.unlock()
            encoder?.encode(buffer, at: time)
        }, audio: nil, started: { [weak self] error in
            guard let error else { return }
            DispatchQueue.main.async {
                self?.fail("capture failed: \(error.localizedDescription)")
            }
        })
        startStream()
    }

    private func stopMedia() {
        capture?.cancel()
        capture = nil
        #if !LOGIN_AGENT
        injector?.close()
        injector = nil
        #endif
        lock.lock()
        earlierEncDrops += encoder?.droppedFrames ?? 0
        encoder = nil
        lastFrame = nil
        lock.unlock()
    }

    /// Tells the receiver what the stream is and starts it from a keyframe.
    private func startStream() {
        guard let desktop, let link, linkReady else { return }
        send(OpenDisplayReply.streamConfig(width: desktop.streamWidth, height: desktop.streamHeight, fps: desktop.fps))
        #if !LOGIN_AGENT
        cursor.reset()
        #endif
        lock.lock()
        sendLink = link
        needsKeyFrame = true
        lock.unlock()
        requestKeyFrame()
        sender?.changed()
    }

    /// The next frame as a keyframe, from the last picture at once, as a still screen sends none.
    private func requestKeyFrame() {
        keyFrames.request { [weak self] in
            guard let self else { return (nil, nil) }
            self.lock.lock()
            defer { self.lock.unlock() }
            return (self.encoder, self.lastFrame)
        }
    }

    /// Sends an encoded frame, unless the connection is backed up: then frames wait for a
    /// keyframe once it has drained. On the encoder's thread.
    private func took(_ frame: MoonlightVideoEncoder.Frame) {
        // Sent or left out, it answers the requests so far: one left out asks again once drained.
        if frame.isKeyFrame { keyFrames.keyFrameSent() }
        lock.lock()
        guard let link = sendLink else { lock.unlock(); return }
        if needsKeyFrame && !frame.isKeyFrame {
            lock.unlock()
            return
        }
        // About half a second of video at the stream's rate.
        let backlog = max(store.bitrateKbps * 1000 / 8 / 2, 1_000_000)
        if link.pendingBytes > backlog {
            netDrops += 1
            needsKeyFrame = true
            lock.unlock()
            DispatchQueue.main.async { [weak self] in self?.requestKeyFrameWhenDrained() }
            return
        }
        needsKeyFrame = false
        lock.unlock()
        let sent = OpenDisplayWire.nowMs()
        let age = Int64((DispatchTime.now().uptimeNanoseconds &- frame.submitted) / 1_000_000)
        link.send(OpenDisplayWire.video(frame.data, capturedMs: sent - age, sentMs: sent))
    }

    /// Takes up a new bitrate setting.
    func bitrateChanged() {
        lock.lock()
        let encoder = self.encoder
        lock.unlock()
        encoder?.setBitrate(kbps: store.bitrateKbps)
    }

    private func requestKeyFrameWhenDrained() {
        lock.lock()
        let pending = sendLink?.pendingBytes ?? 0
        lock.unlock()
        if pending > 64 * 1024 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.requestKeyFrameWhenDrained() }
        } else {
            requestKeyFrame()
        }
    }

    // MARK: Timers

    private func startTimers() {
        let ping = DispatchSource.makeTimerSource(queue: .main)
        ping.schedule(deadline: .now() + OpenDisplayWire.pingInterval, repeating: OpenDisplayWire.pingInterval)
        ping.setEventHandler { [weak self] in self?.tick() }
        ping.resume()
        let pointer = DispatchSource.makeTimerSource(queue: .main)
        pointer.schedule(deadline: .now() + 0.1, repeating: 1.0 / 60, leeway: .milliseconds(2))
        pointer.setEventHandler { [weak self] in self?.followPointer() }
        pointer.resume()
        timers = [ping, pointer]
    }

    private func stopTimers() {
        for timer in timers { timer.cancel() }
        timers = []
    }

    /// Every two seconds: a ping, and the checks for a link gone quiet and a wait run out.
    private func tick() {
        if let link, linkReady {
            if Date().timeIntervalSince(lastHeard) > OpenDisplayWire.silenceLimit {
                return lose(link, "nothing from the receiver for \(Int(OpenDisplayWire.silenceLimit)) s")
            }
            lock.lock()
            var health = OpenDisplayHealth(capFps: Double(captured) / OpenDisplayWire.pingInterval,
                                           encDrops: earlierEncDrops + (encoder?.droppedFrames ?? 0),
                                           netDrops: netDrops, pending: sendLink?.pendingSends ?? 0)
            captured = 0
            lock.unlock()
            health.inp50 = OpenDisplayHealth.percentile(inputDelays, 0.5)
            health.inp95 = OpenDisplayHealth.percentile(inputDelays, 0.95)
            inputDelays = []
            send(OpenDisplayReply.ping(health))
        } else {
            // Not counted toward the first ping after a reconnect.
            lock.lock()
            captured = 0
            lock.unlock()
            guard let lostAt, Date().timeIntervalSince(lostAt) > Self.grace else { return }
            end(reason: "the receiver didn't come back")
        }
    }

    /// Whether the pointer is drawn into the picture rather than by the receiver: in the login
    /// window agent, which has no AppKit to read the pointer's picture with.
    #if LOGIN_AGENT
    static let drawsPointerInFrames = true
    #else
    static let drawsPointerInFrames = false
    #endif

    private func followPointer() {
        #if !LOGIN_AGENT
        guard let displayID, hasLink, let desktop else { return }
        let (image, position) = cursor.update(displayID: displayID, streamWidth: desktop.streamWidth,
                                              streamHeight: desktop.streamHeight)
        if let image { send(image) }
        guard let position else { return }
        cursorSequence += 1
        if let udp = cursorUDP {
            if !cursorAcked, let first = cursorUDPFirstSent, Date().timeIntervalSince(first) > Self.cursorAckTimeout {
                odLog.debug("\(self.name, privacy: .public): no cursorAck in \(Int(Self.cursorAckTimeout)) s; the pointer stays on TCP")
                closeCursorUDP(keepingPort: true)
            } else {
                if let datagram = OpenDisplayReply.cursorDatagram(at: position, sequence: cursorSequence) {
                    if cursorUDPFirstSent == nil { cursorUDPFirstSent = Date() }
                    udp.send(content: datagram, completion: .idempotent)
                }
                // Until a datagram is known to arrive, the same goes over TCP too.
                if cursorAcked { return }
            }
        }
        send(OpenDisplayReply.cursor(at: position, sequence: cursorSequence))
        #endif
    }

    /// How long a receiver has to say a pointer datagram arrived.
    static let cursorAckTimeout: TimeInterval = 3

    /// Sends pointer positions to `port` over UDP, at the host the connection reached, or
    /// stops with nil; a cable can't carry UDP, and a port that never acknowledged isn't
    /// tried again on the same connection.
    private func offerCursorUDP(_ port: UInt16?) {
        guard let port, store.pointerOverUDP, let tcp = link as? OpenDisplayTCPChannel,
              case let .hostPort(host, _)? = tcp.reachedAddress else { return closeCursorUDP() }
        guard port != cursorUDPPort else { return }
        closeCursorUDP()
        let parameters = NWParameters.udp
        // Ahead of the video on Wi-Fi, which goes as interactive video; left as best effort,
        // the pointer waits behind it.
        parameters.serviceClass = .interactiveVoice
        let udp = NWConnection(host: host, port: NWEndpoint.Port(rawValue: port)!, using: parameters)
        udp.start(queue: .main)
        cursorUDP = udp
        cursorUDPPort = port
        cursorUDPFirstSent = nil
        cursorAcked = false
        odLog.debug("\(self.name, privacy: .public): pointer to UDP \(host.debugDescription, privacy: .public):\(port)")
    }

    private func closeCursorUDP(keepingPort: Bool = false) {
        cursorUDP?.cancel()
        cursorUDP = nil
        cursorAcked = false
        if !keepingPort { cursorUDPPort = nil }
    }
}

// MARK: - The pointer

#if !LOGIN_AGENT
/// The pointer as the receiver draws it: its place in the stream's picture, when it moves,
/// and its picture, when that changes; both turned as the display's picture is.
struct OpenDisplayCursor {
    private var last: CGPoint??
    private var lastImage: Data?
    /// The display's size and turn the picture was sent for: its size goes as a share of
    /// the stream's picture.
    private var imageBounds: CGSize?
    private var imageRotation: DisplayRotation?
    private var checkedImage = Date.distantPast

    mutating func reset() {
        last = nil
        lastImage = nil
        imageBounds = nil
        imageRotation = nil
        checkedImage = .distantPast
    }

    /// The picture to send, framed, if it changed, and where the pointer went if it moved:
    /// a normalized point of a `streamWidth` × `streamHeight` stream, or nil when it left
    /// the display.
    mutating func update(displayID: CGDirectDisplayID, streamWidth: Int, streamHeight: Int) -> (image: Data?, position: CGPoint??) {
        var image: Data?
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width > 0, bounds.height > 0 else { return (nil, nil) }
        let rotation = StreamRotations.shared.rotation(of: displayID)
        func onStream(_ point: CGPoint) -> CGPoint {
            MoonlightPointerMapping.streamPoint(of: point, streamWidth: streamWidth, streamHeight: streamHeight,
                                                bounds: bounds, rotation: rotation)
        }
        if Date().timeIntervalSince(checkedImage) > 0.25 {
            checkedImage = Date()
            // Again when the display changes shape, as when the iPad turns: it may still have
            // had its old size when the stream started again. And when it is turned.
            if let (png, size, hotSpot) = Self.picture(turnedBy: rotation),
               png != lastImage || bounds.size != imageBounds || rotation != imageRotation {
                lastImage = png
                imageBounds = bounds.size
                imageRotation = rotation
                // The share of the stream's picture a box its size on the display takes, its
                // sides traded on a quarter turn.
                let a = onStream(bounds.origin)
                let b = onStream(CGPoint(x: bounds.minX + size.width, y: bounds.minY + size.height))
                let hotSpot = CGPoint(x: hotSpot.x / max(size.width, 1), y: hotSpot.y / max(size.height, 1))
                image = OpenDisplayReply.cursorImage(
                    png: png, size: CGSize(width: abs(b.x - a.x), height: abs(b.y - a.y)),
                    hotSpot: MoonlightPointerMapping.turned(hotSpot, by: rotation))
            }
        }
        let location = CGEvent(source: nil)?.location ?? .zero
        let point: CGPoint? = bounds.contains(location) ? onStream(location) : nil
        let moved: Bool
        switch (last, point) {
        case (nil, _): moved = true
        case let (.some(was?), now?): moved = abs(was.x - now.x) > 0.0002 || abs(was.y - now.y) > 0.0002
        case (.some(nil), nil): moved = false
        default: moved = true
        }
        guard moved else { return (image, nil) }
        last = .some(point)
        return (image, .some(point))
    }

    /// The pointer's picture turned by `rotation`, with its size and hot spot in points the
    /// display's way up.
    private static func picture(turnedBy rotation: DisplayRotation) -> (Data, CGSize, CGPoint)? {
        guard let cursor = NSCursor.currentSystem, let png = png(of: cursor.image, turnedBy: rotation) else { return nil }
        return (png, cursor.image.size, cursor.hotSpot)
    }


    /// `image` as a PNG at twice its size, small enough to send, turned clockwise by
    /// `rotation` as frames are on their way out.
    static func png(of image: NSImage, turnedBy rotation: DisplayRotation) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let turned = rotation.swapsAxes ? NSSize(width: size.height, height: size.width) : size
        for scale in [2.0, 1.0] {
            let width = Int(turned.width * scale), height = Int(turned.height * scale)
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            rep.size = turned
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            // About its middle; clockwise is negative with y up.
            let transform = NSAffineTransform()
            transform.translateX(by: turned.width / 2, yBy: turned.height / 2)
            transform.rotate(byDegrees: -CGFloat(rotation.rawValue))
            transform.translateX(by: -size.width / 2, yBy: -size.height / 2)
            transform.concat()
            image.draw(in: NSRect(origin: .zero, size: size))
            NSGraphicsContext.restoreGraphicsState()
            if let png = rep.representation(using: .png, properties: [:]), png.count <= 24000 {
                return png
            }
        }
        return nil
    }
}
#endif
