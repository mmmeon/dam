//
//  VideoManager+Setups.swift
//
//  Reads the displays as a setup's desktops, and makes them as a saved setup has them: the
//  mirror sets first, then rotations, then resolutions, and the positions last, as each of
//  the others can move the displays. Every step waits for the one before it to land.
//

import CoreGraphics
import Foundation
import os.log

private let setupLog = Logger(subsystem: AppIdentity.bundleID, category: "Setups")

extension VideoManager {

    /// The displays that are on, by `DisplayInfo.id`.
    var displaysOn: [DisplayInfo] {
        (allConnectedDisplays + allAirPlayDevices).filter { $0.isConnected && $0.cgDisplayID != 0 }
    }

    /// The displays shown at `placement`, the one that positions it first: itself, or the one
    /// its virtual anchor or stand-in stands for.
    private func displays(at placement: DisplayPlacement) -> [DisplayInfo] {
        let first = placement.memberIDs.contains(placement.id) ? placement.id
            : anchorTarget(of: placement.id) ?? standInTarget(of: placement.id) ?? placement.memberIDs.first
        let on = displaysOn
        return placement.memberIDs.sorted { ($0 == first ? 0 : 1) < ($1 == first ? 0 : 1) }
            .compactMap { id in on.first { $0.cgDisplayID == id } }
    }

    /// The displays as they are now, as a setup keeps them.
    func currentDesktops() -> [SavedSetup.Desktop] {
        currentLayout().placements.compactMap { placement in
            let shown = displays(at: placement)
            guard let first = shown.first else { return nil }
            var mode: SavedSetup.Mode?
            if !first.isStreaming {
                let now = currentModes(for: first)
                mode = (now.anchor ?? now.native).map { SavedSetup.Mode($0, isVirtual: now.anchor != nil) }
            }
            return SavedSetup.Desktop(
                displays: shown.map {
                    SavedSetup.Display(id: $0.id, name: $0.label, isStreaming: $0.isStreaming,
                                       rotation: $0.isStreaming ? nil : rotation(of: $0)?.rawValue)
                },
                x: placement.frame.minX, y: placement.frame.minY, isMain: placement.isMain, mode: mode)
        }
    }

    /// The mirror sets and lone displays now, as display IDs, the mirrored one first.
    fileprivate var currentMirrorSets: [[String]] {
        currentLayout().placements.map { displays(at: $0).map(\.id) }.filter { !$0.isEmpty }
    }

    /// Whether nothing DAM started on the displays is still under way, an anchor being made
    /// for one included.
    fileprivate var displaysAreSettled: Bool {
        !displayChangeInFlight && virtualAnchorStore.keys.allSatisfy { name in
            guard let anchor = virtualAnchorCGIDs[name], let target = virtualAnchorTargets[name] else { return false }
            return CGDisplayMirrorsDisplay(target) == anchor
        }
    }

    /// Makes the displays as `desktops`, of displays that are all on, has them. `completion`
    /// gets the names of the displays something couldn't be done for, on the main queue.
    func apply(_ desktops: [SavedSetup.Desktop], completion: @escaping ([String]) -> Void) {
        SetupRun(self, desktops, completion).start()
    }
}

/// One application of a setup; its pending steps keep it alive.
private final class SetupRun {
    private let video: VideoManager
    private let desktops: [SavedSetup.Desktop]
    private let completion: ([String]) -> Void
    private var failed: [String] = []

    init(_ video: VideoManager, _ desktops: [SavedSetup.Desktop], _ completion: @escaping ([String]) -> Void) {
        self.video = video
        self.desktops = desktops
        self.completion = completion
    }

    func start() {
        setupLog.debug("applying \(self.desktops.map(\.ids), privacy: .public)")
        whenSettled {
            let steps = SavedSetup.mirrorSteps(from: self.video.currentMirrorSets, to: self.desktops.map(\.ids))
            self.each(steps, self.mirror) {
                self.each(self.desktops.flatMap(\.displays), self.rotate) {
                    self.each(self.desktops, self.setMode) { self.arrange(attempt: 0) }
                }
            }
        }
    }

    // MARK: Running

