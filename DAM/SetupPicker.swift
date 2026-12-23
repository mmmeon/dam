//
//  SetupPicker.swift
//
//  The setups hotkey's picker: the saved setups, opened on the one in effect (or the next
//  one, as set); each further press moves on, and the choice picker handles the rest
//  (numbers, Return, pausing, Esc, the Touch Bar and speech).
//

import AppKit

private extension HUDHint {
    static let setupChanging = HUDHint(leading: "Changing displays", trailing: "")
}

final class SetupPicker {

    static let shared = SetupPicker()

    private let picker = ChoicePicker(idPrefix: "\(AppIdentity.shortID).setup",
                                      pickedHint: { _ in .setupChanging })

    private init() {}

    /// Opens the picker, or moves to the next setup when already open. Picking the setup in
    /// effect changes nothing.
    func advance() {
        guard !picker.advanceIfOpen() else { return }
        let setups = SavedSetups.all
        guard !setups.isEmpty else {
            SpeechSynthesizer.shared.announce(Spoken.noSetups)
            return
        }
        let inEffect = SetupController.shared.inEffect(among: setups)
        let current = setups.firstIndex { $0.id == inEffect?.id }
        picker.open(choices: setups.map(\.name), current: current) { i in
            guard i != current else { return }
            SetupController.shared.apply(setups[i])
        }
    }

#if DEBUG
    /// Plays the picker on sample setups, without changing the displays.
    func playDebugPreview() {
        picker.playPreview(["Desk", "Couch", "Presenting"])
    }
#endif
}
