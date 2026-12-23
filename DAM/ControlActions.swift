//
//  ControlActions.swift
//
//  The commands that change the displays and the sound output for a script: applying and
//  saving setups, the audio output, the main display, resolutions, mirroring, and connecting
//  displays. They come only over the control socket, from this user's own processes, and never
//  from a `dam://` link, which any page can open. Each does what the menu's item for it does.
//

import CoreGraphics
import Foundation

/// Finds what a script names among what there is.
enum ControlMatch {
    enum Failure: Error, Equatable {
        case none
        /// More than one goes by that name.
        case several
    }

    /// The one of `items` that goes by `text`, in any case; one whose ID it is comes first.
    static func one<Item>(_ text: String, in items: [Item], id: (Item) -> String? = { _ in nil },
                          names: (Item) -> [String]) -> Result<Item, Failure> {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let item = items.first(where: { id($0) == text }) { return .success(item) }
        let found = items.filter { names($0).contains { $0.caseInsensitiveCompare(text) == .orderedSame } }
        guard let first = found.first else { return .failure(.none) }
        return found.count == 1 ? .success(first) : .failure(.several)
    }

    /// The mode a script asks for by size: one of `listed`, what the menu shows, before any
    /// other of `all`. HiDPI comes first unless `hiDPI` says, and without `hz` the rate
    /// nearest `currentHz`.
    static func mode(width: Int, height: Int, hz: Double?, hiDPI: Bool?, listed: [DisplayMode], all: [DisplayMode],
                     currentHz: Double) -> DisplayMode? {
        func best(_ modes: [DisplayMode]) -> DisplayMode? {
            let sized = modes.filter {
                $0.width == width && $0.height == height && (hiDPI == nil || $0.isHiDPI == hiDPI)
                    && (hz == nil || abs($0.refreshRate - hz!) < 0.5)
            }
            let dense = sized.filter(\.isHiDPI)
            return (dense.isEmpty ? sized : dense).min {
                abs($0.refreshRate - (hz ?? currentHz)) < abs($1.refreshRate - (hz ?? currentHz))
            }
        }
        // Told more than the size, over both at once: a listed 60 Hz would do for 59.94.
        return hz == nil && hiDPI == nil ? best(listed) ?? best(all) : best(listed + all)
    }
}

final class ControlActions {
    typealias Reply = (ControlResponse) -> Void

    static let commands: Set<String> = ["setup.list", "setup.apply", "setup.save", "audio.list", "audio.set",
                                        "display.main", "display.resolution", "display.mirror", "display.extend",
                                        "display.brightness",
                                        "connect", "disconnect"]

    /// How long a display has to come up, or go, within what the command line waits.
    static let connectLimit: TimeInterval = 40

    private let video: VideoManager
    private let audio: AudioManager
    private let sidecar: SidecarManager
    private let openDisplay: OpenDisplaySender
    private let setups: SetupController
    /// Called once a command has changed something.
    var onChange: (() -> Void)?

    /// Commands wait for the one before, so that a script's never change the displays at once.
    private var waiting: [(ControlRequest, Reply)] = []
    private var isBusy = false

    init(video: VideoManager, audio: AudioManager, sidecar: SidecarManager, openDisplay: OpenDisplaySender,
         setups: SetupController = .shared) {
        self.video = video
        self.audio = audio
        self.sidecar = sidecar
        self.openDisplay = openDisplay
        self.setups = setups
    }

    func handle(_ request: ControlRequest, reply: @escaping Reply) {
        waiting.append((request, reply))
        runNext()
    }

    private func runNext() {
        guard !isBusy, !waiting.isEmpty else { return }
        isBusy = true
        let (request, reply) = waiting.removeFirst()
        run(request) { [self] response in
            reply(response)
            onChange?()
            isBusy = false
            // Later: a command answered at once would otherwise nest the next in itself.
            DispatchQueue.main.async { self.runNext() }
        }
    }

    private func run(_ request: ControlRequest, _ reply: @escaping Reply) {
        let name = request.name ?? ""
        // A setup waits its turn itself; anything else would change what it is setting.
        let changesDisplays = request.command.hasPrefix("display.") || request.command.hasSuffix("connect")
        if changesDisplays, setups.isApplying { return reply(.failure("A setup is being applied. Try again once it is done.")) }
        switch request.command {
        case "setup.list":         listSetups(reply)
        case "setup.apply":        applySetup(name, reply)
        case "setup.save":         saveSetup(name, reply)
        case "audio.list":         listOutputs(reply)
        case "audio.set":          setOutput(name, reply)
        case "display.main":       withDisplay(name, reply) { self.makeMain($0, reply) }
        case "display.resolution": withDisplay(name, reply) { self.resolution(of: $0, request, reply) }
        case "display.mirror":     withDisplay(name, reply) { self.mirror($0, on: request.others ?? [], reply) }
        case "display.extend":     withDisplay(name, reply) { self.extend($0, reply) }
        case "display.brightness": withDisplay(name, reply) { self.brightness(of: $0, request.percent, reply) }
        case "connect":            request.name == nil ? listTargets(reply) : withTarget(name, reply) { self.connect($0, reply) }
        case "disconnect":         withTarget(name, reply) { self.disconnect($0, reply) }
        default:                   reply(.failure("Unknown command \(request.command)."))
        }
    }

