import Foundation
import Testing
@testable import PrimuseKit

@Suite("Mac global hotkeys")
struct MacGlobalHotKeyPolicyTests {
    @Test("Global hotkeys default to disabled with every action unassigned")
    func defaultsAreDisabledAndUnassigned() {
        let config = MacGlobalHotKeyPolicy.defaultConfiguration
        #expect(!config.isEnabled)
        #expect(config.bindings.isEmpty)
        #expect(MacGlobalHotKeyPolicy.defaultBindings.isEmpty)
        #expect(MacGlobalHotKeyAction.allCases.allSatisfy { $0.defaultShortcut == nil })

        let ids = Set(MacGlobalHotKeyAction.allCases.map(\.hotKeyIdentifier))
        #expect(ids.count == MacGlobalHotKeyAction.allCases.count)
        for action in MacGlobalHotKeyAction.allCases {
            #expect(MacGlobalHotKeyAction.from(hotKeyIdentifier: action.hotKeyIdentifier) == action)
        }
    }

    @Test("Every global action maps 1-to-1 to a shared in-app shortcut action")
    func mapsToSharedKeyboardShortcutActions() {
        #expect(MacGlobalHotKeyAction.playPause.keyboardShortcutAction == .playPause)
        #expect(MacGlobalHotKeyAction.nextTrack.keyboardShortcutAction == .nextTrack)
        #expect(MacGlobalHotKeyAction.previousTrack.keyboardShortcutAction == .previousTrack)
        #expect(MacGlobalHotKeyAction.volumeUp.keyboardShortcutAction == .volumeUp)
        #expect(MacGlobalHotKeyAction.volumeDown.keyboardShortcutAction == .volumeDown)
        #expect(MacGlobalHotKeyAction.toggleMute.keyboardShortcutAction == .toggleMute)
        #expect(MacGlobalHotKeyAction.toggleLike.keyboardShortcutAction == .toggleLike)
        #expect(MacGlobalHotKeyAction.showDesktopLyrics.keyboardShortcutAction == .showDesktopLyrics)
        #expect(MacGlobalHotKeyAction.toggleDesktopLyricsLock.keyboardShortcutAction == .toggleDesktopLyricsLock)
        #expect(MacGlobalHotKeyAction.toggleLyricsIsland.keyboardShortcutAction == .toggleLyricsIsland)
        #expect(MacGlobalHotKeyAction.toggleMenuBarLyrics.keyboardShortcutAction == .toggleMenuBarLyrics)
        #expect(MacGlobalHotKeyAction.showMiniPlayer.keyboardShortcutAction == .showMiniPlayer)
        #expect(MacGlobalHotKeyAction.openMainWindow.keyboardShortcutAction == .openMainWindow)
    }

