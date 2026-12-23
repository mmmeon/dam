//
//  MoonlightHost.swift
//
//  Lets Moonlight find this Mac, pair with it and list what it can stream, speaking the
//  GameStream protocol Moonlight expects of a host (as Sunshine does): Bonjour as
//  _nvstream._tcp, an HTTP server for discovery and pairing, and an HTTPS server, open only
//  to paired devices' certificates, for everything after. Each streaming display is an app;
//  launching one leads to the RTSP handshake (MoonlightRTSP) and the stream (MoonlightStream).
//  Each paired device has a session of its own, up to `maxSessions` at once, with its own
//  RTSP and UDP ports: devices stream side by side, and each sees only its own as running.
//

import Foundation
import Network
import Security
import os.log

private let mlLog = Logger(subsystem: AppIdentity.bundleID, category: "Moonlight")

/// A device paired with the host, known by its certificate.
struct MoonlightClient: Codable, Equatable {
    /// Where it paired from; Moonlight sends no name of its own.
    let name: String
    /// The host name its address last resolved to, as "Robins-iPad".
    var autoName: String?
    /// A name the user gave it in Settings.
    var customName: String?
    let certificate: Data
    let paired: Date
    /// Whether its streams use low-latency rate control; see MoonlightVideoEncoder.
    var lowLatency = true
    /// Whether its mouse, keyboard and text reach the Mac; see MoonlightInputInjector.
    var allowsInput = true
    /// Whether it may stream the login window, over a cable, from the login window agent
    /// (LoginAgentSettings.swift).
    var showsLoginWindow = false

    init(name: String, certificate: Data, paired: Date, lowLatency: Bool = true, allowsInput: Bool = true,
         showsLoginWindow: Bool = false) {
        self.name = name
        self.certificate = certificate
        self.paired = paired
        self.lowLatency = lowLatency
        self.allowsInput = allowsInput
        self.showsLoginWindow = showsLoginWindow
    }

    // Saved under a key of its own since low-latency became the default, so that devices
    // saved with the old default (off) get it too; devices saved before either have none.
    private enum CodingKeys: String, CodingKey {
        case name, autoName, customName, certificate, paired, allowsInput, showsLoginWindow
        case lowLatency = "lowLatencyEncoding"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        autoName = try container.decodeIfPresent(String.self, forKey: .autoName)
        customName = try container.decodeIfPresent(String.self, forKey: .customName)
        certificate = try container.decode(Data.self, forKey: .certificate)
        paired = try container.decode(Date.self, forKey: .paired)
        lowLatency = try container.decodeIfPresent(Bool.self, forKey: .lowLatency) ?? true
        allowsInput = try container.decodeIfPresent(Bool.self, forKey: .allowsInput) ?? true
        showsLoginWindow = try container.decodeIfPresent(Bool.self, forKey: .showsLoginWindow) ?? false
    }

    /// The name shown for it: the user's, else its host name, else where it paired from.
    var label: String { customName ?? autoName ?? name }
}

/// When HEVC is offered, where this Mac encodes it in hardware.
enum MoonlightHEVCOffer: String, CaseIterable {
    case automatic
    case on
    case off

    var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .on: return "On"
        case .off: return "Off"
        }
    }

    var summary: String {
        switch self {
        case .automatic:
            return "Offers HEVC to a device only where this Mac encodes it as quickly as H.264 for that device: " +
                   "holding back no more frames, at least half as many a second."
        case .on: return "Offers HEVC to every device; Moonlight streams it wherever the device decodes it in hardware."
        case .off: return "Streams H.264 only."
        }
    }
}

/// An app Moonlight lists.
struct MoonlightApp: Equatable {
    let id: Int
    let title: String
    /// The display it streams.
    let displayID: CGDirectDisplayID
}

final class MoonlightHost {

    static let serviceType = "_nvstream._tcp"
    /// The versions Sunshine reports. Moonlight picks the pairing hash by the first number
    /// (7 and up: SHA-256) and checks the GameStream version against ones it knows to fail.
    static let appVersion = "7.1.431.-1"
    static let gfeVersion = "3.23.0.74"
    /// The codecs offered to a device with low-latency encoding on or off: H.264, and HEVC
    /// where this Mac encodes it in hardware, as `offer` says. Moonlight takes HEVC whenever
    /// it is offered and the device decodes it in hardware, and HEVC may be the slower codec
    /// to encode: on the Intel test Mac it encodes about 40 frames a second at 1080p (H.264:
    /// 165), holds each frame two frames' time, and has no low-latency rate control.
    static func codecs(lowLatency: Bool, offer: MoonlightHEVCOffer = MoonlightHost.hevcOffer,
                       support: [VideoCodec: VideoCodec.Support] = VideoCodec.support,
                       performance: @autoclosure () -> [VideoCodec: VideoCodec.Performance] = MoonlightHost.measuredPerformance)
        -> [VideoCodec] {
        guard support[.hevc]?.hardware == true else { return [.h264] }
        switch offer {
        case .on: return [.h264, .hevc]
        case .off: return [.h264]
        case .automatic:
            return hevcKeepsUp(lowLatency: lowLatency, support: support, performance: performance()) ? [.h264, .hevc] : [.h264]
        }
    }

    /// Whether HEVC streams to a device at least as quickly as H.264 would: its encoder
    /// holds back no more frames (none with low-latency rate control, which hands each back
    /// as it is encoded), and encodes at least half as many a second.
    static func hevcKeepsUp(lowLatency: Bool, support: [VideoCodec: VideoCodec.Support],
                            performance: [VideoCodec: VideoCodec.Performance]) -> Bool {
        guard let hevc = performance[.hevc], let h264 = performance[.h264] else { return false }
        func held(_ codec: VideoCodec, _ measured: VideoCodec.Performance) -> Int {
            lowLatency && support[codec]?.lowLatency == true ? 0 : measured.heldFrames
        }
        return held(.hevc, hevc) <= held(.h264, h264) && hevc.framesPerSecond >= h264.framesPerSecond / 2
    }

    /// Whether HDR10 is offered: HEVC Main10, which this Mac must make in hardware, unless
    /// HEVC is off. Only a launch that asks for HDR (Moonlight's own setting, which it sends
    /// as hdrMode) gets HEVC for it, whatever Automatic says, so serverinfo offers HEVC and
    /// Main10 then and DESCRIBE decides; without HDR the launch is offered `codecs`.
    static func offersHDR(offer: MoonlightHEVCOffer = MoonlightHost.hevcOffer,
                          support: [VideoCodec: VideoCodec.Support] = VideoCodec.support) -> Bool {
        #if LOGIN_AGENT
        // The agent's capture is SDR only (SharedScreenCapture.hdrMetadata).
        return false
        #else
        return offer != .off && support[.hevc].map { $0.hardware && $0.main10 } == true
        #endif
    }

    /// ServerCodecModeSupport's bit for HEVC Main10 (SCM_HEVC_MAIN10).
    static let main10CodecMode = 0x0200

    /// What serverinfo offers: the device's codecs, and HEVC with Main10 where HDR is offered.
    static func codecModes(_ codecs: [VideoCodec], hdr: Bool) -> Int {
        codecs.reduce(0) { $0 | $1.moonlightCodecMode } | (hdr ? VideoCodec.hevc.moonlightCodecMode | main10CodecMode : 0)
    }

    /// When HEVC is offered; see `codecs`.
    static var hevcOffer: MoonlightHEVCOffer {
        get { UserDefaults.dam.string(forKey: hevcOfferKey).flatMap(MoonlightHEVCOffer.init(rawValue:)) ?? .automatic }
        set {
            UserDefaults.dam.set(newValue.rawValue, forKey: hevcOfferKey)
            if newValue == .automatic { measureEncoders() }
        }
    }
    private static let hevcOfferKey = "\(AppIdentity.shortID).moonlight.hevc"

    /// Finds what the encoders do before a device asks, off the main queue; measured only
    /// where Automatic needs it, and then only once for the Mac (see VideoCodec.performance).
    static func measureEncoders() {
        DispatchQueue.global(qos: .utility).async {
            guard VideoCodec.support[.hevc]?.hardware == true, hevcOffer == .automatic else { return }
            _ = VideoCodec.performance
            measured.lock()
            isMeasured = true
            measured.unlock()
        }
    }

