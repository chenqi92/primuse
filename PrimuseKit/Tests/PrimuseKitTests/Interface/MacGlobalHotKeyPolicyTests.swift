import Foundation
import Testing
@testable import PrimuseKit

@Suite("Mac global hotkeys")
struct MacGlobalHotKeyPolicyTests {
    @Test("Global hotkeys default to disabled with unique valid bindings")
    func defaultsAreDisabledAndValid() {
        let config = MacGlobalHotKeyPolicy.defaultConfiguration
        #expect(!config.isEnabled)
        #expect(!config.bindings.isEmpty)
        #expect(Set(config.bindings.values).count == config.bindings.count)
        #expect(config.bindings.values.allSatisfy { MacGlobalHotKeyPolicy.validate($0) == .accepted })

        let ids = Set(MacGlobalHotKeyAction.allCases.map(\.hotKeyIdentifier))
        #expect(ids.count == MacGlobalHotKeyAction.allCases.count)
        for action in MacGlobalHotKeyAction.allCases {
            #expect(MacGlobalHotKeyAction.from(hotKeyIdentifier: action.hotKeyIdentifier) == action)
        }
    }

    @Test("Global hotkeys require Command, Option, or Control and reject system combos")
    func validatesGlobalHotKeys() {
        // Bare Space and Shift-only letters must be rejected globally.
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(keyCode: 49, modifiers: 0, keyEquivalent: " ")
        ) == .modifierRequired)
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(keyCode: 0, modifiers: MacKeyboardShortcut.shiftModifier, keyEquivalent: "a")
        ) == .modifierRequired)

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

        // Control+Option+P is accepted.
        #expect(MacGlobalHotKeyPolicy.validate(
            MacKeyboardShortcut(
                keyCode: 35,
                modifiers: MacKeyboardShortcut.controlModifier | MacKeyboardShortcut.optionModifier,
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

    @Test("Configuration storage round trip keeps enabled state, custom bindings, and cleared entries")
    func storageRoundTrip() throws {
        let custom = MacKeyboardShortcut(
            keyCode: 35,
            modifiers: MacKeyboardShortcut.controlModifier | MacKeyboardShortcut.optionModifier,
            keyEquivalent: "p"
        )
        var config = MacGlobalHotKeyPolicy.defaultConfiguration
        config.isEnabled = true
        config.bindings = MacGlobalHotKeyPolicy.assigning(custom, to: .playPause, in: config.bindings)
        config.bindings.removeValue(forKey: .nextTrack)

        let data = try #require(MacGlobalHotKeyPolicy.encode(config))
        let restored = MacGlobalHotKeyPolicy.decode(data)
        #expect(restored.isEnabled)
        #expect(restored.bindings[.playPause] == custom)
        #expect(restored.bindings[.nextTrack] == nil)
    }

    @Test("Assigning a duplicate global shortcut clears the conflicting action")
    func conflictResolution() {
        let existing = MacGlobalHotKeyAction.nextTrack.defaultShortcut!
        let updated = MacGlobalHotKeyPolicy.assigning(
            existing,
            to: .playPause,
            in: MacGlobalHotKeyPolicy.defaultBindings
        )
        #expect(updated[.playPause] == existing)
        #expect(updated[.nextTrack] == nil)
    }
}
