//
//  Brightness.swift
//
//  How bright each of the Mac's own displays is: the built-in panel by its backlight, and a
//  monitor by darkening its picture, or, if the user turned that on and it takes the commands, by
//  its own brightness control (DDC.swift).
//

import AppKit
import CoreGraphics
import Foundation
import os.log

private let brightnessLog = Logger(subsystem: AppIdentity.bundleID, category: "Brightness")

// MARK: - Dimming

/// A display's gamma tables, a value from 0 to 1 for each step of each channel.
struct GammaTables: Equatable {
    var red: [CGGammaValue], green: [CGGammaValue], blue: [CGGammaValue]

    static func current(of id: CGDirectDisplayID) -> GammaTables? {
        let capacity = CGDisplayGammaTableCapacity(id)
        guard capacity > 0 else { return nil }
        var red = [CGGammaValue](repeating: 0, count: Int(capacity))
        var green = red, blue = red
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, capacity, &red, &green, &blue, &count) == .success, count > 0 else { return nil }
        let n = Int(count)
        return GammaTables(red: Array(red.prefix(n)), green: Array(green.prefix(n)), blue: Array(blue.prefix(n)))
    }

    func apply(to id: CGDirectDisplayID) -> Bool {
        CGSetDisplayTransferByTable(id, UInt32(red.count), red, green, blue) == .success
    }

    func scaled(by factor: Double) -> GammaTables {
        let f = CGGammaValue(factor)
        return GammaTables(red: red.map { $0 * f }, green: green.map { $0 * f }, blue: blue.map { $0 * f })
    }

    /// Whether `other` is these, give or take the display's rounding when read back.
    func isClose(to other: GammaTables) -> Bool {
        guard red.count == other.red.count else { return false }
        let near = { (a: [CGGammaValue], b: [CGGammaValue]) -> Bool in zip(a, b).allSatisfy { abs($0 - $1) < 0.01 } }
        return near(red, other.red) && near(green, other.green) && near(blue, other.blue)
    }
}

/// Darkens a display's picture; its backlight stays as it is. macOS puts the tables back when
/// DAM quits, and at times by itself, after which `keep` darkens them again.
final class DisplayDimmer {
    /// The darkest the picture gets, so the slider's end never leaves a black screen.
    static let floor = 0.15

    private(set) var level = 1.0
    private let read: () -> GammaTables?
    private let write: (GammaTables) -> Bool
    /// Whether the display is blacked out, by tables that aren't its own.
    private let isBlack: () -> Bool
    private var own: GammaTables?
    private var applied: GammaTables?

    init(read: @escaping () -> GammaTables?, write: @escaping (GammaTables) -> Bool, isBlack: @escaping () -> Bool) {
        self.read = read
        self.write = write
        self.isBlack = isBlack
    }

    convenience init(display id: CGDirectDisplayID) {
        self.init(read: { GammaTables.current(of: id) }, write: { $0.apply(to: id) }, isBlack: { LocalBlackout.isBlack(id) })
    }

    /// False when the display has no tables to change. Blacked out, it is dimmed once lit.
    func set(_ level: Double) -> Bool {
        self.level = level
        guard !isBlack() else { return true }
        noteOwn()
        guard let own else { return false }
        guard level < 1 else {
            applied = nil
            return write(own)
        }
        let tables = own.scaled(by: Self.floor + (1 - Self.floor) * level)
        applied = tables
        return write(tables)
    }

    /// Dims the display again if something put its tables back.
    func keep() {
        guard level < 1, !isBlack() else { return }
        if let applied, let now = read(), now.isClose(to: applied) { return }
        _ = set(level)
    }

    /// Takes the tables there now as the display's own, unless they are the dimmed ones.
    private func noteOwn() {
        guard let now = read() else { return }
        if let applied, now.isClose(to: applied) { return }
        own = now
    }
}

// MARK: - The built-in panel

/// The backlight of the Mac's own panel, by the private DisplayServices framework.
private enum PanelBacklight {
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let framework = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let get = framework.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: Get.self) }
    private static let set = framework.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: Set.self) }

    static func level(of id: CGDirectDisplayID) -> Double? {
        var level: Float = 0
        guard let get, set != nil, get(id, &level) == 0 else { return nil }
        return Double(level)
    }

    static func setLevel(_ level: Double, of id: CGDirectDisplayID) -> Bool { set?(id, Float(level)) == 0 }
}

// MARK: - Settings