    // MARK: - Setups

    private func listSetups(_ reply: Reply) {
        let saved = SavedSetups.all
        let current = setups.inEffect(among: saved)
        reply(ControlResponse(ok: true, setups: saved.map {
            ControlResponse.Setup(name: $0.name, current: $0.id == current?.id, automatic: $0.isAutomatic)
        }))
    }

    private func applySetup(_ name: String, _ reply: @escaping Reply) {
        guard case .success(let setup) = ControlMatch.one(name, in: SavedSetups.all, names: { [$0.name] }) else {
            return reply(.failure("No setup is called \(name)."))
        }
        setups.apply(setup) { outcome in
            switch outcome {
            case .displaysAway:
                reply(.failure("None of the displays in \(setup.name) are connected."))
            case .replaced:
                reply(.failure("Another setup was picked before \(setup.name) could be applied."))
            case .applied(let failed, let away):
                let warnings = away.map { "\($0) isn't connected, so it was left out." }
                reply(ControlResponse(ok: failed.isEmpty,
                                      message: failed.isEmpty ? "\(setup.name) applied."
                                          : "\(setup.name) could not be fully applied. Check \(failed.joined(separator: ", ")).",
                                      warnings: warnings.isEmpty ? nil : warnings))
            }
        }
    }

    private func saveSetup(_ name: String, _ reply: Reply) {
        reply(setups.save(named: name) ? ControlResponse(ok: true, message: "Saved \(name).")
                                       : .failure("There is nothing to save as \(name)."))
    }

    // MARK: - Audio

    private func listOutputs(_ reply: Reply) {
        audio.refresh()
        reply(ControlResponse(ok: true, outputs: audio.allOutputDevices.compactMap { device in
            AudioManager.uid(of: device.id).map {
                ControlResponse.Output(name: device.label, uid: $0, current: device.id == audio.defaultDeviceID)
            }
        }))
    }

    private func setOutput(_ name: String, _ reply: Reply) {
        audio.refresh()
        switch ControlMatch.one(name, in: audio.allOutputDevices, id: { AudioManager.uid(of: $0.id) }, names: { [$0.label, $0.name] }) {
        case .failure(.none):    reply(.failure("No sound output is called \(name)."))
        case .failure(.several): reply(.failure("Several sound outputs are called \(name). Use the ID audio list shows."))
        case .success(let device):
            guard let uid = AudioManager.uid(of: device.id), uid == audio.defaultDeviceUID || audio.setDefaultDevice(uid: uid) else {
                return reply(.failure("macOS didn't switch the sound to \(device.label)."))
            }
            reply(ControlResponse(ok: true, message: "Sound on \(device.label)."))
        }
    }

    // MARK: - Displays

    /// Runs `then` with the display that is on and goes by `name`: its ID, its name or
    /// nickname, or "main".
    private func withDisplay(_ name: String, _ reply: Reply, then: (DisplayInfo) -> Void) {
        video.refresh()
        switch display(name) {
        case .success(let display): then(display)
        case .failure(let failure): reply(.failure(Self.text(failure, name)))
        }
    }

    private func display(_ name: String) -> Result<DisplayInfo, ControlMatch.Failure> {
        let on = video.displaysOn
        let found = ControlMatch.one(name, in: on, id: { "\($0.cgDisplayID)" }, names: { [$0.label, $0.name] })
        guard case .failure(.none) = found else { return found }
        if name.lowercased() == "main", let main = on.first(where: \.isMain) { return .success(main) }
        // "iPad" will do for "iPad (OpenDisplay)", when no other display goes by it.
        return ControlMatch.one(name, in: on.filter(\.isStreaming), names: { [StreamingDisplayIdentity.device(in: $0.name)] })
    }

    private static func text(_ failure: ControlMatch.Failure, _ name: String) -> String {
        failure == .none ? "No display that is on is called \(name)."
            : "Several displays are called \(name). Use the ID display list shows."
    }