    private static let measured = NSLock()
    private static var isMeasured = false

    /// The encoders' performance once `measureEncoders` has it, and none before: read on the
    /// main queue while the first measurement runs (about a second, after a macOS update), it
    /// would hold the queue until done. A device asking meanwhile is offered H.264 alone.
    static var measuredPerformance: [VideoCodec: VideoCodec.Performance] {
        measured.lock()
        defer { measured.unlock() }
        return isMeasured ? VideoCodec.performance : [:]
    }

    private static let enabledKey = "\(AppIdentity.shortID).moonlight.enabled"
    static let uniqueIDKey = "\(AppIdentity.shortID).moonlight.uniqueID"
    private static let allowsPairingKey = "\(AppIdentity.shortID).moonlight.allowsPairing"
    private static let isAdvertisedKey = "\(AppIdentity.shortID).moonlight.advertised"

    /// Whether the user turned hosting on; it starts with the app then.
    static var isEnabled: Bool {
        get { UserDefaults.dam.bool(forKey: enabledKey) }
        set { UserDefaults.dam.set(newValue, forKey: enabledKey) }
    }

    /// Whether an external Sunshine streams instead, with DAM's own host off so it can have
    /// the ports; DAM then makes and places displays for Sunshine's streams (RemoteSessions.swift).
    static var usesExternalSunshine: Bool {
        get { UserDefaults.dam.bool(forKey: externalSunshineKey) }
        set { UserDefaults.dam.set(newValue, forKey: externalSunshineKey) }
    }
    private static let externalSunshineKey = "\(AppIdentity.shortID).moonlight.externalSunshine"

    /// Whether a device not yet paired may ask to pair; when not, only paired devices connect.
    static var allowsPairing: Bool {
        get { UserDefaults.dam.object(forKey: allowsPairingKey) as? Bool ?? true }
        set { UserDefaults.dam.set(newValue, forKey: allowsPairingKey) }
    }

    /// Whether Moonlight finds the host by itself over Bonjour; when not, it is added by address.
    static var isAdvertised: Bool {
        get { UserDefaults.dam.object(forKey: isAdvertisedKey) as? Bool ?? true }
        set { UserDefaults.dam.set(newValue, forKey: isAdvertisedKey) }
    }

    /// Whether Moonlight also lists the Mac's own displays, not only DAM's streaming ones:
    /// the only ones that can show HDR, as macOS's virtual displays can't. Off unless turned
    /// on, as it lets every paired device watch and use the Mac's own screens.
    static var listsOwnDisplays: Bool {
        get { UserDefaults.dam.bool(forKey: listsOwnDisplaysKey) }
        set { UserDefaults.dam.set(newValue, forKey: listsOwnDisplaysKey) }
    }
    private static let listsOwnDisplaysKey = "\(AppIdentity.shortID).moonlight.ownDisplays"

    /// The app IDs of the Mac's own displays `listed`, in order, by unit number, which stays
    /// with a display while the Mac's set of displays does; past streaming displays' and New
    /// Display's. A virtual display made again can take a unit number another display has (as
    /// OpenDisplay found), and two apps can't share an ID: the display with the lower ID keeps
    /// it, and the other takes the next one no display has by its unit number, so that no
    /// other display's moves. `others`, the displays not listed for now (as one mirroring),
    /// keep theirs for when they are again.
    static func ownDisplayAppIDs(_ listed: [CGDirectDisplayID], others: [CGDirectDisplayID] = [],
                                 unitNumber: (CGDirectDisplayID) -> UInt32 = CGDisplayUnitNumber) -> [Int] {
        func byUnit(_ id: CGDirectDisplayID) -> Int { 1000 + Int(unitNumber(id)) }
        var holders: [Int: CGDirectDisplayID] = [:]
        for id in Set(listed + others).sorted() where holders[byUnit(id)] == nil { holders[byUnit(id)] = id }
        var taken = Set(holders.keys)
        var moved: [CGDirectDisplayID: Int] = [:]
        for id in Set(listed).sorted() where holders[byUnit(id)] != id {
            var appID = byUnit(id) + 1
            while taken.contains(appID) { appID += 1 }
            taken.insert(appID)
            moved[id] = appID
        }
        return listed.map { moved[$0] ?? byUnit($0) }
    }

    /// Whether it hosts, or is to once the ports are free.
    private(set) var isRunning = false
    /// Whether both servers are accepting connections.
    var isListening: Bool { !listeners.isEmpty && readyListeners.count == listeners.count }
    /// Why hosting stopped, when it did on its own.
    private(set) var lastError: String?
    private(set) var clients: [MoonlightClient] = []
    /// The streaming displays Moonlight lists, besides New Display.
    var apps: [MoonlightApp] = []
    /// The app that makes a display for the stream: New Display.
    static let newDisplayAppID = 100
    /// The most devices streaming at once, as many as there may be streaming displays.
    /// Each has an encoder of its own; on an Intel Mac a fourth slows the others' slowest frames.
    static let maxSessions = 4

    /// Makes a streaming display for a stream of the size and rate given, and calls back with
    /// its ID once placed, or nil if none could be made.
    var makeDisplay: ((_ identity: StreamingDisplayIdentity, _ width: Int, _ height: Int, _ fps: Int,
                       _ done: @escaping (CGDirectDisplayID?) -> Void) -> Void)?
    /// Removes a streaming display made for a stream.
    var removeDisplay: ((CGDirectDisplayID) -> Void)?
    /// Changes a streaming display made for a stream to the size and rate given, in place, and
    /// calls back with whether it could.
    var resizeDisplay: ((_ id: CGDirectDisplayID, _ width: Int, _ height: Int, _ fps: Int,
                         _ done: @escaping (Bool) -> Void) -> Void)?
    /// Whether another server streams a display too, as the browser stream may one made
    /// here, which it lists: such a display is neither resized nor removed here.
    var othersStream: (CGDirectDisplayID) -> Bool = { _ in false }
    /// Hands a display made here, that no device needs now, to the other server streaming it.
    var handOverDisplay: ((CGDirectDisplayID) -> Void)?
    /// Whether a connection from `endpoint` is served at all: every one in DAM, only those
    /// over a cable in the login window agent (CableLinks.swift).
    var admits: (NWEndpoint) -> Bool = { _ in true }
    /// Whether devices may pair here, as well as `allowsPairing` says: never in the login
    /// window agent, where no one could type the PIN.
    var pairs = true

    /// Asks the user for the PIN Moonlight shows on the device at `address`. The answer is
    /// nil when they decline. `isCurrent` says whether the request still waits for its PIN, for
    /// a prompt shown later to check. Called on the main queue.
    var requestPIN: ((_ address: String, _ isCurrent: @escaping () -> Bool,
                      _ answer: @escaping (String?) -> Void) -> Void)?
    /// The device asking to pair gave up before the PIN was typed.
    var pairingAbandoned: (() -> Void)?
    /// Something the menu shows changed.
    var onChange: (() -> Void)?

    let httpPort: NWEndpoint.Port
    let httpsPort: NWEndpoint.Port
    let rtspPort: NWEndpoint.Port
    /// Where the host's key and certificate and the paired devices are kept.
    let directory: URL
    /// Whether it advertises itself over Bonjour.
    let advertises: Bool
    /// How many connections may be open, and how long each may take to ask, across all ports.
    let limits: MoonlightConnectionLimits

    /// GameStream's ports by default, which Moonlight tries first. `promptLimits` is shared
    /// with the browser stream's pairing, so that the two together bring up no more prompts.
    init(httpPort: NWEndpoint.Port = 47989, httpsPort: NWEndpoint.Port = 47984, rtspPort: NWEndpoint.Port = 48010,
         directory: URL = MoonlightHost.defaultDirectory, advertises: Bool = true,
         limits: MoonlightConnectionLimits = MoonlightConnectionLimits(),
         promptLimits: PairingPromptLimits = PairingPromptLimits()) {
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.rtspPort = rtspPort
        self.directory = directory
        self.advertises = advertises
        self.limits = limits
        self.promptLimits = promptLimits
        http = MoonlightHTTPConnections(limits: limits)
        rtsps = (0..<Self.maxSessions).map { _ in MoonlightRTSP(limits: limits) }
        http.onRequest = { [weak self] head, connection, secure in self?.answer(head, on: connection, secure: secure) }
        http.onClose = { [weak self] connection in
            if let self, self.waitingForPIN === connection { self.abandonPairing() }
        }
    }

