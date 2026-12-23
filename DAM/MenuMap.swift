//
//  MenuMap.swift
//
//  The map of the displays at the top of the menu: the Arrange Displays HUD's, smaller, with
//  the same drags. An open menu runs its own event loop, in the event tracking mode: it hands
//  a view no drag outside it nor a release over another item, and default mode timers wait.
//  So the map follows the mouse itself until the button is up, and all it waits for runs in
//  the common modes.
//

import AppKit
import Combine

/// Keeps a map on the live arrangement and makes what is dropped on it so.
final class DisplayMapBinding {
    private let videoManager: VideoManager
    private let map: DisplayMapView
    private var cancellable: AnyCancellable?
    /// Whether a change came during a drag, to be read once it ends.
    private var reloadPending = false
    /// Whether the map is on screen; the arrangement isn't read for one that isn't.
    var isShown: () -> Bool = { true }
    /// Called once the map has been read again.
    var onReload: (() -> Void)?

    init(_ map: DisplayMapView, videoManager: VideoManager) {
        self.map = map
        self.videoManager = videoManager
        map.onArrange = { [weak self] layout, main in
            self?.change { $0.arrange(layout, main: main, completion: $1) }
        }
        map.onMirror = { [weak self] id, targets in
            guard let layout = self?.map.layout else { return }
            self?.change { $0.mirror(placement: id, onto: targets, in: layout, completion: $1) }
        }
        map.onExtend = { [weak self] id, origin in
            self?.change { $0.extend(member: id, to: origin, completion: $1) }
        }
        map.currentLayout = { [weak videoManager] in videoManager?.currentLayout() }
        map.onDragEnded = { [weak self] in
            guard let self, self.reloadPending else { return }
            self.reload()
        }
        // On the main queue: the run loop as a scheduler waits while a menu is open.
        cancellable = videoManager.objectWillChange
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.reload() }
    }

    /// Re-reads the arrangement, or, while a drag is under way, once it ends.
    func reload() {
        guard isShown() else { return }
        guard !map.isDragging else { reloadPending = true; return }
        reloadPending = false
        map.layout = videoManager.currentLayout()
        onReload?()
    }

    /// Makes a change dropped on the map, and reloads once done, in place of a reload held
    /// back during the drag.
    private func change(_ make: (VideoManager, @escaping (Result<Void, VideoManager.MirrorError>) -> Void) -> Void) {
        reloadPending = false
        make(videoManager) { [weak self] result in
            if case .failure(let error) = result {
                SpeechSynthesizer.shared.announce(error.localizedDescription)
            }
            self?.reload()
        }
    }
}

/// The menu item's view. Each menu built has its own, as one can be open while the next is.
final class MenuMapView: NSView {
    private static let size = NSSize(width: 260, height: 132)

    private let map = DisplayMapView(isCompact: true)
    private let binding: DisplayMapBinding

    init(videoManager: VideoManager, onReload: @escaping () -> Void) {
        binding = DisplayMapBinding(map, videoManager: videoManager)
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        // As wide as the menu's widest item makes it.
        autoresizingMask = .width
        map.frame = bounds
        map.autoresizingMask = [.width, .height]
        addSubview(map)
        map.layout = videoManager.currentLayout()
        describe()
        binding.isShown = { [weak self] in self?.window != nil }
        binding.onReload = { [weak self, main = map.layout.main?.id] in
            guard let self else { return }
            self.describe()
            onReload()
            // The menu bar has gone to another display, and macOS leaves the open menu where no
            // display is, unseen, to take the next click.
            if Self.closesMenu(main: self.map.layout.main?.id, was: main, onScreen: self.window?.screen != nil) {
                self.enclosingMenuItem?.menu?.cancelTracking()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Says to VoiceOver what the map shows; its drags are in the displays' own submenus.
    private func describe() {
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Display arrangement: " + Self.summary(of: map.layout))
    }

    /// Whether the menu closes for a change made while it is open.
    static func closesMenu(main: CGDirectDisplayID?, was: CGDirectDisplayID?, onScreen: Bool) -> Bool {
        main != was || !onScreen
    }

    /// "lenovo (main), iPad (OpenDisplay)", from left to right.
    static func summary(of layout: DisplayLayout) -> String {
        layout.placements.sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }
            .map { $0.name + ($0.isMain ? " (main)" : "") }.joined(separator: ", ")
    }
}