/// Whether monitors' own controls (DDC) are used, and what was last sent to each, by `DDC.key`.
enum DDCSettings {
    private static let onKey = "\(AppIdentity.shortID).ddc.on"
    private static let stoppedKey = "\(AppIdentity.shortID).ddc.stopped"
    private static let levelsKey = "\(AppIdentity.shortID).ddc.levels"

    static var isOn: Bool { UserDefaults.dam.bool(forKey: onKey) }

    /// Whether DAM turned it off, as the Mac or a request hung.
    static var wasStopped: Bool { UserDefaults.dam.bool(forKey: stoppedKey) }

    static func turn(_ on: Bool, stopped: Bool = false) {
        UserDefaults.dam.set(on, forKey: onKey)
        UserDefaults.dam.set(stopped, forKey: stoppedKey)
    }

    static func level(_ monitor: String) -> Double? {
        (UserDefaults.dam.dictionary(forKey: levelsKey) as? [String: Double])?[monitor]
    }

    static func setLevel(_ level: Double, for monitor: String) {
        var levels = UserDefaults.dam.dictionary(forKey: levelsKey) as? [String: Double] ?? [:]
        levels[monitor] = level
        UserDefaults.dam.set(levels, forKey: levelsKey)
    }
}

// MARK: - All of them

final class Brightness {

    static let shared = Brightness()

    enum Method: Equatable { case panel, dimming, ddc }

    /// Called when DDC was turned on or off, or a monitor refused it.
    var onChange: (() -> Void)?

    private weak var video: VideoManager?
    private var dimmers: [CGDirectDisplayID: DisplayDimmer] = [:]
    private var links: [CGDirectDisplayID: Link] = [:]
    private var watch: Timer?

    /// What DDC knows of a connected monitor.
    private struct Link {
        let monitor: String
        /// Nil once it refused, and then it is dimmed.
        var sender: DDCSender?
        var hasTaken = false
    }

    private let notes: DDCNotes
    private let findPort: (CGDirectDisplayID) -> DDCTransport?
    private let makeDimmer: (CGDirectDisplayID) -> DisplayDimmer
    private let isAsleep: (CGDirectDisplayID) -> Bool

    init(notes: DDCNotes = DDCNotes(),
         findPort: @escaping (CGDirectDisplayID) -> DDCTransport? = { DDCPort(display: $0) },
         makeDimmer: @escaping (CGDirectDisplayID) -> DisplayDimmer = { DisplayDimmer(display: $0) },
         isAsleep: @escaping (CGDirectDisplayID) -> Bool = { CGDisplayIsAsleep($0) != 0 }) {
        self.notes = notes
        self.findPort = findPort
        self.makeDimmer = makeDimmer
        self.isAsleep = isAsleep
    }