    private var identity: (key: SecKey, certificate: Data, secIdentity: SecIdentity)?
    private var listeners: [NWListener] = []
    /// The listener Bonjour advertises, while running.
    private var httpListener: NWListener?
    private var readyListeners: Set<ObjectIdentifier> = []
    private let restarts = MoonlightListenerRestarts()
    /// The HTTP and HTTPS connections being served.
    private let http: MoonlightHTTPConnections
    private var pairing: MoonlightPairing?
    /// Where the pairing in progress was asked from, which alone may take its next steps.
    private var pairingAddress = ""
    /// When it was asked for, or its PIN typed; another device may begin once that is
    /// `pairingTimeout` ago.
    private var pairingStarted = Date.distantPast
    /// How long a pairing holds others off once its PIN is typed: Moonlight takes the steps
    /// after it within a second or two.
    static let pairingTimeout: TimeInterval = 60
    /// How often the PIN prompt may come up.
    let promptLimits: PairingPromptLimits
    /// The first pairing request, answered once the user has typed the PIN.
    private var waitingForPIN: NWConnection?
    /// One handshake server per session, each on a port of its own: RTSP carries no token
    /// before SETUP to tell sessions apart by.
    private let rtsps: [MoonlightRTSP]

    /// One device's launch, from /launch or /resume until /cancel, and its stream.
    private final class Session {
        let certificate: Data
        var launch: MoonlightLaunch
        var stream: MoonlightStream?

        init(certificate: Data, launch: MoonlightLaunch) {
            self.certificate = certificate
            self.launch = launch
        }

        /// Stops its stream, if one is running.
        func endStream() {
            stream?.stop()
            stream = nil
        }
    }

    private var sessions: [Session] = []
    /// What the devices launched, oldest first; serverinfo shows each its own as running.
    var launches: [MoonlightLaunch] { sessions.map(\.launch) }
    /// Why the last stream ended, when it ended on its own.
    private(set) var lastStreamEnd: String?

    /// The paired devices with a launch, oldest first.
    var streamingClients: [MoonlightClient] {
        sessions.compactMap { client(for: $0.certificate) }
    }

    /// The RTSP port of session `slot`.
    func rtspPort(slot: Int) -> NWEndpoint.Port { NWEndpoint.Port(rawValue: rtspPort.rawValue + UInt16(slot))! }

    private func session(for certificate: Data?) -> Session? {
        sessions.first { $0.certificate == certificate }
    }

    /// The paired device with `certificate`, if there is one.
    private func client(for certificate: Data?) -> MoonlightClient? {
        clientIndex(for: certificate).map { clients[$0] }
    }

    private func clientIndex(for certificate: Data?) -> Int? {
        clients.firstIndex { $0.certificate == certificate }
    }

    // MARK: - Starting and stopping

    /// Starts the servers and advertises the host, once the ports of a stop just before are
    /// free. Runs on the main queue.
    func start() {
        guard !isRunning else { return }
        do {
            identity = try loadIdentity()
        } catch {
            mlLog.error("start: \(String(describing: error), privacy: .public)")
            return stop(error: Spoken.moonlightCouldNotStart(error.localizedDescription))
        }
        clients = loadClients()
        Self.measureEncoders()
        isRunning = true
        lastError = nil
        restarts.open { [weak self] in self?.listen() }
        mlLog.debug("hosting as \(Self.hostName, privacy: .public)")
        onChange?()
    }

    /// Opens the listeners.
    private func listen() {
        guard isRunning, let identity else { return }
        do {
            let http = NWParameters.tcp
            http.allowLocalEndpointReuse = true
            // Each frame goes out the moment it is ready, not held for an acknowledgement.
            (http.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
            let httpListener = try NWListener(using: http, on: httpPort)
            httpListener.service = service
            self.httpListener = httpListener
            let httpsListener = try NWListener(using: tlsParameters(identity: identity.secIdentity), on: httpsPort)
            let rtspListeners = try (0..<Self.maxSessions).map { try NWListener(using: http, on: rtspPort(slot: $0)) }
            listeners = [httpListener, httpsListener] + rtspListeners
            for (slot, rtsp) in rtsps.enumerated() {
                rtsp.launch = { [weak self] in self?.sessions.first { $0.launch.slot == slot }?.launch }
                rtsp.announce = { [weak self] launch, config in
                    guard let self else { return "Stopped" }
                    return self.startStream(launch, config)
                }
                rtspListeners[slot].newConnectionHandler = { [weak self, weak rtsp] connection in
                    guard self?.admits(connection.endpoint) == true else { return connection.cancel() }
                    rtsp?.accept(connection)
                }
            }
            for listener in listeners {
                let secure = listener === httpsListener
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self, let listener, self.listeners.contains(where: { $0 === listener }) else { return }
                    switch state {
                    case .ready:
                        self.readyListeners.insert(ObjectIdentifier(listener))
                    case .failed(let error):
                        mlLog.error("listener failed: \(String(describing: error), privacy: .public)")
                        if self.restarts.retries(error, closing: self.listeners, open: { [weak self] in self?.listen() }) {
                            self.listeners = []
                            self.httpListener = nil
                            self.readyListeners = []
                            // Those a sibling took meanwhile go with it; devices try again.
                            self.http.closeAll()
                            self.rtsps.forEach { $0.closeAll() }
                        } else {
                            self.stop(error: Self.describe(error))
                        }
                    default:
                        break
                    }
                }
                if listener === httpListener || listener === httpsListener {
                    listener.newConnectionHandler = { [weak self] connection in
                        guard let self, self.admits(connection.endpoint) else { return connection.cancel() }
                        self.http.accept(connection, secure: secure)
                    }
                }
                listener.start(queue: .main)
            }
        } catch {
            mlLog.error("listen: \(String(describing: error), privacy: .public)")
            stop(error: Spoken.moonlightCouldNotStart(error.localizedDescription))
        }
    }

    func stop() { stop(error: nil) }

    private func stop(error: String?) {
        restarts.stop(listeners, failed: error != nil)
        listeners = []
        httpListener = nil
        readyListeners = []
        http.closeAll()
        rtsps.forEach { $0.closeAll() }
        for session in sessions { endLaunch(of: session.certificate) }
        if let waiting = waitingForPIN {
            waitingForPIN = nil
            waiting.cancel()
            pairingAbandoned?()
        }
        pairing = nil
        isRunning = false
        lastError = error
        onChange?()
    }

    /// What Bonjour advertises: the host, unless it is not to be.
    private var service: NWListener.Service? {
        advertises && Self.isAdvertised ? NWListener.Service(name: Self.hostName, type: Self.serviceType) : nil
    }

    /// Advertises the host, or stops, as `isAdvertised` now says; streams carry on.
    func updateAdvertising() {
        httpListener?.service = service
    }

    /// Unpairs `client`: it has to pair again to connect.
    func forget(_ client: MoonlightClient) {
        endLaunch(of: client.certificate)
        clients.removeAll { $0.certificate == client.certificate }
        saveClients()
        onChange?()
    }

    /// Names `client` as the user typed it; blank goes back to its own name.
    func rename(_ client: MoonlightClient, to name: String) {
        guard let index = clientIndex(for: client.certificate) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        clients[index].customName = trimmed.isEmpty ? nil : trimmed
        saveClients()
        onChange?()
    }