    @Test("Global hotkeys reject bare, Shift-only, Option-only, Option-Shift, and reserved combos")
    func validatesGlobalHotKeys() {
        // Bare keys and Shift-only keys require a primary modifier.
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(keyCode: 49, modifiers: 0, keyEquivalent: " ")
        ) == .modifierRequired)
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(keyCode: 0, modifiers: MacKeyboardShortcut.shiftModifier, keyEquivalent: "a")
        ) == .modifierRequired)

        // Option-only and Option-Shift combos are rejected explicitly with their own error.
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(keyCode: 35, modifiers: MacKeyboardShortcut.optionModifier, keyEquivalent: "p")
        ) == .optionOnlyNotAllowed)
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(
                keyCode: 35,
                modifiers: MacKeyboardShortcut.optionModifier | MacKeyboardShortcut.shiftModifier,
                keyEquivalent: "p"
            )
        ) == .optionOnlyNotAllowed)

        // System-wide reserved shortcuts must be rejected.
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(keyCode: 49, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: " ")
        ) == .reserved)
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(keyCode: 48, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "\t")
        ) == .reserved)
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(
                keyCode: 21,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
                keyEquivalent: "4"
            )
        ) == .reserved)
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(keyCode: 53, modifiers: MacKeyboardShortcut.optionModifier)
        ) == .reserved)

        // Command, Control, and Control+Option combinations are accepted.
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(keyCode: 35, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "p")
        ) == .accepted)
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(keyCode: 35, modifiers: MacKeyboardShortcut.controlModifier, keyEquivalent: "p")
        ) == .accepted)
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(
                keyCode: 35,
                modifiers: MacKeyboardShortcut.controlModifier | MacKeyboardShortcut.optionModifier,
                keyEquivalent: "p"
            )
        ) == .accepted)
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(
                keyCode: 35,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.optionModifier,
                keyEquivalent: "p"
            )
        ) == .accepted)
    }

    @Test("Carbon modifier mask translation matches HIToolbox constants")
    func carbonModifiersMask() {
        let all = MacKeyboardShortcut.commandModifier
            | MacKeyboardShortcut.shiftModifier
            | MacKeyboardShortcut.optionModifier
            | MacKeyboardShortcut.controlModifier
        let expected = MacGlobalHotKeyPolicy.carbonCmdKey
            | MacGlobalHotKeyPolicy.carbonShiftKey
            | MacGlobalHotKeyPolicy.carbonOptionKey
            | MacGlobalHotKeyPolicy.carbonControlKey
        #expect(MacGlobalHotKeyPolicy.carbonModifiers(from: all) == expected)
        #expect(MacGlobalHotKeyPolicy.carbonModifiers(from: 0) == 0)
    }

    @Test("Configuration storage round trip preserves bindings and filters unsupported Option-only entries")
    func storageRoundTrip() throws {
        let custom = MacKeyboardShortcut(
            keyCode: 35,
            modifiers: MacKeyboardShortcut.controlModifier | MacKeyboardShortcut.optionModifier,
            keyEquivalent: "p"
        )
        let optionOnly = MacKeyboardShortcut(
            keyCode: 45,
            modifiers: MacKeyboardShortcut.optionModifier,
            keyEquivalent: "n"
        )
        var config = MacGlobalHotKeyPolicy.defaultConfiguration
        config.isEnabled = true
        config.bindings = MacGlobalHotKeyPolicy.assigning(custom, to: .playPause, in: config.bindings)
        config.bindings[.nextTrack] = optionOnly

        let data = try #require(MacGlobalHotKeyPolicy.encode(config))
        let restored = MacGlobalHotKeyPolicy.decode(data)
        #expect(restored.isEnabled)
        #expect(restored.bindings[.playPause] == custom)
        #expect(restored.bindings[.nextTrack] == nil)
        #expect(restored.bindings.count == 1)
    }

    @Test("Assigning a duplicate global shortcut clears the conflicting global action")
    func conflictResolution() {
        let shortcut = MacKeyboardShortcut(
            keyCode: 45,
            modifiers: MacKeyboardShortcut.controlModifier | MacKeyboardShortcut.optionModifier,
            keyEquivalent: "n"
        )
        let initial: [MacGlobalHotKeyAction: MacKeyboardShortcut] = [.nextTrack: shortcut]
        let updated = MacGlobalHotKeyPolicy.assigning(shortcut, to: .playPause, in: initial)
        #expect(updated[.playPause] == shortcut)
        #expect(updated[.nextTrack] == nil)
    }

    @Test("Global bindings equal to an in-app shortcut are flagged")
    func flagsInAppShortcutConflicts() {
        let inAppDefaults = MacKeyboardShortcutPolicy.defaults
        let matchingNext = MacKeyboardShortcutAction.nextTrack.defaultShortcut
        let nonMatching = MacKeyboardShortcut(
            keyCode: 35,
            modifiers: MacKeyboardShortcut.controlModifier | MacKeyboardShortcut.optionModifier,
            keyEquivalent: "p"
        )
        let globalBindings: [MacGlobalHotKeyAction: MacKeyboardShortcut] = [
            .playPause: matchingNext,
            .nextTrack: nonMatching,
        ]

        #expect(MacGlobalHotKeyPolicy.matchingInAppAction(for: matchingNext, in: inAppDefaults) == .nextTrack)
        #expect(MacGlobalHotKeyPolicy.matchingInAppAction(for: nonMatching, in: inAppDefaults) == nil)
        #expect(MacGlobalHotKeyPolicy.inAppConflicts(for: globalBindings, inAppShortcuts: inAppDefaults) == [
            .playPause: .nextTrack,
        ])
    }

    @Test("Shifted number-row symbols cannot bypass reserved screenshot shortcuts ⇧⌘3/4/5")
    func shiftedSymbolsCannotBypassReservedScreenshotHotKeys() throws {
        let cmdShift = MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier
        let shiftedReserved: [(UInt16, String)] = [
            (20, "#"), (21, "$"), (23, "%"),
            (20, "§"), (20, "£"), (21, "€"),
        ]
        for (keyCode, symbol) in shiftedReserved {
            #expect(MacGlobalHotKeyPolicy.validate(
                MacKeyboardShortcut(keyCode: keyCode, modifiers: cmdShift, keyEquivalent: symbol)
            ) == .reserved)
        }

        // Legacy persisted ⇧⌘# (from before unshifted normalization) is rejected on decode.
        let legacyData = Data("""
        {"version":1,"enabled":true,"bindings":[
          {"action":"playPause","shortcut":{"keyCode":20,"modifiers":\(cmdShift),"keyEquivalent":"#"}}
        ]}
        """.utf8)
        let decoded = MacGlobalHotKeyPolicy.decode(legacyData)
        #expect(decoded.bindings[.playPause] == nil)

        // Non-reserved shifted number keys (e.g. ⇧⌘1) remain accepted.
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(keyCode: 18, modifiers: cmdShift, keyEquivalent: "1")
        ) == .accepted)
    }
}