    /// Runs `step` on each item in turn, the displays settled before each, then `then`.
    private func each<Item>(_ items: [Item], _ step: @escaping (Item, @escaping () -> Void) -> Void,
                            then: @escaping () -> Void) {
        guard let first = items.first else { return then() }
        step(first) { self.whenSettled { self.each(Array(items.dropFirst()), step, then: then) } }
    }

    /// Runs `then` once DAM has no display change under way, or after 20 s of waiting.
    private func whenSettled(after delay: TimeInterval = 0, _ then: @escaping () -> Void) {
        wait(until: { self.video.displaysAreSettled }, after: delay, for: 20) { settled in
            if !settled { setupLog.error("the displays didn't settle; going on") }
            then()
        }
    }

    private func wait(until done: @escaping () -> Bool, after delay: TimeInterval = 0, for limit: TimeInterval,
                      _ then: @escaping (Bool) -> Void) {
        guard delay <= 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.wait(until: done, for: limit, then) }
            return
        }
        if done() { return then(true) }
        guard limit > 0 else { return then(false) }
        wait(until: done, after: 0.25, for: limit - 0.25, then)
    }

    /// The display as it is now, or nil once it has gone.
    private func live(_ id: String) -> DisplayInfo? { video.displaysOn.first { $0.id == id } }

    private func fail(_ display: String, _ why: String) {
        setupLog.error("\(display, privacy: .public): \(why, privacy: .public)")
        let name = live(display)?.label ?? display
        if !failed.contains(name) { failed.append(name) }
    }

    /// Goes on to `next`, noting a change to `display` that failed.
    private func report(_ display: String, _ next: @escaping () -> Void) -> (Result<Void, VideoManager.MirrorError>) -> Void {
        { result in
            if case .failure(let error) = result { self.fail(display, String(describing: error)) }
            next()
        }
    }

    // MARK: Steps

    private func mirror(_ step: SavedSetup.MirrorStep, _ next: @escaping () -> Void) {
        switch step {
        case .extend(let id):
            guard let display = live(id) else { return next() }
            video.extend(display, completion: report(id, next))
        case .mirror(let id, let slaves):
            let others = slaves.compactMap(live)
            guard let display = live(id), !others.isEmpty else { return next() }
            video.mirror(display, on: others, completion: report(id, next))
        }
    }

    private func rotate(_ saved: SavedSetup.Display, _ next: @escaping () -> Void) {
        guard let wanted = saved.rotation.flatMap(DisplayRotation.init(rawValue:)), let display = live(saved.id),
              let now = video.rotation(of: display), now != wanted else { return next() }
        video.setRotation(wanted, for: display) { done in
            if !done { self.fail(saved.id, "couldn't be turned") }
            // macOS turns a display, and lists its modes turned, a moment after it says so.
            self.whenSettled(after: 1.5, next)
        }
    }

    /// Not for a display shown turned through a stand-in, whose desktop is the stand-in's.
    private func setMode(_ desktop: SavedSetup.Desktop, _ next: @escaping () -> Void) {
        guard let id = desktop.ids.first, let mode = desktop.mode, let display = live(id), !display.isStreaming,
              video.rotatedPresentations[display.name] == nil,
              video.userMirrorMaster(of: display.cgDisplayID) == nil,
              // Only an iPad keeps its anchor while others mirror it.
              !(mode.isVirtual && desktop.ids.count > 1 && !display.isSidecar) else { return next() }
        let now = video.currentModes(for: display)
        if let current = now.anchor ?? now.native, mode.isVirtual == (now.anchor != nil), mode.matches(current) {
            return next()
        }
        if mode.isVirtual {
            setVirtualMode(mode, for: display, next)
        } else if display.isSidecar, video.hasVirtualAnchor(for: display.name) {
            // Saved while iPads weren't given a virtual display; DAM gives each one now.
            next()
        } else {
            withoutAnchor(display) { self.setOwnMode(mode, for: display, next) }
        }
    }

    /// Releases the display's anchor, if it has one, and waits out the layout put back after.
    private func withoutAnchor(_ display: DisplayInfo, _ then: @escaping () -> Void) {
        guard video.hasVirtualAnchor(for: display.name) else { return then() }
        video.disableVirtualAnchor(for: display) { self.whenSettled(after: 2.5, then) }
    }

    private func setOwnMode(_ mode: SavedSetup.Mode, for display: DisplayInfo, _ next: @escaping () -> Void) {
        guard let best = mode.best(in: video.availableModes(for: display.cgDisplayID)) else {
            fail(display.id, "doesn't offer \(mode.width)×\(mode.height)")
            return next()
        }
        video.setMode(best, for: display.cgDisplayID, completion: report(display.id, next))
    }

    private func setVirtualMode(_ mode: SavedSetup.Mode, for display: DisplayInfo, _ next: @escaping () -> Void) {
        let context = video.displayContext(for: display)
        let select = { (wanted: DisplayMode) in
            self.video.selectVirtualMode(wanted, for: display)
            let saved = SavedSetup.Mode(wanted, isVirtual: true)
            self.wait(until: { self.video.currentModes(for: display).anchor.map(saved.matches) ?? false }, for: 20) { done in
                if !done { self.fail(display.id, "its virtual display didn't come to \(wanted.id)") }
                // DAM puts the layout around the anchor back up to 2 s after its mode is set.
                self.whenSettled(after: 2.5, next)
            }
        }
        if display.isSidecar || context == .airPlay {
            let modes = display.isSidecar ? video.sidecarResolutionOptions(for: display).modes
                                          : VideoManager.virtualModes(for: context)
            guard let wanted = mode.best(in: modes) else {
                fail(display.id, "has no virtual \(mode.width)×\(mode.height)")
                return next()
            }
            return select(wanted)
        }
        // A monitor's anchor has only the size the monitor was at when it was made.
        let rate = Int(mode.refreshRate.rounded())
        guard VisibilityPreferences.effectiveVirtualRefreshRates(for: context).contains(rate) else {
            fail(display.id, "\(rate) Hz is off for its virtual display")
            return next()
        }
        let wanted = VideoManager.virtualMode(width: mode.width, height: mode.height, refreshRate: rate,
                                              pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight)
        if let anchor = video.currentModes(for: display).anchor, mode.sameSize(as: anchor) { return select(wanted) }
        withoutAnchor(display) {
            if let own = self.video.currentMode(for: display.cgDisplayID), mode.sameSize(as: own) { return select(wanted) }
            guard let own = mode.best(in: self.video.availableModes(for: display.cgDisplayID)) else {
                self.fail(display.id, "doesn't offer \(mode.width)×\(mode.height)")
                return next()
            }
            self.video.setMode(own, for: display.cgDisplayID) { result in
                guard case .success = result else { return self.report(display.id, next)(result) }
                self.whenSettled { select(wanted) }
            }
        }
    }

    /// Puts the desktops in their places, and once more if WindowServer then moved them.
    private func arrange(attempt: Int) {
        let layout = video.currentLayout()
        var origins: [CGDirectDisplayID: CGPoint] = [:]
        var main: CGDirectDisplayID?
        for desktop in desktops {
            guard let placement = layout.placements.first(where: { placement in
                origins[placement.id] == nil && desktop.ids.compactMap(live).contains { placement.memberIDs.contains($0.cgDisplayID) }
            }) else { continue }
            origins[placement.id] = desktop.origin
            if desktop.isMain { main = placement.id }
        }
        guard !origins.isEmpty else { return finish() }
        let wanted = layout.placing(at: origins)
        guard attempt == 0 || wanted.origins(makingMain: main) != layout.origins() else { return finish() }
        video.arrange(wanted, main: main) { result in
            if case .failure(let error) = result {
                self.fail(self.desktops.first { $0.isMain }?.ids.first ?? self.desktops[0].ids[0], "arranging: \(error)")
                return self.finish()
            }
            guard attempt == 0 else { return self.finish() }
            self.whenSettled(after: 1.5) { self.arrange(attempt: 1) }
        }
    }

    private func finish() {
        setupLog.debug("applied; failed for \(self.failed, privacy: .public)")
        completion(failed)
    }
}