    /// Names the device with `certificate` after the host name `address` resolves back to,
    /// looked up off the main queue (a name not found takes mDNS a few seconds); it keeps
    /// the name it has when there is none.
    private func nameClient(_ certificate: Data, at address: String) {
        guard !address.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let name = Self.deviceName(resolving: address) else { return }
            DispatchQueue.main.async {
                guard let self, let index = self.clientIndex(for: certificate),
                      self.clients[index].autoName != name else { return }
                self.clients[index].autoName = name
                self.saveClients()
                self.onChange?()
            }
        }
    }

    /// The host name an IP address resolves back to, without its domain: "Robins-iPad" for
    /// Robins-iPad.local; "This Mac" for one of the Mac's own.
    static func deviceName(resolving address: String) -> String? {
        if address.hasPrefix("127.") || address == "::1" || LocalNetwork.ownAddresses().contains(address) {
            return "This Mac"
        }
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, nil, &hints, &info) == 0, let first = info else { return nil }
        defer { freeaddrinfo(info) }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &host, socklen_t(host.count),
                          nil, 0, NI_NAMEREQD) == 0 else { return nil }
        return shortHostName(String(cString: host))
    }

    /// A host name without its domain; nil for one that is an address written out.
    static func shortHostName(_ host: String) -> String? {
        let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard !trimmed.isEmpty, IPv4Address(trimmed) == nil, IPv6Address(trimmed) == nil,
              let first = trimmed.split(separator: ".").first, !first.isEmpty else { return nil }
        return String(first)
    }

    /// Sets whether `client`'s streams use low-latency rate control, from its next stream on.
    func setLowLatency(_ lowLatency: Bool, for client: MoonlightClient) {
        guard let index = clientIndex(for: client.certificate) else { return }
        clients[index].lowLatency = lowLatency
        saveClients()
        onChange?()
    }

    /// Sets whether `client` may stream the login window; the agent's copy is DAM's to update.
    func setShowsLoginWindow(_ shows: Bool, for client: MoonlightClient) {
        guard let index = clientIndex(for: client.certificate) else { return }
        clients[index].showsLoginWindow = shows
        saveClients()
        onChange?()
    }

    /// Sets whether `client`'s mouse, keyboard and text reach the Mac, its stream's at once.
    func setAllowsInput(_ allowsInput: Bool, for client: MoonlightClient) {
        guard let index = clientIndex(for: client.certificate) else { return }
        clients[index].allowsInput = allowsInput
        session(for: client.certificate)?.stream?.allowsInput = allowsInput
        saveClients()
        onChange?()
    }

    /// Whether display `id` is online. Not DisplayArrangement's list, which the login window
    /// agent doesn't build with.
    private static func isOnline(_ id: CGDirectDisplayID) -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(32, &ids, &count)
        return ids.prefix(Int(count)).contains(id)
    }

    static var hostName: String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    private static func describe(_ error: NWError) -> String {
        if case .posix(.EADDRINUSE) = error { return Spoken.moonlightPortsInUse }
        return Spoken.moonlightStopped(error.localizedDescription)
    }

    // MARK: - Connections

    private struct Request {
        let path: String
        let query: [String: String]
    }

    /// Answers a request's head.
    private func answer(_ head: String, on connection: NWConnection, secure: Bool) {
        guard let parsed = MoonlightHTTPConnections.parse(head), parsed.method == "GET" else {
            return send(status: "400 Bad Request", to: connection)
        }
        let certificate = secure ? Self.peerCertificate(of: connection) : nil
        handle(Request(path: parsed.path, query: parsed.query), on: connection, secure: secure, certificate: certificate)
    }

    private static func peerCertificate(of connection: NWConnection) -> Data? {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        else { return nil }
        var leaf: Data?
        sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { certificate in
            if leaf == nil { leaf = SecCertificateCopyData(sec_certificate_copy_ref(certificate).takeRetainedValue()) as Data }
        }
        return leaf
    }

    /// The IP address of `endpoint`, IPv4 written as IPv6 as plain IPv4, without a zone.
    static func address(_ endpoint: NWEndpoint?) -> String {
        guard case .hostPort(let host, _) = endpoint else { return "" }
        var text = "\(host)"
        if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
        if text.hasPrefix("::ffff:") { text.removeFirst("::ffff:".count) }
        return text
    }

    // MARK: - Requests

    private func handle(_ request: Request, on connection: NWConnection, secure: Bool, certificate: Data?) {
        mlLog.debug("\(secure ? "https" : "http", privacy: .public) \(request.path, privacy: .public)")
        // Over HTTPS, only paired devices. Moonlight takes a 401 to mean unpaired and asks
        // again over HTTP.
        if secure && client(for: certificate) == nil {
            return reply(Self.xml(status: 401, message: "The client is not authorized. Certificate verification failed."),
                         to: connection)
        }
        switch request.path {
        case "/serverinfo":
            reply(serverInfo(paired: secure, launch: secure ? session(for: certificate)?.launch : nil,
                             codecs: Self.codecs(lowLatency: client(for: certificate)?.lowLatency ?? true),
                             hdr: Self.offersHDR(),
                             localAddress: Self.address(connection.currentPath?.localEndpoint)),
                  to: connection)
        case "/pair" where secure:
            // The last step: the device reached the HTTPS server with the paired certificate.
            reply(Self.xml(["paired": "1"]), to: connection)
        case "/pair":
            handlePair(request.query, on: connection)
        case "/unpair" where !secure:
            // Moonlight sends this when pairing fails on its side, a wrong PIN among others;
            // only from the device pairing does it end the pairing.
            if Self.address(connection.endpoint) == pairingAddress { pairing = nil }
            reply(Self.xml([:]), to: connection)
        case "/applist" where secure:
            reply(appList(), to: connection)
        case "/launch" where secure, "/resume" where secure:
            launchApp(request, resume: request.path == "/resume", certificate: certificate, on: connection)
        case "/cancel" where secure:
            // Free before answering: Moonlight asks for serverinfo next and expects it so.
            if let certificate { endLaunch(of: certificate) }
            onChange?()
            reply(Self.xml(["cancel": "1"]), to: connection)
        default:
            send(status: "404 Not Found", to: connection)
        }
    }

    private func handlePair(_ query: [String: String], on connection: NWConnection) {
        // The steps after the first come only from where pairing was asked: anyone else's
        // is refused without ending it.
        let fromPairer = Self.address(connection.endpoint) == pairingAddress
        do {
            if query["phrase"] == "getservercert" {
                try beginPairing(query, on: connection)
            } else if !fromPairer {
                mlLog.debug("pairing step refused: \(Self.address(connection.endpoint), privacy: .public) is not pairing")
                reply(Self.xml(status: 400, message: "Not pairing", fields: ["paired": "0"]), to: connection)
            } else if let challenge = query["clientchallenge"].flatMap(MoonlightCrypto.data(hex:)) {
                let response = try currentPairing().respond(toClientChallenge: challenge)
                reply(Self.xml(["paired": "1", "challengeresponse": MoonlightCrypto.hex(response)]), to: connection)
            } else if let response = query["serverchallengeresp"].flatMap(MoonlightCrypto.data(hex:)) {
                let secret = try currentPairing().pairingSecret(forServerChallengeResponse: response)
                reply(Self.xml(["paired": "1", "pairingsecret": MoonlightCrypto.hex(secret)]), to: connection)
            } else if let secret = query["clientpairingsecret"].flatMap(MoonlightCrypto.data(hex:)) {
                let session = try currentPairing()
                pairing = nil
                let verified = try session.verify(clientPairingSecret: secret)
                if verified { addClient(session.clientCertificate) }
                mlLog.debug("pairing with \(self.pairingAddress, privacy: .public): \(verified ? "paired" : "refused", privacy: .public)")
                reply(Self.xml(["paired": verified ? "1" : "0"]), to: connection)
            } else {
                throw MoonlightPairing.Failure.badParameter
            }
        } catch {
            mlLog.error("pair: \(String(describing: error), privacy: .public)")
            if fromPairer { pairing = nil }
            reply(Self.xml(status: 400, message: "Pairing failed", fields: ["paired": "0"]), to: connection)
        }
    }

    // MARK: - Streaming

    /// Starts (or, on resume, restarts) the app Moonlight picked; the stream follows the RTSP
    /// handshake Moonlight performs next, at the address it reached this host on and the
    /// RTSP port of the device's session.
    ///
    /// A streaming display the user made streams as it is. New Display, or a display that is
    /// gone (Moonlight keeps listing apps from before), gets a display made at the stream's
    /// size, which /cancel removes; a resume keeps streaming the display it had, changed in
    /// place to the size asked for now, which Moonlight's settings may have changed. Each
    /// device's launch is its own: another device's goes on streaming.
    private func launchApp(_ request: Request, resume: Bool, certificate: Data?, on connection: NWConnection) {
        guard let certificate else { return reply(Self.xml(status: 401, message: "No certificate"), to: connection) }
        guard let key = request.query["rikey"].flatMap(MoonlightCrypto.data(hex:)), key.count == 16 else {
            return reply(Self.xml(status: 400, message: "Missing key"), to: connection)
        }
        // The stream's sockets are IPv4 only: refused now, rather than ending ten seconds in
        // with Moonlight never having asked for video.
        guard !Self.address(connection.currentPath?.localEndpoint).contains(":") else {
            mlLog.debug("launch refused: reached over IPv6")
            return reply(Self.xml(status: 503, message: "\(AppIdentity.name) streams over IPv4 only. " +
                                                       "Add this Mac to Moonlight by its IPv4 address."), to: connection)
        }
        guard session(for: certificate) != nil || sessions.count < Self.maxSessions else {
            mlLog.debug("launch refused: \(Self.maxSessions) devices streaming")
            return reply(Self.xml(status: 503, message: "\(AppIdentity.name) is already streaming to \(Self.maxSessions) devices."),
                         to: connection)
        }
        // Signed, as Moonlight prints it; the bits are what count.
        let keyID = UInt32(bitPattern: request.query["rikeyid"].flatMap { Int32($0) } ?? 0)
        let current = session(for: certificate)?.launch
        let appID = request.query["appid"].flatMap(Int.init) ?? current?.appID ?? Self.newDisplayAppID
        let address = Self.address(connection.currentPath?.localEndpoint)
        let peer = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        let lowLatency = client(for: certificate)?.lowLatency ?? true
        // Moonlight asks for HDR with its own setting on and a decoder for it.
        let hdr = request.query["hdrMode"] == "1" && Self.offersHDR()
        let encryption = MoonlightStream.videoEncryption
        let answer = { [weak self] (launch: MoonlightLaunch) in
            guard let self else { return }
            // Hosting stopped, or the device was unpaired, while a display was made for it.
            guard self.isRunning, self.client(for: certificate) != nil else {
                if launch.ownsDisplay, !self.sessions.contains(where: { $0.launch.displayID == launch.displayID }) {
                    self.release(display: launch.displayID)
                }
                return self.reply(Self.xml(status: 503, message: "\(AppIdentity.name) is not hosting."), to: connection)
            }
            var launch = launch
            launch.lowLatency = lowLatency
            launch.codecs = Self.codecs(lowLatency: lowLatency)
            if hdr && !launch.codecs.contains(.hevc) { launch.codecs.append(.hevc) }
            launch.offersHDR = hdr
            launch.offersEncryptedVideo = encryption.offers(to: peer)
            launch.requiresEncryptedVideo = encryption == .always
            launch.clientAddress = Self.address(peer)
            launch.link = StreamLink.of(peer)
            // Where it streams from now may have a name, or a better one than where it paired.
            self.nameClient(certificate, at: launch.clientAddress)
            if let session = self.session(for: certificate) {
                session.endStream()
                // Another launch of the device's, answered first, may have made a display.
                if session.launch.displayID != launch.displayID { self.letGo(of: session.launch, by: session) }
                launch.slot = session.launch.slot
                session.launch = launch
            } else {
                // Another device may have taken the last session while a display was made.
                let taken = Set(self.sessions.map(\.launch.slot))
                guard let slot = (0..<Self.maxSessions).first(where: { !taken.contains($0) }) else {
                    if launch.ownsDisplay { self.release(display: launch.displayID) }
                    return self.reply(Self.xml(status: 503, message: "\(AppIdentity.name) is already streaming to \(Self.maxSessions) devices."),
                                      to: connection)
                }
                launch.slot = slot
                self.sessions.append(Session(certificate: certificate, launch: launch))
            }
            self.lastStreamEnd = nil
            self.onChange?()
            self.reply(Self.xml(["sessionUrl0": "rtsp://\(address):\(self.rtspPort(slot: launch.slot).rawValue)",
                                 resume ? "resume" : "gamesession": "1"]), to: connection)
        }
        let mode = (request.query["mode"] ?? "").split(separator: "x").compactMap { Int($0) }
        let sizes = MoonlightStreamConfig.sizes
        let size = mode.count == 3 && sizes.contains(mode[0]) && sizes.contains(mode[1])
            ? (mode[0], mode[1], min(max(mode[2], 30), MoonlightStreamConfig.rates.upperBound)) : nil
        let makeNew = { [weak self] in
            guard let self else { return }
            self.endLaunch(of: certificate)
            if appID != Self.newDisplayAppID, let app = self.apps.first(where: { $0.id == appID }) {
                mlLog.debug("launch \(app.title, privacy: .public)")
                return answer(MoonlightLaunch(appID: appID, displayID: app.displayID, key: key, keyID: keyID))
            }
            guard let (width, height, fps) = size, let makeDisplay = self.makeDisplay else {
                return self.reply(Self.xml(status: 400, message: "Missing the stream's size"), to: connection)
            }
            mlLog.debug("launch: making a \(width)×\(height)@\(fps) display")
            let identity = StreamingDisplayIdentity(device: self.client(for: certificate)?.label ?? "Device", through: "Moonlight",
                                                    seed: "moonlight/\(certificate.base64EncodedString())")
            makeDisplay(identity, width, height, fps) { [weak self] id in
                guard let self else { return }
                guard let id else {
                    return self.reply(Self.xml(status: 503, message: "\(AppIdentity.name) could not make a display."),
                                      to: connection)
                }
                answer(MoonlightLaunch(appID: appID, displayID: id, key: key, keyID: keyID, ownsDisplay: true))
            }
        }
        let listed = appID == Self.newDisplayAppID ? nil : apps.first(where: { $0.id == appID })?.displayID
        guard let current, current.appID == appID || current.displayID == listed,
              Self.isOnline(current.displayID) else { return makeNew() }
        mlLog.debug("\(resume ? "resume" : "launch", privacy: .public) on display \(current.displayID)")
        let reuse = { [weak self] in
            guard let self else { return }
            // Ended while the display changed size, and the display with it.
            guard let session = self.session(for: certificate) else {
                return self.reply(Self.xml(status: 503, message: "The stream ended."), to: connection)
            }
            // Owned by now, should another device's launch have handed it on.
            answer(MoonlightLaunch(appID: appID, displayID: current.displayID, key: key, keyID: keyID,
                                   ownsDisplay: session.launch.ownsDisplay))
        }
        // A display another device is streaming keeps its size, a browser among them.
        let shared = sessions.contains { $0.certificate != certificate && $0.launch.displayID == current.displayID }
            || othersStream(current.displayID)
        guard current.ownsDisplay, !shared, let (width, height, fps) = size, let resizeDisplay else { return reuse() }
        // Not captured while it changes size.
        endStream(of: certificate)
        resizeDisplay(current.displayID, width, height, fps) { resized in
            if resized { return reuse() }
            mlLog.debug("could not resize display \(current.displayID); making another")
            makeNew()
        }
    }

    /// The paired devices streaming display `id`, oldest first, each with its link.
    func streams(on id: CGDirectDisplayID) -> [(client: MoonlightClient, link: StreamLink?)] {
        sessions.filter { $0.launch.displayID == id }.compactMap { session in
            client(for: session.certificate).map { ($0, session.launch.link) }
        }
    }

    /// The link `client` streams over, while it streams.
    func link(of client: MoonlightClient) -> StreamLink? {
        session(for: client.certificate)?.launch.link
    }

    /// Whether a device's launch streams display `id`.
    func streams(display id: CGDirectDisplayID) -> Bool {
        sessions.contains { $0.launch.displayID == id }
    }

    /// Takes display `id`, made elsewhere for a stream (the browser's) and no longer needed
    /// there, as made for the first device streaming it: it goes once no device streams it.
    func adopt(display id: CGDirectDisplayID) {
        guard !sessions.contains(where: { $0.launch.displayID == id && $0.launch.ownsDisplay }) else { return }
        if let heir = sessions.first(where: { $0.launch.displayID == id }) {
            heir.launch.ownsDisplay = true
        } else {
            // No device streams it any longer, after all.
            release(display: id)
        }
    }

    /// The streaming display `id` is gone, however it went: a launch streaming it no longer
    /// has it, so its ID, which a later display may take, is neither removed nor resized
    /// later, and a resume makes a display again.
    func displayGone(_ id: CGDirectDisplayID) {
        for session in sessions where session.launch.displayID == id {
            session.launch.displayID = kCGNullDirectDisplay
            session.launch.ownsDisplay = false
        }
    }

    /// Ends a device's launch: its stream, and the display made for it, unless another
    /// device streams that display too, which then has it.
    func endLaunch(of certificate: Data) {
        guard let index = sessions.firstIndex(where: { $0.certificate == certificate }) else { return }
        let session = sessions.remove(at: index)
        session.endStream()
        letGo(of: session.launch, by: session)
    }

    /// Lets go of the display `launch` was made for, as `session` no longer streams it:
    /// another device streaming it has it next, or the other server streaming it, or it is
    /// removed.
    private func letGo(of launch: MoonlightLaunch, by session: Session) {
        guard launch.ownsDisplay else { return }
        if let heir = sessions.first(where: { $0 !== session && $0.launch.displayID == launch.displayID }) {
            heir.launch.ownsDisplay = true
        } else {
            release(display: launch.displayID)
        }
    }

    /// A display made here that no device streams goes to the other server streaming it,
    /// which has it next, or is removed.
    private func release(display id: CGDirectDisplayID) {
        if othersStream(id) {
            mlLog.debug("handing display \(id) over to its other stream")
            handOverDisplay?(id)
        } else {
            removeDisplay?(id)
        }
    }

    /// Starts the stream ANNOUNCE asked for, in the launch's session; returns why it could
    /// not, or nil.
    private func startStream(_ launch: MoonlightLaunch, _ config: MoonlightStreamConfig) -> String? {
        guard let session = sessions.first(where: { $0.launch.sessionID == launch.sessionID }) else { return "No launch" }
        guard !session.launch.announced else { return "Already started" }
        session.endStream()
        var config = config
        config.lowLatency = launch.lowLatency
        do {
            let stream = try MoonlightStream(config: config, displayID: launch.displayID, key: launch.key,
                                             keyID: launch.keyID, pingPayload: launch.pingPayload,
                                             connectData: launch.connectData, clientAddress: launch.clientAddress,
                                             ports: launch.ports,
                                             allowsInput: client(for: session.certificate)?.allowsInput ?? true)
            stream.onEnd = { [weak self, weak session, weak stream] reason in
                guard let self, let session, let stream, session.stream === stream else { return }
                session.stream = nil
                self.lastStreamEnd = reason
                self.onChange?()
            }
            session.stream = stream
            session.launch.announced = true
            stream.start()
            return nil
        } catch {
            return "\(error)"
        }
    }

    private func endStream(of certificate: Data) {
        session(for: certificate)?.endStream()
    }

    private func currentPairing() throws -> MoonlightPairing {
        guard let pairing, waitingForPIN == nil else { throw MoonlightPairing.Failure.outOfOrder }
        return pairing
    }

    /// Starts pairing and asks the user for the PIN; the request is answered once they have.
    private func beginPairing(_ query: [String: String], on connection: NWConnection) throws {
        guard let identity else { throw MoonlightPairing.Failure.outOfOrder }
        let address = Self.address(connection.endpoint)
        // Nor while another device takes the steps after its PIN.
        let othersPairing = pairing != nil && address != pairingAddress
            && Date().timeIntervalSince(pairingStarted) < Self.pairingTimeout
        guard waitingForPIN == nil, !othersPairing else {
            return reply(Self.xml(status: 409, message: "Already pairing", fields: ["paired": "0"]), to: connection)
        }
        guard pairs && Self.allowsPairing else {
            mlLog.debug("pairing refused: new devices may not pair")
            return reply(Self.xml(status: 403, message: "\(AppIdentity.name) is not accepting new devices",
                                  fields: ["paired": "0"]), to: connection)
        }
        if let wait = promptLimits.wait(for: address) {
            mlLog.debug("pairing refused: \(address, privacy: .public) asked again too soon")
            return reply(Self.xml(status: 503, message: "Try pairing again in \(Int(wait)) seconds",
                                  fields: ["paired": "0"]), to: connection)
        }
        guard let salt = query["salt"].flatMap({ MoonlightCrypto.data(hex: String($0.prefix(32))) }),
              let pem = query["clientcert"].flatMap(MoonlightCrypto.data(hex:)) else {
            throw MoonlightPairing.Failure.badParameter
        }
        let session = try MoonlightPairing(clientCertificatePEM: String(decoding: pem, as: UTF8.self), salt: salt,
                                           serverCertificate: identity.certificate, serverKey: identity.key)
        pairing = session
        pairingAddress = address
        pairingStarted = Date()
        waitingForPIN = connection
        watchForHangUp(connection)
        mlLog.debug("pairing requested from \(address, privacy: .public)")
        requestPIN?(address, { [weak self] in self?.waitingForPIN === connection }) { [weak self] pin in
            guard let self, self.waitingForPIN === connection else { return }
            self.waitingForPIN = nil
            let digits = pin?.trimmingCharacters(in: .whitespaces) ?? ""
            let typed = digits.count == 4 && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
            self.promptLimits.ended(address, declined: !typed)
            guard typed else {
                self.pairing = nil
                return self.reply(Self.xml(["paired": "0"]), to: connection)
            }
            session.enterPIN(digits)
            self.pairingStarted = Date()
            self.reply(Self.xml(["paired": "1",
                                 "plaincert": MoonlightCrypto.hex(Data(MoonlightCrypto.pem(certificate: identity.certificate).utf8))]),
                       to: connection)
        }
    }

    /// Notices the device closing the connection while the PIN is being typed, as when the
    /// user cancels pairing in Moonlight.
    private func watchForHangUp(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, isComplete, error in
            guard let self, self.waitingForPIN === connection else { return }
            if isComplete || error != nil {
                self.abandonPairing()
            } else {
                self.watchForHangUp(connection)
            }
        }
    }

    private func abandonPairing() {
        mlLog.debug("pairing abandoned by \(self.pairingAddress, privacy: .public)")
        promptLimits.ended(pairingAddress, declined: true)
        waitingForPIN?.cancel()
        waitingForPIN = nil
        pairing = nil
        pairingAbandoned?()
    }

    private func addClient(_ certificate: Data) {
        clients.removeAll { $0.certificate == certificate }
        clients.append(MoonlightClient(name: pairingAddress.isEmpty ? "Moonlight" : pairingAddress,
                                       certificate: certificate, paired: Date()))
        saveClients()
        onChange?()
        nameClient(certificate, at: pairingAddress)
    }

    // MARK: - Responses

    /// The host as `launch`'s device sees it: busy with its own launch, if it has one, and
    /// free otherwise, whatever other devices stream.
    /// Moonlight takes HEVC from `codecs` only with a MaxLumaPixelsHEVC, which is Sunshine's.
    private func serverInfo(paired: Bool, launch: MoonlightLaunch?, codecs: [VideoCodec], hdr: Bool,
                            localAddress: String) -> String {
        let modes = Self.codecModes(codecs, hdr: hdr)
        return Self.xml([
            "hostname": Self.hostName,
            "appversion": Self.appVersion,
            "GfeVersion": Self.gfeVersion,
            "uniqueid": Self.uniqueID,
            "HttpsPort": "\(httpsPort.rawValue)",
            "ExternalPort": "\(httpPort.rawValue)",
            "MaxLumaPixelsHEVC": modes & VideoCodec.hevc.moonlightCodecMode != 0 ? "1869449984" : "0",
            "mac": "00:00:00:00:00:00",
            "LocalIP": localAddress,
            "ServerCodecModeSupport": "\(modes)",
            "PairStatus": paired ? "1" : "0",
            "currentgame": "\(launch?.appID ?? 0)",
            "state": launch == nil ? "SUNSHINE_SERVER_FREE" : "SUNSHINE_SERVER_BUSY",
        ])
    }

    private func appList() -> String {
        let hdr = Self.offersHDR()
        let listed = self.apps + [MoonlightApp(id: Self.newDisplayAppID, title: "New Display", displayID: 0)]
        let apps = listed.map {
            "<App><IsHdrSupported>\(hdr ? 1 : 0)</IsHdrSupported><AppTitle>\(Self.escape($0.title))</AppTitle><ID>\($0.id)</ID></App>"
        }
        return Self.document("<root status_code=\"200\">\(apps.joined())</root>")
    }

    /// A response document: `fields` as elements of `root`, in the order given.
    static func xml(_ fields: KeyValuePairs<String, String>) -> String {
        xml(status: 200, message: nil, fields: fields)
    }

    static func xml(status: Int, message: String?, fields: KeyValuePairs<String, String> = [:]) -> String {
        let attributes = "status_code=\"\(status)\"" + (message.map { " status_message=\"\(escape($0))\"" } ?? "")
        let body = fields.map { "<\($0.key)>\(escape($0.value))</\($0.key)>" }.joined()
        return document("<root \(attributes)>\(body)</root>")
    }

    private static func document(_ root: String) -> String {
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n\(root)\n"
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    /// Answers with HTTP 200; Moonlight reads the outcome from the document's status_code.
    private func reply(_ body: String, to connection: NWConnection) {
        send(status: "200 OK", contentType: "application/xml", body: Data(body.utf8), to: connection)
    }

    private func send(status: String, contentType: String = "text/plain", body: Data = Data(),
                      to connection: NWConnection) {
        MoonlightHTTPConnections.send(status: status, contentType: contentType, body: body, to: connection)
    }

    // MARK: - Identity and storage

    /// The host's ID, which Moonlight keeps it by.
    static var uniqueID: String {
        if let id = UserDefaults.dam.string(forKey: uniqueIDKey) { return id }
        let id = UUID().uuidString
        UserDefaults.dam.set(id, forKey: uniqueIDKey)
        return id
    }

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AppIdentity.name, isDirectory: true)
            .appendingPathComponent("Moonlight", isDirectory: true)
    }

    /// The files a host keeps in its directory: its key, its certificate, its paired devices.
    static let keyFile = "host-key.der"
    static let certificateFile = "host-certificate.der"
    static let clientsFile = "paired-clients.json"

    private var keyURL: URL { directory.appendingPathComponent(Self.keyFile) }
    private var certificateURL: URL { directory.appendingPathComponent(Self.certificateFile) }
    private var clientsURL: URL { directory.appendingPathComponent(Self.clientsFile) }

    /// The host's key and certificate, made on first use and kept, as Moonlight pins the
    /// certificate it paired with. A new one unpairs every device.
    private func loadIdentity() throws -> (key: SecKey, certificate: Data, secIdentity: SecIdentity) {
        let key: SecKey
        let certificate: Data
        if let keyData = try? Data(contentsOf: keyURL),
           let stored = try? Data(contentsOf: certificateURL),
           let imported = try? MoonlightCrypto.importPrivateKey(keyData),
           SecCertificateCreateWithData(nil, stored as CFData) != nil {
            key = imported
            certificate = stored
            // Kept even so, as a new one unpairs every device.
            if !DER.hasMinimalSerial(stored) {
                mlLog.error("the host certificate's serial is not minimal DER; some Moonlight clients may refuse it")
            }
        } else {
            mlLog.debug("making the host's key and certificate")
            key = try MoonlightCrypto.generatePrivateKey()
            // Self-signed, for 20 years.
            certificate = try MoonlightCrypto.certificate(key: key, subject: "\(AppIdentity.name) GameStream Host",
                                                          days: 20 * 365)
            try writePrivately(try MoonlightCrypto.exportPrivateKey(key), to: keyURL)
            try writePrivately(certificate, to: certificateURL)
            try? FileManager.default.removeItem(at: clientsURL)
        }
        guard let secCertificate = SecCertificateCreateWithData(nil, certificate as CFData),
              let identity = Self.makeIdentity(secCertificate, key) else {
            throw MoonlightCryptoError.badCertificate
        }
        return (key, certificate, identity)
    }

    /// A TLS identity from a certificate and key held in memory, rather than in a keychain,
    /// through Security's SecIdentityCreate.
    static func makeIdentity(_ certificate: SecCertificate, _ key: SecKey) -> SecIdentity? {
        typealias Create = @convention(c) (CFAllocator?, SecCertificate, SecKey) -> Unmanaged<SecIdentity>?
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "SecIdentityCreate") else { return nil }
        return unsafeBitCast(symbol, to: Create.self)(nil, certificate, key)?.takeRetainedValue()
    }

    private func tlsParameters(identity: SecIdentity) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        if let local = sec_identity_create(identity) { sec_protocol_options_set_local_identity(options, local) }
        // Every device must show its certificate; whether it is paired is checked per request.
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_verify_block(options, { _, _, complete in complete(true) }, .main)
        let parameters = NWParameters(tls: tls)
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    private func loadClients() -> [MoonlightClient] {
        guard let data = try? Data(contentsOf: clientsURL) else { return [] }
        return (try? JSONDecoder().decode([MoonlightClient].self, from: data)) ?? []
    }

    private func saveClients() {
        do {
            try writePrivately(try JSONEncoder().encode(clients), to: clientsURL)
        } catch {
            mlLog.error("saving paired devices: \(String(describing: error), privacy: .public)")
        }
    }

    /// Writes `data` readable by the user alone, as it holds the host's key or who may connect.
    private func writePrivately(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// The HTTP both of DAM's web servers speak, the host's and the browser stream's: each
/// connection admitted under `limits`, its request's head read and handed on, and answered
/// once with `send`, which closes it. Used on the main queue.
final class MoonlightHTTPConnections {
    /// Called with a request's head, up to the blank line that ends it, and the connection
    /// to answer on.
    var onRequest: ((_ head: String, _ connection: NWConnection, _ secure: Bool) -> Void)?
    /// Called once a connection has closed, answered or not.
    var onClose: ((NWConnection) -> Void)?

    let limits: MoonlightConnectionLimits
    /// Connections open, held until they close.
    private var open: [ObjectIdentifier: NWConnection] = [:]

    init(limits: MoonlightConnectionLimits) {
        self.limits = limits
    }

    func accept(_ connection: NWConnection, secure: Bool) {
        guard limits.admit(connection) else { return }
        open[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                self.receive(on: connection, secure: secure, buffer: Data())
            case .failed:
                connection.cancel()
            case .cancelled:
                self.open[ObjectIdentifier(connection)] = nil
                self.limits.closed(connection)
                self.onClose?(connection)
            default:
                break
            }
        }
        connection.start(queue: .main)
    }

    /// Closes every connection still open, answered or not.
    func closeAll() {
        open.values.forEach { $0.cancel() }
    }

    private func receive(on connection: NWConnection, secure: Bool, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let buffer = buffer + (data ?? Data())
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.limits.received(connection)
                self.onRequest?(String(decoding: buffer[..<end.lowerBound], as: UTF8.self), connection, secure)
                return
            }
            guard !isComplete, error == nil, buffer.count < 16384 else { return connection.cancel() }
            self.receive(on: connection, secure: secure, buffer: buffer)
        }
    }

    /// A GET or POST request's method, path, query (the first value of each name) and headers
    /// (by name in lower case); nil for anything else. A POST's body is not read.
    static func parse(_ head: String)
        -> (method: String, path: String, query: [String: String], headers: [String: String])? {
        var lines = head.components(separatedBy: "\r\n")
        let parts = lines.removeFirst().split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" || parts[0] == "POST",
              let url = URLComponents(string: String(parts[1])) else { return nil }
        var query: [String: String] = [:]
        for item in url.queryItems ?? [] where query[item.name] == nil { query[item.name] = item.value ?? "" }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return (String(parts[0]), url.path, query, headers)
    }

    /// Answers `connection` and closes it once the answer is out; `headers` are whole lines
    /// without their ends, after the content's type and length.
    static func send(status: String, contentType: String, headers: [String] = [], body: Data,
                     to connection: NWConnection) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n" +
                   headers.map { "\($0)\r\n" }.joined() +
                   "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// Keeps the host's TCP connections few and short: at most `maxTotal` open at once and
