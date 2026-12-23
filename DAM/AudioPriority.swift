//
//  AudioPriority.swift
//
//  The sound outputs in the user's order of preference, and when that order counts: only as
//  an output connects or drops. Between those the output is whatever was picked last, in DAM,
//  by a setup or in macOS, so the list never takes back a choice.
//
//  Outputs not on the list are left to macOS: one that connects is followed or not as before.
//

import Foundation

struct AudioPriorityEntry: Codable, Equatable {
    /// CoreAudio's identity for the device, the same from one connection to the next.
    var uid: String
    /// What it was called when added, to name it while it is away.
    var name: String

    var label: String { VisibilityPreferences.nickname(.audio, for: name) ?? name }
}

enum AudioPriorityList {
    private static let key = "\(AppIdentity.shortID).audio.priority"

    /// The outputs, best first; empty leaves every choice to macOS.
    static var entries: [AudioPriorityEntry] {
        get {
            guard let data = UserDefaults.dam.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([AudioPriorityEntry].self, from: data)) ?? []
        }
        set { UserDefaults.dam.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }
}

/// Follows the outputs and says which to use as one connects or drops. By UID throughout: a
/// device gets a new AudioDeviceID each time it connects.
struct AudioPriorityTracker {
    /// How soon after a change macOS may switch the output by itself, which is undone once.
    static let holdTime: TimeInterval = 2
    /// How soon a dropped output must be back to be used again whatever its place: a display's
    /// drops for a moment as its resolution changes.
    static let returnTime: TimeInterval = 10
    /// How soon before it drops macOS may leave an output.
    static let leaveTime: TimeInterval = 1

    private var known: Set<String>
    /// The output in use, as last seen or set.
    private var last: String?
    private var left: (uid: String, at: Date)?
    private var lost: (uid: String, at: Date)?
    private var hold: (uid: String, at: Date)?

    init(present: Set<String>, current: String?) {
        known = present
        last = current
    }

    /// Notes that DAM was asked to use `uid`: a choice, which ends anything waiting.
    mutating func chose(_ uid: String?) {
        guard uid != last else { return }
        last = uid
        left = nil
        lost = nil
        hold = nil
    }

    /// The outputs or the one in use changed: the output that should be in use, which may be
    /// `current` already, or nil to leave it to macOS and the user.
    mutating func changed(present: Set<String>, current: String?, order: [String], now: Date) -> String? {
        let added = present.subtracting(known), dropped = known.subtracting(present)
        known = present
        let previous = last
        var target: String?

        if order.isEmpty {
            lost = nil
            hold = nil
        } else if let gone = goneOutput(dropped, previous: previous, now: now) {
            lost = (gone, now)
            target = order.first(where: present.contains)
        } else if let back = lost, added.contains(back.uid), now.timeIntervalSince(back.at) < Self.returnTime {
            lost = nil
            target = back.uid
        } else if let best = order.first(where: added.contains) {
            // One lower on the list than the one in use doesn't take over, even if macOS did.
            target = Self.rank(best, in: order) < Self.rank(previous, in: order) ? best : previous
        }

        if let target {
            hold = (target, now)
        } else if let held = hold, current != previous {
            if now.timeIntervalSince(held.at) < Self.holdTime, present.contains(held.uid) { target = held.uid }
            hold = nil
        }

        if let target {
            last = target
            left = nil
        } else if current != previous {
            left = previous.map { ($0, now) }
            last = current
        }
        return target
    }

    /// The output in use that is among `dropped`, or that macOS left just before it dropped.
    private func goneOutput(_ dropped: Set<String>, previous: String?, now: Date) -> String? {
        if let previous, dropped.contains(previous) { return previous }
        if let left, dropped.contains(left.uid), now.timeIntervalSince(left.at) < Self.leaveTime { return left.uid }
        return nil
    }

    /// An output's place; one that isn't listed comes after all that are.
    private static func rank(_ uid: String?, in order: [String]) -> Int {
        uid.flatMap(order.firstIndex) ?? order.count
    }
}
