//
//  SavedSetup.swift
//
//  A named setup of the displays: where each is, its resolution and rotation, which mirror
//  one another, which is main, and the sound output. What applying one takes is worked out
//  here, apart from the displays (VideoManager+Setups.swift makes the changes, and
//  SetupController.swift decides when).
//
//  Displays are known by `DisplayInfo.id`: the built-in one's own, else the name the app
//  gives each display, which it keeps from one connection to the next.
//

import CoreGraphics
import Foundation

struct SavedSetup: Codable, Equatable, Identifiable {

    /// A resolution, by what it is: a display can renumber its modes when it comes back.
    struct Mode: Codable, Equatable {
        var width: Int
        var height: Int
        var pixelWidth: Int
        var pixelHeight: Int
        var refreshRate: Double
        /// Whether a virtual anchor drove the display at it.
        var isVirtual: Bool

        init(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshRate: Double, isVirtual: Bool) {
            self.width = width
            self.height = height
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.refreshRate = refreshRate
            self.isVirtual = isVirtual
        }

        init(_ mode: DisplayMode, isVirtual: Bool) {
            self.init(width: mode.width, height: mode.height, pixelWidth: mode.pixelWidth,
                      pixelHeight: mode.pixelHeight, refreshRate: mode.refreshRate, isVirtual: isVirtual)
        }

        func sameSize(as mode: DisplayMode) -> Bool {
            width == mode.width && height == mode.height
                && pixelWidth == mode.pixelWidth && pixelHeight == mode.pixelHeight
        }

        /// Whether `mode` is this one. A virtual display may report 119.88 Hz for 120; a
        /// display's own 59.94 Hz is another mode than its 60 Hz.
        func matches(_ mode: DisplayMode) -> Bool {
            guard sameSize(as: mode) else { return false }
            return isVirtual ? Int(refreshRate.rounded()) == mode.roundedRefreshRate
                             : abs(refreshRate - mode.refreshRate) < 0.01
        }

        /// This mode among `modes`, else the one of its size nearest its rate; nil when the
        /// size isn't there.
        func best(in modes: [DisplayMode]) -> DisplayMode? {
            modes.first(where: matches)
                ?? modes.filter(sameSize).min { abs($0.refreshRate - refreshRate) < abs($1.refreshRate - refreshRate) }
        }
    }

    struct Display: Codable, Equatable {
        /// `DisplayInfo.id`.
        var id: String
        /// What it was called when saved, to name it while it is away.
        var name: String
        /// A streaming display comes and goes with its stream, which sets its size: only its
        /// place is kept, and it needn't be there for the setup to be complete.
        var isStreaming = false
        /// `DisplayRotation`'s raw value; nil for a display that can't be turned.
        var rotation: Int?
    }

    /// One desktop of the arrangement: a display, or a mirror set with the display the others
    /// mirror first.
    struct Desktop: Codable, Equatable {
        var displays: [Display]
        var x: Double
        var y: Double
        var isMain: Bool
        /// The first display's; nil when it is a streaming one.
        var mode: Mode?

        var ids: [String] { displays.map(\.id) }
        var origin: CGPoint { CGPoint(x: x, y: y) }
    }

    struct Audio: Codable, Equatable {
        var uid: String
        var name: String
    }

    var id = UUID()
    var name: String
    var desktops: [Desktop]
    /// The sound output, or nil to leave it as it is.
    var audio: Audio?
    /// Applied when exactly its displays come to be connected.
    var isAutomatic = false

    var displays: [Display] { desktops.flatMap(\.displays) }

    /// The displays that must be connected, and no others, for the setup to apply on its own.
    var requiredIDs: Set<String> { Set(displays.filter { !$0.isStreaming }.map(\.id)) }

    // MARK: - Applying

    /// The setup's desktops with only the displays in `connected`. A mirror set whose first
    /// display is away goes by its next one, whose own resolution isn't known.
    func desktops(connected: Set<String>) -> [Desktop] {
        desktops.compactMap { desktop in
            var present = desktop
            present.displays = desktop.displays.filter { connected.contains($0.id) }
            guard let first = present.displays.first else { return nil }
            if first.id != desktop.displays.first?.id { present.mode = nil }
            return present
        }
    }

    enum MirrorStep: Equatable {
        /// Takes the display out of its mirror set, or its set apart when the others mirror it.
        case extend(String)
        /// Makes exactly `slaves` mirror `master`.
        case mirror(master: String, slaves: [String])
    }