/// `maxPerAddress` from one address, each closed unless its whole request has come within
/// `deadline`. Only the wait for the request is timed; answering may take longer, as while
/// the user types a PIN or a display is made. Used on the main queue.
final class MoonlightConnectionLimits {
    let maxTotal: Int
    let maxPerAddress: Int
    let deadline: TimeInterval
    /// Each open connection's address, and which of them have yet to ask.
    private var open: [ObjectIdentifier: String] = [:]
    private var waiting: Set<ObjectIdentifier> = []

    init(maxTotal: Int = 64, maxPerAddress: Int = 16, deadline: TimeInterval = 10) {
        self.maxTotal = maxTotal
        self.maxPerAddress = maxPerAddress
        self.deadline = deadline
    }

    /// Whether `connection` may be served; it is cancelled if not. One that may counts
    /// until `closed`.
    func admit(_ connection: NWConnection) -> Bool {
        let address = MoonlightHost.address(connection.endpoint)
        guard open.count < maxTotal, open.values.filter({ $0 == address }).count < maxPerAddress else {
            mlLog.error("connection from \(address, privacy: .public) refused: too many open")
            connection.cancel()
            return false
        }
        let id = ObjectIdentifier(connection)
        open[id] = address
        waiting.insert(id)
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { [weak self, weak connection] in
            guard let self, let connection, self.waiting.contains(ObjectIdentifier(connection)) else { return }
            mlLog.debug("connection from \(address, privacy: .public) closed: no request in time")
            connection.cancel()
        }
        return true
    }

