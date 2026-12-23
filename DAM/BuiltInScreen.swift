//
//  BuiltInScreen.swift
//
//  Keeps the Mac's built-in screen off, for one that is broken: it mirrors another display, so
//  no window or pointer is lost on it, and is blacked out. It goes black only once it mirrors
//  one, and is lit again when no other display is left that someone can see. Kept across
//  launches, and taken up again as another display connects.
//

import Combine
import CoreGraphics
import Foundation
import os.log

private let bsLog = Logger(subsystem: AppIdentity.bundleID, category: "BuiltInScreen")

final class BuiltInScreen {

    static let shared = BuiltInScreen()

    private static let key = "\(AppIdentity.shortID).builtInScreen.off"

    /// What the user asked for; whether it is off now depends on the other displays too.
    private(set) var isKeptOff: Bool {
        get { UserDefaults.dam.bool(forKey: Self.key) }
        set { UserDefaults.dam.set(newValue, forKey: Self.key) }
    }

    /// Whether displays are being changed by something that mustn't be cut into, a remote
    /// session or a setup being applied.
    var isHeld: () -> Bool = { false }
    /// Whether someone sees streaming display `id`, as on an iPad over OpenDisplay.
    var isStreamSeen: (CGDirectDisplayID) -> Bool = { _ in false }
    var onChange: (() -> Void)?

    private weak var video: VideoManager?
    private var cancellable: AnyCancellable?
    private let blackout = LocalBlackout(shouldBlackOut: BuiltInScreen.isBuiltIn)
    private var isMirroring = false
    private var again: DispatchWorkItem?
    /// When it was mirrored lately with the same displays connected, and those displays. Past
    /// a few times in a minute something else keeps undoing it, and the screen is left lit.
    private var tries: [Date] = []
    private var triedWith: Set<CGDirectDisplayID> = []
    private static let maxTries = 3

    private init() {}

    static func isBuiltIn(_ id: CGDirectDisplayID) -> Bool { CGDisplayIsBuiltin(id) != 0 }

    func configure(video: VideoManager) {
        self.video = video
        // On the main queue: the run loop as a scheduler waits while a menu is open.
        cancellable = video.objectWillChange
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.look() }
        look()
    }

    func keepOff(_ off: Bool) {
        guard off != isKeptOff else { return }
        isKeptOff = off
        bsLog.debug("kept off: \(off)")
        tries = []
        SpeechSynthesizer.shared.announce(Spoken.builtInScreen(off: off))
        look()
        if !off, let builtIn {
            video?.extend(builtIn) { [weak self] _ in self?.onChange?() }
        }
        onChange?()
    }

    /// Whether another display is there for the built-in screen to be turned off.
    var canBeOff: Bool { screens.contains(where: \.isSeen) }

    // MARK: - What to do

    /// Another display, as the choice needs it.
    struct Screen: Equatable {
        var id: CGDirectDisplayID
        /// Whether someone can see what is on it.
        var isSeen: Bool
        var isMain: Bool
        var isMirroring: Bool
    }

    struct Plan: Equatable {
        var isBlack = false
        /// The display the built-in one is to mirror; nil when it mirrors one, or isn't to.
        var mirror: CGDirectDisplayID?
    }

    /// `mirrors`: whether the built-in screen mirrors another display now; nil when it isn't on,
    /// as with the lid closed.
    static func plan(keptOff: Bool, mirrors: Bool?, others: [Screen]) -> Plan {
        let seen = others.filter(\.isSeen)
        guard keptOff, let mirrors, !seen.isEmpty else { return Plan() }
        if mirrors { return Plan(isBlack: true) }
        let own = seen.filter { !$0.isMirroring }
        return Plan(mirror: (own.first(where: \.isMain) ?? own.first ?? seen[0]).id)
    }

    private var displays: [DisplayInfo] {
        guard let video else { return [] }
        return (video.allConnectedDisplays + video.allAirPlayDevices).filter { $0.isConnected && $0.cgDisplayID != 0 }
    }

    private var builtIn: DisplayInfo? { displays.first { Self.isBuiltIn($0.cgDisplayID) } }

    private var screens: [Screen] {
        displays.filter { !Self.isBuiltIn($0.cgDisplayID) }.map {
            Screen(id: $0.cgDisplayID, isSeen: !$0.isStreaming || isStreamSeen($0.cgDisplayID),
                   isMain: $0.isMain, isMirroring: $0.isMirroring)
        }
    }

    private func look() {
        guard let video else { return }
        let others = screens
        let plan = Self.plan(keptOff: isKeptOff, mirrors: builtIn.map { video.userMirrorMaster(of: $0.cgDisplayID) != nil },
                             others: others)
        if plan.isBlack != blackout.isOn {
            bsLog.debug("black: \(plan.isBlack)")
            if plan.isBlack { blackout.start(keeping: []) } else { blackout.stop() }
        }
        guard let target = plan.mirror, !isMirroring else { return }
        guard !isHeld() else { return lookAgain() }
        let connected = Set(others.map(\.id))
        if connected != triedWith {
            triedWith = connected
            tries = []
        }
        tries.removeAll { $0.timeIntervalSinceNow < -60 }
        guard tries.count < Self.maxTries else { return bsLog.error("not mirrored: undone \(Self.maxTries) times") }
        tries.append(Date())
        mirror(on: target)
    }

    private func lookAgain() {
        again?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.look() }
        again = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// Makes the built-in screen mirror `target`, with whatever mirrored either before.
    private func mirror(on target: CGDirectDisplayID) {
        guard let video, let builtIn, let master = displays.first(where: { $0.cgDisplayID == target }) else { return }
        var seen: Set<CGDirectDisplayID> = [target]
        let slaves = ([builtIn] + video.mirrorSetMembers(of: master) + video.mirrorSetMembers(of: builtIn)).filter {
            seen.insert($0.cgDisplayID).inserted && VideoManager.mayMirror($0.cgDisplayID, onto: target)
        }
        bsLog.debug("mirroring \(slaves.map(\.cgDisplayID)) on \(target)")
        isMirroring = true
        video.mirror(master, on: slaves) { [weak self] _ in
            // The new set is reported a moment after.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let self else { return }
                self.isMirroring = false
                self.video?.refresh()
                self.look()
                self.onChange?()
            }
        }
    }
}