    /// The steps that take the mirror sets from `current` to `wanted`, each a list of display
    /// IDs with the mirrored one first. A display in neither is left alone, unless it is in a
    /// set that has to change.
    static func mirrorSteps(from current: [[String]], to wanted: [[String]]) -> [MirrorStep] {
        var sets = current.filter { $0.count > 1 }
        var steps: [MirrorStep] = []
        // What `extend` does to the sets.
        func free(_ id: String) {
            sets = sets.compactMap { set in
                guard set.contains(id), set[0] != id else { return set.first == id ? nil : set }
                let rest = set.filter { $0 != id }
                return rest.count > 1 ? rest : nil
            }
        }
        for desktop in wanted where desktop.count == 1 && sets.contains(where: { $0.contains(desktop[0]) }) {
            steps.append(.extend(desktop[0]))
            free(desktop[0])
        }
        for desktop in wanted where desktop.count > 1 {
            if sets.contains(where: { $0[0] == desktop[0] && Set($0) == Set(desktop) }) { continue }
            steps.append(.mirror(master: desktop[0], slaves: Array(desktop.dropFirst())))
            desktop.forEach(free)
            sets.append(desktop)
        }
        return steps
    }

    // MARK: - In effect

    /// Whether `now`, the displays as they are, is this setup. Streaming displays don't count.
    func isInEffect(_ now: SavedSetup) -> Bool {
        if let audio, audio.uid != now.audio?.uid { return false }
        let mine = Self.compared(desktops), theirs = Self.compared(now.desktops)
        guard mine.count == theirs.count else { return false }
        return mine.allSatisfy { desktop in
            guard let other = theirs.first(where: { $0.ids.first == desktop.ids.first }) else { return false }
            return Set(desktop.ids) == Set(other.ids) && desktop.origin == other.origin
                && desktop.isMain == other.isMain && Self.sameMode(desktop.mode, other.mode)
                && desktop.displays.first?.rotation == other.displays.first?.rotation
        }
    }

    private static func compared(_ desktops: [Desktop]) -> [Desktop] {
        desktops.compactMap { desktop in
            var kept = desktop
            kept.displays.removeAll(where: \.isStreaming)
            return kept.displays.isEmpty ? nil : kept
        }
    }

    private static func sameMode(_ a: Mode?, _ b: Mode?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.width == b.width && a.height == b.height && a.pixelWidth == b.pixelWidth
            && a.pixelHeight == b.pixelHeight && a.isVirtual == b.isVirtual
            && a.refreshRate.rounded() == b.refreshRate.rounded()
    }
}

// MARK: - The saved ones

enum SavedSetups {
    private static let key = "\(AppIdentity.shortID).setups"

    static let didChange = Notification.Name("\(AppIdentity.shortID).setups.didChange")

    /// The setups, in the user's order.
    static var all: [SavedSetup] {
        get {
            guard let data = UserDefaults.dam.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([SavedSetup].self, from: data)) ?? []
        }
        set {
            UserDefaults.dam.set(try? JSONEncoder().encode(newValue), forKey: key)
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    /// `setups` with `setup` saved: in place of the one of its name, whose identity and
    /// automatic setting it takes, else at the end.
    static func saving(_ setup: SavedSetup, in setups: [SavedSetup]) -> [SavedSetup] {
        var setups = setups
        guard let i = setups.firstIndex(where: { sameName($0.name, setup.name) }) else { return setups + [setup] }
        var saved = setup
        saved.id = setups[i].id
        saved.isAutomatic = setups[i].isAutomatic
        setups[i] = saved
        return saved.isAutomatic ? settingAutomatic(true, id: saved.id, in: setups) : setups
    }

    /// `setups` with the one called `id` applied automatically or not. Of those for the same
    /// displays only one can be.
    static func settingAutomatic(_ on: Bool, id: UUID, in setups: [SavedSetup]) -> [SavedSetup] {
        guard let chosen = setups.first(where: { $0.id == id }) else { return setups }
        return setups.map { setup in
            var setup = setup
            if setup.id == id { setup.isAutomatic = on }
            else if on, setup.requiredIDs == chosen.requiredIDs { setup.isAutomatic = false }
            return setup
        }
    }

    /// `setups` with the one called `id` renamed; unchanged for a blank name or one in use.
    static func renaming(id: UUID, to name: String, in setups: [SavedSetup]) -> [SavedSetup] {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !setups.contains(where: { $0.id != id && sameName($0.name, name) }) else { return setups }
        return setups.map { setup in
            var setup = setup
            if setup.id == id { setup.name = name }
            return setup
        }
    }

    /// The setup to apply on its own once exactly the displays `connected` are, if any.
    static func automatic(for connected: Set<String>, in setups: [SavedSetup]) -> SavedSetup? {
        setups.first { $0.isAutomatic && !$0.requiredIDs.isEmpty && $0.requiredIDs == connected }
    }

    /// "Setup 1", or the next number free.
    static func freeName(in setups: [SavedSetup]) -> String {
        let names = (1...setups.count + 1).lazy.map { "Setup \($0)" }
        return names.first { name in !setups.contains { sameName($0.name, name) } } ?? "Setup"
    }

    private static func sameName(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
}