    /// `connection`'s request has come.
    func received(_ connection: NWConnection) {
        waiting.remove(ObjectIdentifier(connection))
    }

    func closed(_ connection: NWConnection) {
        open[ObjectIdentifier(connection)] = nil
        waiting.remove(ObjectIdentifier(connection))
    }
}

/// How often DAM's two servers, the host's and the browser stream's, which share one, put a
/// pairing prompt on the Mac's screen, so that no one in reach can bring it back after every
/// Cancel. After a prompt from an address came to nothing (declined, or given up by the
/// device), none from it for `firstWait`, doubling with each more up to `longestWait`; an
/// IPv6 address counts as its whole /64, which one host can move around in, but a link-local
/// one as itself, as every device on the link shares fe80::/64. And from any
/// address, at most `maxUnpairedPerMinute` prompts that came to nothing a minute: once that
/// many have, none until the first of them is a minute old, and each time it happens again
/// before things have been quiet for `2 × longestWait`, twice as long, up to `longestWait`.
/// A prompt answered lets its address off, and the cap's doubling. Used on the main queue.
final class PairingPromptLimits {
    static let firstWait: TimeInterval = 30
    static let longestWait: TimeInterval = 600
    static let maxUnpairedPerMinute = 3

    /// When prompts came to nothing, over the last minute, since the cap was last reached.
    private var unpaired: [Date] = []
    /// Each address's prompts that came to nothing in a row, and when the last did.
    private var declines: [String: (count: Int, last: Date)] = [:]
    /// How often in a row the cap was reached, and until when it holds prompts back.
    private var capped = (count: 0, until: Date.distantPast)
    /// When a prompt last came to nothing.
    private var lastUnpaired = Date.distantPast