    /// Before anything can be sent: turns DDC off if the Mac went down while it was used.
    func configure(video: VideoManager) {
        self.video = video
        stopIfNoted()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.forgetAllBut(online: DisplayArrangement.onlineDisplayIDs())
        }
    }

    func stopIfNoted() {
        let monitors = notes.takeAll()
        guard !monitors.isEmpty else { return }
        brightnessLog.error("\(monitors, privacy: .public): still being sent to when DAM last stopped; DDC turned off")
        DDCSettings.turn(false, stopped: true)
    }

    /// How `display`'s brightness is set; nil for one that isn't the Mac's own, as an AirPlay,
    /// Sidecar or streaming one, whose device has its own control.
    func method(for display: DisplayInfo) -> Method? {
        let id = display.cgDisplayID
        guard id != 0, display.isConnected, !display.isSidecar, !display.isStreaming,
              video?.allAirPlayDevices.contains(where: { $0.cgDisplayID == id }) != true else { return nil }
        if display.isBuiltIn { return BuiltInScreen.shared.isKeptOff || PanelBacklight.level(of: id) == nil ? nil : .panel }
        return DDCSettings.isOn && link(for: id)?.sender != nil ? .ddc : .dimming
    }

    /// From 0 to 1; nil when it can't be set, or for DDC when nothing was sent yet, as the
    /// monitor isn't asked.
    func level(of display: DisplayInfo) -> Double? {
        switch method(for: display) {
        case .panel:   return PanelBacklight.level(of: display.cgDisplayID)
        case .dimming: return dimmers[display.cgDisplayID]?.level ?? 1
        case .ddc:
            // Still dimmed from before, until it takes a command.
            if let dimmer = dimmers[display.cgDisplayID], dimmer.level < 1 { return dimmer.level }
            return DDCSettings.level(DDC.key(for: display.cgDisplayID))
        case nil:      return nil
        }
    }

    /// `completion` gets why it couldn't be set, or nil when it was.
    func set(_ level: Double, for display: DisplayInfo, completion: ((String?) -> Void)? = nil) {
        let level = min(max(level, 0), 1), id = display.cgDisplayID
        switch method(for: display) {
        case .panel:
            completion?(PanelBacklight.setLevel(level, of: id) ? nil : "macOS refused")
        case .dimming:
            let dimmer = dimmers[id] ?? makeDimmer(id)
            dimmers[id] = dimmer
            let ok = dimmer.set(level)
            watchDimmed()
            completion?(ok ? nil : "macOS refused")
        case .ddc:
            // A display asleep, or changing, is no time to send it anything.
            guard !isAsleep(id) else { completion?("it is asleep"); return }
            guard let link = link(for: id), let sender = link.sender else { completion?("its port wasn't found"); return }
            sender.set(level) { [weak self] answer in
                guard let self else { return }
                let isCurrent = self.links[id]?.sender === sender
                switch answer {
                case kIOReturnSuccess:
                    DDCSettings.setLevel(level, for: link.monitor)
                    if isCurrent { self.links[id]?.hasTaken = true }
                    // The two would add up.
                    if isCurrent, let dimmer = self.dimmers.removeValue(forKey: id), dimmer.level < 1 { _ = dimmer.set(1) }
                    completion?(nil)
                case kIOReturnTimeout:
                    completion?("it didn't answer in time")
                case _ where isCurrent && self.links[id]?.hasTaken == false:
                    // It takes none, by this cable at least: dimmed, until it is connected again.
                    self.links[id]?.sender = nil
                    self.set(level, for: display, completion: completion)
                    self.onChange?()
                default:
                    // Its port is looked for again the next time, as it may be another by now.
                    if isCurrent { self.links[id] = nil }
                    completion?("its port refused (\(String(format: "0x%08x", answer)))")
                }
            }
        case nil:
            completion?("it has its own control")
        }
    }

    // MARK: DDC

    func useDDC(_ on: Bool, stopped: Bool = false) {
        links = [:]
        DDCSettings.turn(on, stopped: stopped)
        onChange?()
    }

    /// Monitors that left are tried anew when they are back, as by another cable.
    func forgetAllBut(online ids: [CGDirectDisplayID]) {
        links = links.filter { ids.contains($0.key) }
    }

    /// The link to the monitor `id` is now, as another can take its ID; nil when no port is
    /// its. Finding the port sends nothing.
    private func link(for id: CGDirectDisplayID) -> Link? {
        let monitor = DDC.key(for: id)
        if let known = links[id], known.monitor == monitor { return known }
        guard let port = findPort(id) else { return nil }
        let sender = DDCSender(key: monitor, transport: port, notes: notes)
        sender.onStuck = { [weak self] in self?.useDDC(false, stopped: true) }
        let link = Link(monitor: monitor, sender: sender)
        links[id] = link
        return link
    }

    // MARK: Dimming

    /// Keeps the dimmed displays so, looking every second while there are any: macOS can put
    /// the tables back without reporting it.
    private func watchDimmed() {
        guard dimmers.values.contains(where: { $0.level < 1 }) else {
            watch?.invalidate()
            watch = nil
            return
        }
        guard watch == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let online = Set(DisplayArrangement.onlineDisplayIDs())
            for (id, dimmer) in self.dimmers where online.contains(id) { dimmer.keep() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watch = timer
    }
}

// MARK: - The menu's slider

/// A brightness slider for a display's submenu.
final class BrightnessSliderView: NSView {
    private let display: DisplayInfo

    init(display: DisplayInfo, level: Double?) {
        self.display = display
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 26))
        autoresizingMask = .width
        let slider = NSSlider(value: level ?? 1, minValue: 0, maxValue: 1, target: self, action: #selector(moved(_:)))
        // A monitor is sent only where the slider is let go.
        slider.isContinuous = Brightness.shared.method(for: display) != .ddc
        slider.controlSize = .small
        slider.setAccessibilityLabel("Brightness of \(display.label)")
        slider.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [Self.sun("sun.min"), slider, Self.sun("sun.max")])
        stack.distribution = .fill
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 24, bottom: 0, right: 14)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static func sun(_ symbol: String) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        view.contentTintColor = .secondaryLabelColor
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    @objc private func moved(_ slider: NSSlider) { Brightness.shared.set(slider.doubleValue, for: display) }
}