    /// Answers with `done`, or with why the change failed.
    private func report(_ done: String, _ reply: @escaping Reply) -> (Result<Void, VideoManager.MirrorError>) -> Void {
        { result in
            switch result {
            case .success: reply(ControlResponse(ok: true, message: done))
            case .failure(let error): reply(.failure(error.localizedDescription))
            }
        }
    }

    private func makeMain(_ display: DisplayInfo, _ reply: @escaping Reply) {
        let done = "\(display.label) is the main display."
        // A change that changes nothing holds the displays for 10 s.
        guard !display.isMain else { return reply(ControlResponse(ok: true, message: done)) }
        video.setMainDisplay(display, completion: report(done, reply))
    }

    /// Makes exactly the displays `names` go by mirror `display`.
    private func mirror(_ display: DisplayInfo, on names: [String], _ reply: @escaping Reply) {
        var others: [DisplayInfo] = []
        for name in names {
            switch self.display(name) {
            case .failure(let failure): return reply(.failure(Self.text(failure, name)))
            case .success(let other) where other.id == display.id: return reply(.failure("\(display.label) can't mirror itself."))
            case .success(let other): if !others.contains(where: { $0.id == other.id }) { others.append(other) }
            }
        }
        let done = "\(others.map(\.label).joined(separator: ", ")) \(others.count == 1 ? "mirrors" : "mirror") \(display.label)."
        if Set(video.slaveDisplays(of: display).map(\.id)) == Set(others.map(\.id)) {
            return reply(ControlResponse(ok: true, message: done))
        }
        video.mirror(display, on: others, completion: report(done, reply))
    }

    private func extend(_ display: DisplayInfo, _ reply: @escaping Reply) {
        video.extend(display, completion: report("\(display.label) has its own desktop.", reply))
    }

    /// Sets the size `request` gives, or lists the sizes there are when it gives none.
    private func resolution(of display: DisplayInfo, _ request: ControlRequest, _ reply: @escaping Reply) {
        let (listed, index) = video.resolutionChoices(for: display, includeLarger1x: true).flattened()
        let now = video.currentModes(for: display)
        let current = now.anchor ?? now.native
        guard let width = request.width, let height = request.height else {
            return reply(ControlResponse(ok: true, modes: listed.enumerated().map { i, mode in
                ControlResponse.Mode(width: mode.width, height: mode.height, hz: mode.refreshRate, hiDPI: mode.isHiDPI, current: i == index)
            }))
        }
        // An iPad on DAM's virtual display takes only that one's sizes.
        var all = display.isSidecar && video.hasVirtualAnchor(for: display.name) ? [] : video.availableModes(for: display.cgDisplayID)
        if video.displayContext(for: display) == .airPlay { all += VideoManager.virtualModes(for: .airPlay) }
        guard let mode = ControlMatch.mode(width: width, height: height, hz: request.hz, hiDPI: request.hiDPI,
                                           listed: listed, all: all, currentHz: current?.refreshRate ?? 60) else {
            return reply(.failure("\(display.label) doesn't offer that. See display resolution \(request.name ?? "")."))
        }
        let done = "\(display.label) is at \(mode.width)×\(mode.height)\(mode.isHiDPI ? " HiDPI" : ""), "
            + "\(ControlResponse.Mode.text(hz: mode.refreshRate)) Hz."
        if mode.isVirtual {
            let wanted = SavedSetup.Mode(mode, isVirtual: true)
            let isSet = { [video] in video.currentModes(for: display).anchor.map(wanted.matches) ?? false }
            guard !isSet() else { return reply(ControlResponse(ok: true, message: done)) }
            video.selectVirtualMode(mode, for: display)
            return wait(until: isSet, for: 20) { reply($0 ? ControlResponse(ok: true, message: done)
                                                          : .failure("\(display.label) didn't change in time.")) }
        }
        let set = { [self] in video.setMode(mode, for: display.cgDisplayID, completion: report(done, reply)) }
        // Freed from its virtual display first, as the menu does.
        if video.hasVirtualAnchor(for: display.name) { video.disableVirtualAnchor(for: display, completion: set) } else { set() }
    }

    /// Sets the brightness, or says what it is. DDC is turned on only in the menu, which warns.
    private func brightness(of display: DisplayInfo, _ percent: Int?, _ reply: @escaping Reply) {
        let brightness = Brightness.shared
        guard brightness.method(for: display) != nil else {
            return reply(.failure("\(display.label)'s brightness can't be set from here."))
        }
        guard let percent else {
            guard let level = brightness.level(of: display) else {
                return reply(ControlResponse(ok: true, message: "\(display.label)'s brightness isn't known: nothing was sent to it yet."))
            }
            return reply(ControlResponse(ok: true, message: "\(display.label) is at \(Int((level * 100).rounded()))%."))
        }
        brightness.set(Double(percent) / 100, for: display) {
            reply($0.map { .failure("\(display.label)'s brightness could not be set: \($0).") }
                  ?? ControlResponse(ok: true, message: "\(display.label) is at \(percent)%."))
        }
    }