    /// Seconds until a prompt for `address` may be shown; nil when it may be now.
    func wait(for address: String, now: Date = Date()) -> TimeInterval? {
        forgetOld(now: now)
        var wait = capped.until.timeIntervalSince(now)
        if let declined = declines[Self.key(address)] {
            let backOff = min(Self.firstWait * pow(2, Double(declined.count - 1)), Self.longestWait)
            wait = max(wait, backOff - now.timeIntervalSince(declined.last))
        }
        return wait > 0 ? wait.rounded(.up) : nil
    }

    /// A prompt for `address` ended: answered, or come to nothing.
    func ended(_ address: String, declined: Bool, now: Date = Date()) {
        let key = Self.key(address)
        guard declined else {
            declines[key] = nil
            capped.count = 0
            return
        }
        forgetOld(now: now)
        unpaired.append(now)
        lastUnpaired = now
        declines[key] = ((declines[key]?.count ?? 0) + 1, now)
        if unpaired.count >= Self.maxUnpairedPerMinute, let first = unpaired.first {
            capped.count += 1
            let hold = min(60 * pow(2, Double(capped.count - 1)), Self.longestWait)
            capped.until = max(capped.until, first.addingTimeInterval(hold))
            unpaired = []
        }
    }

    private func forgetOld(now: Date) {
        unpaired.removeAll { now.timeIntervalSince($0) >= 60 }
        declines = declines.filter { now.timeIntervalSince($0.value.last) < 2 * Self.longestWait }
        if now.timeIntervalSince(lastUnpaired) >= 2 * Self.longestWait { capped.count = 0 }
    }

