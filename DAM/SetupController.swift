//
//  SetupController.swift
//
//  Saves the displays and sound output as they are as a setup, and applies saved ones: when
//  picked, or, for those set to, when exactly their displays come to be connected. Applying
//  one connects nothing: displays that are away are left out, and named.
//

import Combine
import Foundation
import os.log

private let scLog = Logger(subsystem: AppIdentity.bundleID, category: "Setups")

/// Which displays an automatic setup was last looked for with, so that one is applied when
/// they change and not again while they stay, whatever the user changes meanwhile.
struct SetupTrigger {
    /// Nil until the first look: what is connected as DAM starts is left as it is.
    private(set) var seen: Set<String>?

    enum Look: Equatable {
        case same
        /// Look again once these have stayed for a moment.
        case changed
    }

    /// No displays at all, as with the lid closed or asleep, counts as no change.
    mutating func look(at connected: Set<String>) -> Look {
        guard !connected.isEmpty else { return .same }
        guard let seen else {
            self.seen = connected
            return .same
        }
        return connected == seen ? .same : .changed
    }

    mutating func settle(on connected: Set<String>) {
        if !connected.isEmpty { seen = connected }
    }
}

final class SetupController {

    static let shared = SetupController()

    /// How long the displays must stay the same before a setup is applied on its own, for
    /// macOS, and DAM with a display just connected, to finish laying them out.
    static let settleDelay: TimeInterval = 4

    /// Whether automatic setups wait, as while a remote session has the displays its way.
    var isHeld: () -> Bool = { false }
    /// Called once a setup has been applied.
    var onApplied: (() -> Void)?

    private weak var video: VideoManager?
    private weak var audio: AudioManager?
    private var trigger = SetupTrigger()
    private var pending: (connected: Set<String>, work: DispatchWorkItem)?
    private(set) var isApplying = false
    /// The last setup asked for while another was being applied.
    private var next: (setup: SavedSetup, completion: ((Outcome) -> Void)?)?
    private var cancellable: AnyCancellable?

    private init() {}

    func configure(video: VideoManager, audio: AudioManager) {
        self.video = video
        self.audio = audio
        cancellable = video.objectWillChange
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] in self?.displaysChanged() }
        displaysChanged()
    }

    // MARK: - Saving

    /// The displays and sound output as they are, as a setup called `name`.
    func current(named name: String = "") -> SavedSetup? {
        guard let video else { return nil }
        let desktops = video.currentDesktops()
        guard !desktops.isEmpty else { return nil }
        return SavedSetup(name: name, desktops: desktops, audio: currentAudio)
    }

    private var currentAudio: SavedSetup.Audio? {
        guard let audio, let uid = audio.defaultDeviceUID, let id = AudioManager.deviceID(forUID: uid) else { return nil }
        return SavedSetup.Audio(uid: uid, name: audio.allOutputDevices.first { $0.id == id }?.label ?? uid)
    }

    /// Saves what is there now under `name`, in place of a setup already called that; false
    /// when there is no name or nothing to save.
    @discardableResult
    func save(named name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let setup = current(named: name) else { return false }
        SavedSetups.all = SavedSetups.saving(setup, in: SavedSetups.all)
        SpeechSynthesizer.shared.announce(Spoken.savedSetup(name))
        return true
    }

    /// The saved setup the displays and sound output are in now.
    func inEffect(among setups: [SavedSetup] = SavedSetups.all) -> SavedSetup? {
        guard !setups.isEmpty, let now = current() else { return nil }
        return setups.first { $0.isInEffect(now) }
    }

    // MARK: - Applying

    enum Outcome: Equatable {
        /// Done, but for the displays or sound output something `failed` for and those `away`.
        case applied(failed: [String], away: [String])
        case displaysAway
        /// Another was asked for before this one's turn came.
        case replaced
    }

    /// Applies `setup`, once any being applied is done, in place of any other waiting.
    func apply(_ setup: SavedSetup, completion: ((Outcome) -> Void)? = nil) {
        guard let video else { return }
        guard !isApplying else {
            next?.completion?(.replaced)
            next = (setup, completion)
            return
        }
        video.refresh()
        let connected = Set(video.displaysOn.map(\.id))
        let desktops = setup.desktops(connected: connected)
        guard !desktops.isEmpty else {
            SpeechSynthesizer.shared.announce(Spoken.setupDisplaysAway(setup.name))
            completion?(.displaysAway)
            return
        }
        isApplying = true
        SpeechSynthesizer.shared.announce(Spoken.applyingSetup(setup.name))
        let away = setup.displays.filter { !$0.isStreaming && !connected.contains($0.id) }.map(\.name)
        video.apply(desktops) { [self] failed in
            var away = away, failed = failed
            // Last, as macOS can switch the output when a display changes.
            if let wanted = setup.audio, let audio, wanted.uid != audio.defaultDeviceUID,
               !audio.setDefaultDevice(uid: wanted.uid) {
                if AudioManager.deviceID(forUID: wanted.uid) == nil { away.append(wanted.name) } else { failed.append(wanted.name) }
            }
            isApplying = false
            if let next {
                self.next = nil
                apply(next.setup, completion: next.completion)
            } else if !failed.isEmpty {
                SpeechSynthesizer.shared.announce(Spoken.setupIncomplete(setup.name, failed: failed))
            } else if !away.isEmpty {
                SpeechSynthesizer.shared.announce(Spoken.setupApplied(setup.name, without: away))
            }
            completion?(.applied(failed: failed, away: away))
            onApplied?()
        }
    }

    // MARK: - Automatically

    /// The displays connected, but for the streaming ones, which come and go with their streams.
    private var connected: Set<String> {
        Set((video?.displaysOn ?? []).filter { !$0.isStreaming }.map(\.id))
    }

    private func displaysChanged() {
        let connected = connected
        // Gone and back, or never different: nothing to do.
        guard trigger.look(at: connected) == .changed else {
            pending?.work.cancel()
            pending = nil
            return
        }
        guard pending?.connected != connected else { return }
        wait(for: connected)
    }

    private func wait(for connected: Set<String>) {
        pending?.work.cancel()
        let work = DispatchWorkItem { [weak self] in self?.settled(on: connected) }
        pending = (connected, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay, execute: work)
    }

    private func settled(on expected: Set<String>) {
        pending = nil
        let connected = connected
        guard connected == expected else { return displaysChanged() }
        guard !isApplying, !isHeld() else { return wait(for: connected) }
        trigger.settle(on: connected)
        guard let setup = SavedSetups.automatic(for: connected, in: SavedSetups.all) else { return }
        // Already so, as when macOS put the displays back itself.
        if let now = current(), setup.isInEffect(now) { return }
        scLog.debug("\(connected.sorted(), privacy: .public) connected: applying '\(setup.name, privacy: .public)'")
        apply(setup)
    }
}
