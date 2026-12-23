//
//  AudioManager.swift
//

import CoreAudio
import Foundation

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String

    /// What the app shows for this device: its nickname if the user set one, else its name.
    var label: String { VisibilityPreferences.nickname(.audio, for: name) ?? name }
}

final class AudioManager: ObservableObject {
    /// All hardware output devices, regardless of visibility preference.
    private(set) var allOutputDevices: [AudioDevice] = []
    /// Devices filtered by VisibilityPreferences — used by the menu and Touch Bar.
    @Published private(set) var devices: [AudioDevice] = []
    @Published private(set) var defaultDeviceID: AudioDeviceID = kAudioObjectUnknown

    private var knownDeviceIDs: Set<AudioDeviceID> = []
    private var lastDefaultID: AudioDeviceID = kAudioObjectUnknown
    /// Devices that appeared recently, with when they appeared. macOS may switch the
    /// default output to one shortly after it shows up.
    private var recentlyAdded: [AudioDeviceID: Date] = [:]
    /// Applies the user's order of outputs as one connects or drops.
    private var priority = AudioPriorityTracker(present: [], current: nil)
    /// Whether the order waits, as while a remote session has the sound its way.
    var isPriorityHeld: () -> Bool = { false }

    init() {
        knownDeviceIDs = Set(fetchOutputDevices().map(\.id))
        lastDefaultID = fetchDefaultOutputDeviceID()
        priority = AudioPriorityTracker(present: Set(knownDeviceIDs.compactMap(Self.uid)), current: Self.uid(of: lastDefaultID))
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListenerBlock(system, &addr, DispatchQueue.main) { [weak self] _, _ in
                self?.hardwareChanged()
            }
        }
    }

    /// Tracks newly added devices, applies the user's order of outputs, and, for an output it
    /// doesn't decide on, undoes macOS's switch to a new display's audio when the user has
    /// turned off following it.
    private func hardwareChanged() {
        let now = Date()
        let ids = Set(fetchOutputDevices().map(\.id))
        for id in ids.subtracting(knownDeviceIDs) { recentlyAdded[id] = now }
        knownDeviceIDs = ids
        recentlyAdded = recentlyAdded.filter { now.timeIntervalSince($0.value) < 5 }

        let current = fetchDefaultOutputDeviceID()
        let wanted = priority.changed(present: Set(ids.compactMap(Self.uid)), current: Self.uid(of: current),
                                      order: isPriorityHeld() ? [] : AudioPriorityList.entries.map(\.uid), now: now)
        if let wanted, let id = Self.deviceID(forUID: wanted) {
            recentlyAdded[current] = nil
            if id == current { lastDefaultID = current } else { setDefaultDeviceID(id) }
        } else if Self.undoesSwitch(to: current, from: lastDefaultID, devices: ids, recentlyAdded: recentlyAdded,
                             follows: VisibilityPreferences.followNewDisplayAudio,
                             isDisplay: isDisplayDevice) {
            recentlyAdded[current] = nil
            setDefaultDeviceID(lastDefaultID)
        } else {
            lastDefaultID = current
        }
        refresh()
    }

    /// Whether macOS's switch of the default output from `previous` to `current` is to be
    /// undone: the user doesn't follow a new display's audio, `current` is a display's audio
    /// that appeared within the last moments, and `previous` is still there to go back to.
    static func undoesSwitch(to current: AudioDeviceID, from previous: AudioDeviceID,
                             devices: Set<AudioDeviceID>, recentlyAdded: [AudioDeviceID: Date],
                             follows: Bool, isDisplay: (AudioDeviceID) -> Bool) -> Bool {
        current != previous && !follows && recentlyAdded[current] != nil
            && isDisplay(current) && devices.contains(previous)
    }

    func refresh() {
        let fetched = fetchOutputDevices()
        Self.undoOldVirtualRule(fetched, transport: transportType)
        autoHideNewVirtualDevices(in: fetched)
        if allOutputDevices != fetched { allOutputDevices = fetched }
        applyVisibility()
        let newID = fetchDefaultOutputDeviceID()
        if defaultDeviceID != newID { defaultDeviceID = newID }
    }

    /// On first discovery, virtual devices are hidden by default so they don't
    /// clutter the list. The user can re-enable them in Settings at any time.
    /// The hiding step is skipped when autoHideVirtualAudio is off, but seen-device
    /// tracking always runs so toggling the preference later has no retroactive effect.
    private func autoHideNewVirtualDevices(in devices: [AudioDevice]) {
        Self.autoHideNewDevices(devices) { !self.isHardwareDevice($0) }
    }

    /// The core of `autoHideNewVirtualDevices(in:)`, told which devices are virtual.
    static func autoHideNewDevices(_ devices: [AudioDevice], isVirtual: (AudioDeviceID) -> Bool) {
        var seen = VisibilityPreferences.seenAudioDevices
        for device in devices where !seen.contains(device.name) {
            if VisibilityPreferences.autoHideVirtualAudio && isVirtual(device.id) {
                VisibilityPreferences.setVisible(false, audioDevice: device.name)
            }
            seen.insert(device.name)
        }
        VisibilityPreferences.seenAudioDevices = seen
    }

    /// Shows again, once, the devices that the old virtual rule hid on first sight and the
    /// current one doesn't: PCI, AVB, unknown and other transports that aren't virtual.
    ///
    /// Which hidden device the rule hid and which the user hid isn't stored. So the devices
    /// checked are those hidden and seen when this first runs, while hiding new virtual
    /// devices is on (with it off, the rule hid nothing): any hidden later is the user's.
    /// Each is checked, by its transport, the first time it is connected after that; one the
    /// old rule wouldn't have hidden stays hidden. One the user hid by hand that the rule had
    /// already hidden shows again; unchecking it in Settings hides it for good.
    static func undoOldVirtualRule(_ devices: [AudioDevice], transport: (AudioDeviceID) -> UInt32?) {
        let stored = VisibilityPreferences.audioHiddenByOldRule
        // Done once every device it hid has been seen again.
        if stored?.isEmpty == true { return }
        var pending = stored
            ?? (VisibilityPreferences.autoHideVirtualAudio
                ? VisibilityPreferences.hiddenAudioDevices.intersection(VisibilityPreferences.seenAudioDevices)
                : [])
        for device in devices where pending.contains(device.name) {
            let t = transport(device.id)
            if oldRuleHid(transport: t) && !isVirtual(transport: t) {
                VisibilityPreferences.setVisible(true, audioDevice: device.name)
            }
            pending.remove(device.name)
        }
        if pending != stored { VisibilityPreferences.audioHiddenByOldRule = pending }
    }

    /// Whether the virtual rule before 2026-10-23 hid a device of `transport` on first sight:
    /// every transport it could read but the hardware ones it listed.
    static func oldRuleHid(transport: UInt32?) -> Bool {
        guard let transport else { return false }
        return ![kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB,
                 kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypeBluetooth,
                 kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeHDMI,
                 kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeAirPlay,
                 kAudioDeviceTransportTypeThunderbolt].contains(transport)
    }

    /// Re-applies the current visibility preferences without re-querying CoreAudio.
    func applyVisibility() {
        let filtered = AudioManager.filter(devices: allOutputDevices, hidden: VisibilityPreferences.hiddenAudioDevices)
        if devices != filtered { devices = filtered }
    }

    static func filter(devices: [AudioDevice], hidden: Set<String>) -> [AudioDevice] {
        devices.filter { !hidden.contains($0.name) }
    }

    func setDefaultDevice(_ device: AudioDevice) {
        setDefaultDeviceID(device.id)
    }

    /// Makes the device with `uid` the default output; false when it isn't connected or
    /// macOS didn't take it, as for a device that can't be the default.
    @discardableResult
    func setDefaultDevice(uid: String) -> Bool {
        guard let id = Self.deviceID(forUID: uid), setDefaultDeviceID(id) else { return false }
        let current = fetchDefaultOutputDeviceID()
        guard current == id else {
            defaultDeviceID = current
            lastDefaultID = current
            return false
        }
        return true
    }

    /// The UID of the default output, or nil when there is none.
    var defaultDeviceUID: String? { Self.uid(of: fetchDefaultOutputDeviceID()) }

    /// Makes `id` the default output; false when CoreAudio refused, as for a device that has
    /// gone, and then the output shown is the one in effect.
    @discardableResult
    private func setDefaultDeviceID(_ id: AudioDeviceID) -> Bool {
        var propAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = id
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propAddr, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &deviceID
        )
        guard status == noErr else {
            NSLog("\(AppIdentity.name): setting the sound output to device \(id) failed: \(status)")
            let current = fetchDefaultOutputDeviceID()
            if defaultDeviceID != current { defaultDeviceID = current }
            priority.chose(Self.uid(of: current))
            return false
        }
        defaultDeviceID = id
        lastDefaultID = id
        priority.chose(Self.uid(of: id))
        return true
    }

    /// The device's persistent UID. Unlike its AudioDeviceID, it survives reconnects and reboots.
    static func uid(of id: AudioDeviceID) -> String? {
        stringProperty(kAudioDevicePropertyDeviceUID, of: id)
    }

    /// The current AudioDeviceID of the device with `uid`, or nil when it isn't connected.
    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID = uid as CFString
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { qualifier in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &addr, UInt32(MemoryLayout<CFString>.size), qualifier, &size, &deviceID
            )
        }
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }

    // MARK: - Private

    private func fetchOutputDevices() -> [AudioDevice] {
        var propAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propAddr, 0, nil, &dataSize
        ) == noErr else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propAddr, 0, nil, &dataSize, &ids
        ) == noErr else { return [] }

        return ids.compactMap { id -> AudioDevice? in
            // Only include devices that have output streams.
            var outAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            AudioObjectGetPropertyDataSize(id, &outAddr, 0, nil, &streamSize)
            guard streamSize > 0 else { return nil }
            guard let name = Self.stringProperty(kAudioObjectPropertyName, of: id) else { return nil }
            return AudioDevice(id: id, name: name)
        }
    }

    private func fetchDefaultOutputDeviceID() -> AudioDeviceID {
        var propAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propAddr, 0, nil, &size, &deviceID
        )
        return deviceID
    }

    private func transportType(_ id: AudioDeviceID) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &transport) == noErr else { return nil }
        return transport
    }

    /// True for a display's audio: HDMI or DisplayPort transport.
    private func isDisplayDevice(_ id: AudioDeviceID) -> Bool {
        let t = transportType(id)
        return t == kAudioDeviceTransportTypeHDMI || t == kAudioDeviceTransportTypeDisplayPort
    }

    /// Returns true unless the device is virtual.
    private func isHardwareDevice(_ id: AudioDeviceID) -> Bool {
        !Self.isVirtual(transport: transportType(id))
    }

    /// True for the transports of virtual devices (Teams, Zoom, BlackHole, Loopback, etc.):
    /// virtual and aggregate ones. Any other, PCI, AVB, Continuity, unknown or unreadable
    /// among them, is a device's own and stays shown.
    static func isVirtual(transport: UInt32?) -> Bool {
        switch transport {
        case kAudioDeviceTransportTypeVirtual,
             kAudioDeviceTransportTypeAggregate,
             kAudioDeviceTransportTypeAutoAggregate:
            return true
        default:
            return false
        }
    }

    /// Reads a CFString property such as kAudioObjectPropertyName, taking ownership of the retained CFString.
    private static func stringProperty(_ selector: AudioObjectPropertySelector, of id: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStrPtr: Unmanaged<CFString>? = nil
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &cfStrPtr) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr, let ptr = cfStrPtr else { return nil }
        return ptr.takeRetainedValue() as String
    }
}