    /// What an address is kept by: itself, or an IPv6 address's /64.
    static func key(_ address: String) -> String {
        guard !address.contains("."), let v6 = IPv6Address(address) else { return address }
        // Every link-local address shares fe80::/64: there, each device is its own address.
        let bytes = v6.rawValue
        if bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 { return bytes.map { String(format: "%02x", $0) }.joined() }
        return v6.rawValue.prefix(8).map { String(format: "%02x", $0) }.joined() + "/64"
    }
}

/// The listeners of both of DAM's servers, the host's and the browser stream's, through a
/// stop and start: the ports are those of a stop's listeners until they have closed, so a
/// start waits for them (a restart for a new certificate, say: on macOS 14 a listener opened
/// at once finds its port taken), and macOS can keep a port a few seconds even after, so one
/// found taken soon after a stop is tried again rather than reported. Used on the main queue.
final class MoonlightListenerRestarts {
    /// How long after a stop a port found taken is tried again.
    static var portHoldTime: TimeInterval = 5
    /// How long to wait before each try.
    static var retryDelay: TimeInterval = 0.25
    /// How long a closing listener is waited for, should it never say it has closed.
    static var closeTimeout: TimeInterval = 2

    /// Listeners still closing.
    private var closing = 0
    /// What opens the listeners, once those closing have.
    private var pendingOpen: (() -> Void)?
    /// Until when a port found taken is tried again.
    private var retryUntil = Date.distantPast
    /// Counts stops, so a try a stop came between is dropped.
    private var stops = 0

    /// Runs `open` now, or once the listeners last closed have.
    func open(_ open: @escaping () -> Void) {
        if closing == 0 { open() } else { pendingOpen = open }
    }

    /// Closes `listeners` for a stop, and drops any open still waiting or to be tried again.
    /// A port taken soon after is tried again unless the stop `failed`: one it failed for, as
    /// another app's, is still that app's.
    func stop(_ listeners: [NWListener], failed: Bool = false) {
        pendingOpen = nil
        stops += 1
        if failed {
            retryUntil = .distantPast
        } else if !listeners.isEmpty {
            retryUntil = Date().addingTimeInterval(Self.portHoldTime)
        }
        close(listeners)
    }

    /// Whether `error`, which `listeners` failed with, is a port still held from the last
    /// stop; if so they are closed and `open` runs again in a moment. A port taken otherwise
    /// is someone else's, to be reported.
    func retries(_ error: NWError, closing listeners: [NWListener], open: @escaping () -> Void) -> Bool {
        guard case .posix(.EADDRINUSE) = error, Date() < retryUntil else { return false }
        close(listeners)
        let stops = self.stops
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in
            guard let self, self.stops == stops else { return }
            self.open(open)
        }
        return true
    }

    private func close(_ listeners: [NWListener]) {
        for listener in listeners {
            closing += 1
            var isClosed = false
            let closed = { [weak self] in
                guard !isClosed, let self else { return }
                isClosed = true
                self.closing -= 1
                if self.closing == 0, let open = self.pendingOpen {
                    self.pendingOpen = nil
                    open()
                }
            }
            listener.stateUpdateHandler = { if case .cancelled = $0 { closed() } }
            listener.cancel()
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.closeTimeout, execute: closed)
        }
    }
}