    // MARK: - Connecting

    private var targets: [ConnectTarget] {
        ConnectTarget.all(video: video, sidecar: sidecar, openDisplay: openDisplay)
    }

    private func current(_ target: ConnectTarget) -> ConnectTarget? { targets.first { $0.isSame(as: target) } }

    /// Whether it is connected and its display is on, for the next command to find. An iPad or
    /// receiver connects a moment before its display comes.
    private func isOn(_ target: ConnectTarget) -> Bool {
        guard target.isConnected else { return false }
        switch target {
        case .airPlay:                   return true
        case .sidecar(let device):       return video.displaysOn.contains { $0.isSidecar && $0.name == device.name }
        case .openDisplay(let receiver): return video.displaysOn.contains { $0.cgDisplayID == receiver.displayID }
        }
    }

    private func listTargets(_ reply: Reply) {
        sidecar.refresh()
        reply(ControlResponse(ok: true, devices: targets.map {
            ControlResponse.Device(name: $0.label, kind: $0.kind, connected: $0.isConnected)
        }))
    }

    private func withTarget(_ name: String, _ reply: Reply, then: (ConnectTarget) -> Void) {
        sidecar.refresh()
        // One iPad can be there both ways: "sidecar:iPad" tells them apart.
        let names = { (t: ConnectTarget) in [t.label, "\(t.kind):\(t.label)"] }
        switch ControlMatch.one(name, in: targets, names: names) {
        case .success(let target): then(target)
        case .failure(.none):      reply(.failure("Nothing called \(name) is in reach. See connect."))
        case .failure(.several):   reply(.failure("Several displays are called \(name). Put its kind first, as in sidecar:\(name). See connect."))
        }
    }

    private func connect(_ target: ConnectTarget, _ reply: @escaping Reply) {
        guard !isOn(target) else { return reply(ControlResponse(ok: true, message: "\(target.label) is connected.")) }
        let started: (String?) -> Void = { [self] problem in
            if let problem { return reply(.failure(problem)) }
            wait(until: { self.current(target).map(self.isOn) == true }, for: Self.connectLimit) { connected in
                reply(connected ? ControlResponse(ok: true, message: "\(target.label) is connected.")
                                : .failure("\(target.label) hasn't connected yet."))
            }
        }
        // On its way already: pressed again, AirPlay or Sidecar would drop it.
        if target.isConnected { return started(nil) }
        switch target {
        case .airPlay(let display):    toggle(display, started)
        case .sidecar(let device):     sidecar.connect(device, videoManager: video) { started($0?.localizedDescription) }
        case .openDisplay(let receiver):
            openDisplay.setOn(true, key: receiver.key)
            started(nil)
        }
    }

    private func disconnect(_ target: ConnectTarget, _ reply: @escaping Reply) {
        let gone = ControlResponse(ok: true, message: "\(target.label) is disconnected.")
        let started: (String?) -> Void = { [self] problem in
            if let problem { return reply(.failure(problem)) }
            wait(until: { self.current(target)?.isConnected != true }, for: Self.connectLimit) {
                reply($0 ? gone : .failure("\(target.label) hasn't disconnected yet."))
            }
        }
        switch target {
        case .airPlay(let display):
            // The same press turns it on and off.
            guard display.isConnected else { return reply(gone) }
            toggle(display, started)
        case .sidecar(let device):
            guard device.isConnected else { return reply(gone) }
            sidecar.toggle(device) { started($0?.localizedDescription) }
        case .openDisplay(let receiver):
            // One still being dialed is stopped too.
            openDisplay.setOn(false, key: receiver.key)
            started(nil)
        }
    }

    /// Presses the AirPlay display in macOS's Screen Mirroring panel.
    private func toggle(_ display: DisplayInfo, _ then: @escaping (String?) -> Void) {
        video.connectAirPlay(deviceName: display.name) {
            then($0 ? nil : "\(display.label) couldn't be picked in Screen Mirroring.")
        }
    }

    private func wait(until done: @escaping () -> Bool, for limit: TimeInterval, _ then: @escaping (Bool) -> Void) {
        if done() { return then(true) }
        guard limit > 0 else { return then(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.wait(until: done, for: limit - 0.5, then) }
    }
}

private extension ConnectTarget {
    var kind: String {
        switch self {
        case .airPlay:     return "airplay"
        case .sidecar:     return "sidecar"
        case .openDisplay: return "opendisplay"
        }
    }
}
