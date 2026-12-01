import Foundation
import Testing
@testable import PrimuseKit

@Suite("Mac keyboard shortcuts")
struct MacKeyboardShortcutPolicyTests {
    @Test("Defaults provide one unique shortcut per action")
    func defaultsAreUnique() {
        let shortcuts = MacKeyboardShortcutPolicy.defaults
        #expect(shortcuts.count == MacKeyboardShortcutAction.allCases.count)
        #expect(Set(shortcuts.values).count == shortcuts.count)
        #expect(shortcuts.values.allSatisfy { MacKeyboardShortcutPolicy.validate($0) == .accepted })
        #expect(MacKeyboardShortcutPolicy.shortcutsMatch(
            shortcuts[.playPause]!,
            MacKeyboardShortcut(keyCode: 49, keyEquivalent: " ")
        ))
    }

    @Test("Bare typing keys require a modifier")
    func protectsTypingKeys() {
        #expect(MacKeyboardShortcutPolicy.validate(
            MacKeyboardShortcut(keyCode: 0)
        ) == .modifierRequired)
        #expect(MacKeyboardShortcutPolicy.validate(
            MacKeyboardShortcut(keyCode: 49)
        ) == .accepted)
        #expect(MacKeyboardShortcutPolicy.validate(
            MacKeyboardShortcut(keyCode: 2, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "d")
        ) == .accepted)
    }

    @Test("Reserved, Edit, fixed app menu, and modifier-only keys are rejected")
    func rejectsReservedKeys() {
        #expect(MacKeyboardShortcutPolicy.validate(
            MacKeyboardShortcut(keyCode: 53)
        ) == .reserved)
        #expect(MacKeyboardShortcutPolicy.validate(
            MacKeyboardShortcut(keyCode: 55)
        ) == .reserved)
        #expect(MacKeyboardShortcutPolicy.validate(
            MacKeyboardShortcut(keyCode: 12, modifiers: MacKeyboardShortcut.commandModifier)
        ) == .reserved)

        let reservedCommands: [(UInt16, String)] = [
            (0, "a"), (8, "c"), (9, "v"), (7, "x"), (6, "z"), (15, "r"), (1, "s"),
        ]
        for (keyCode, key) in reservedCommands {
            #expect(MacKeyboardShortcutPolicy.validate(
                MacKeyboardShortcut(
                    keyCode: keyCode,
                    modifiers: MacKeyboardShortcut.commandModifier,
                    keyEquivalent: key
                )
            ) == .reserved)
        }
    }

    @Test("Assigning a duplicate removes the old binding")
    func assignmentResolvesConflict() {
        let target = MacKeyboardShortcut(keyCode: 49)
        let updated = MacKeyboardShortcutPolicy.assigning(
            target,
            to: .nextTrack,
            in: MacKeyboardShortcutPolicy.defaults
        )
        #expect(updated[.nextTrack] == target)
        #expect(updated[.playPause] == nil)
    }

    @Test("Semantic keys match across Latin layouts and fall back to keyCode on non-Latin layouts")
    func semanticKeyMatching() {
        let defaultMiniPlayer = MacKeyboardShortcutAction.showMiniPlayer.defaultShortcut
        let alternatePhysicalM = MacKeyboardShortcut(
            keyCode: 41,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
            keyEquivalent: "M"
        )
        #expect(MacKeyboardShortcutPolicy.shortcutsMatch(defaultMiniPlayer, alternatePhysicalM))

        let cyrillicSamePhysicalM = MacKeyboardShortcut(
            keyCode: 46,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
            keyEquivalent: "ь"
        )
        #expect(MacKeyboardShortcutPolicy.shortcutsMatch(defaultMiniPlayer, cyrillicSamePhysicalM))

        let wrongLatinOnSamePhysicalKey = MacKeyboardShortcut(
            keyCode: 46,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
            keyEquivalent: "a"
        )
        #expect(!MacKeyboardShortcutPolicy.shortcutsMatch(defaultMiniPlayer, wrongLatinOnSamePhysicalKey))
    }

    @Test("Storage round trip keeps custom values and cleared actions")
    func storageRoundTrip() throws {
        var shortcuts = MacKeyboardShortcutPolicy.defaults
        shortcuts[.playPause] = MacKeyboardShortcut(
            keyCode: 35,
            modifiers: MacKeyboardShortcut.commandModifier
        )
        let data = try #require(MacKeyboardShortcutPolicy.encode(shortcuts))
        #expect(MacKeyboardShortcutPolicy.decode(data) == shortcuts)

        shortcuts.removeValue(forKey: .playPause)
        let cleared = try #require(MacKeyboardShortcutPolicy.encode(shortcuts))
        #expect(MacKeyboardShortcutPolicy.decode(cleared)[.playPause] == nil)
    }

    @Test("Development dictionary storage migrates without losing defaults")
    func migratesLegacyStorage() throws {
        let custom = MacKeyboardShortcut(
            keyCode: 35,
            modifiers: MacKeyboardShortcut.commandModifier,
            keyEquivalent: "p"
        )
        let data = try JSONEncoder().encode(["playPause": custom])
        let decoded = MacKeyboardShortcutPolicy.decode(data)
        #expect(decoded[.playPause] == custom)
        #expect(decoded[.nextTrack] == MacKeyboardShortcutAction.nextTrack.defaultShortcut)
    }

    @Test("New menu shortcuts fill missing bindings without replacing custom shortcuts")
    func addsMenuBindingsToExistingStorage() throws {
        let custom = MacKeyboardShortcutAction.toggleLyricsIsland.defaultShortcut
        let data = Data("""
        {"version":1,"bindings":[
          {"action":"playPause","shortcut":{"keyCode":\(custom.keyCode),"modifiers":\(custom.modifiers),"keyEquivalent":"l"}},
          {"action":"showDesktopLyrics","shortcut":null}
        ]}
        """.utf8)
        let restored = MacKeyboardShortcutPolicy.decode(data)
        #expect(restored[.playPause] == custom)
        #expect(restored[.showDesktopLyrics] == nil)
        #expect(restored[.toggleLyricsIsland] == nil)
        #expect(restored[.toggleMenuBarLyrics] == MacKeyboardShortcutAction.toggleMenuBarLyrics.defaultShortcut)
        #expect(restored[.toggleFullScreenPlayer] == MacKeyboardShortcutAction.toggleFullScreenPlayer.defaultShortcut)
        #expect(restored[.openMainWindow] == MacKeyboardShortcutAction.openMainWindow.defaultShortcut)
    }

    @Test("Text editing, recording, and unrelated windows bypass dispatch")
    func eventDispatchGate() {
        #expect(MacKeyboardShortcutPolicy.shouldHandleEvent(
            isEditingText: false,
            isEligibleWindow: true,
            isRecordingShortcut: false
        ))
        #expect(!MacKeyboardShortcutPolicy.shouldHandleEvent(
            isEditingText: true,
            isEligibleWindow: true,
            isRecordingShortcut: false
        ))
        #expect(!MacKeyboardShortcutPolicy.shouldHandleEvent(
            isEditingText: false,
            isEligibleWindow: true,
            isRecordingShortcut: true
        ))
        #expect(!MacKeyboardShortcutPolicy.shouldHandleEvent(
            isEditingText: false,
            isEligibleWindow: false,
            isRecordingShortcut: false
        ))
    }

    @Test("Key repeat is consumed once, except for continuous volume and seek changes")
    func repeatBehavior() {
        #expect(!MacKeyboardShortcutPolicy.shouldPerform(action: .playPause, isRepeat: true))
        #expect(!MacKeyboardShortcutPolicy.shouldPerform(action: .nextTrack, isRepeat: true))
        #expect(MacKeyboardShortcutPolicy.shouldPerform(action: .volumeUp, isRepeat: true))
        #expect(MacKeyboardShortcutPolicy.shouldPerform(action: .volumeDown, isRepeat: true))
        #expect(MacKeyboardShortcutPolicy.shouldPerform(action: .seekForward, isRepeat: true))
        #expect(MacKeyboardShortcutPolicy.shouldPerform(action: .seekBackward, isRepeat: true))
        #expect(MacKeyboardShortcutPolicy.shouldPerform(action: .playPause, isRepeat: false))
    }

    @Test("Sidebar Cmd+1..6 quick jump resolves destinations and yields to custom bindings")
    func sidebarQuickJumpPolicy() {
        var shortcuts = MacKeyboardShortcutPolicy.defaults
        let cmd1 = MacKeyboardShortcut(keyCode: 18, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "1")
        let cmd6 = MacKeyboardShortcut(keyCode: 22, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "6")
        let cmd7 = MacKeyboardShortcut(keyCode: 26, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "7")
        let opt1 = MacKeyboardShortcut(keyCode: 18, modifiers: MacKeyboardShortcut.optionModifier, keyEquivalent: "1")

        #expect(MacSidebarShortcutPolicy.destinationIndex(for: cmd1, customShortcuts: shortcuts) == 0)
        #expect(MacSidebarShortcutPolicy.destinationIndex(for: cmd6, customShortcuts: shortcuts) == 5)
        #expect(MacSidebarShortcutPolicy.destinationIndex(for: cmd7, customShortcuts: shortcuts) == nil)
        #expect(MacSidebarShortcutPolicy.destinationIndex(for: opt1, customShortcuts: shortcuts) == nil)

        shortcuts = MacKeyboardShortcutPolicy.assigning(cmd1, to: .toggleLike, in: shortcuts)
        #expect(MacSidebarShortcutPolicy.destinationIndex(for: cmd1, customShortcuts: shortcuts) == nil)
    }

    @Test("Lyrics editor policy maps timing, playback, and save keys safely")
    func lyricsEditorShortcutPolicy() {
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 1, modifiers: MacKeyboardShortcut.commandModifier, characters: "s",
            isTimingMode: false, isEditingText: true
        ) == .save)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 49, modifiers: 0, characters: " ",
            isTimingMode: false, isEditingText: true
        ) == nil)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 49, modifiers: 0, characters: " ",
            isTimingMode: false, isEditingText: false
        ) == .togglePlayPause)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 36, modifiers: 0, characters: "\r",
            isTimingMode: true, isEditingText: false
        ) == .stampCurrentUnit)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 17, modifiers: 0, characters: "t",
            isTimingMode: true, isEditingText: false
        ) == .stampCurrentUnit)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 17, modifiers: 0, characters: "t",
            isTimingMode: false, isEditingText: false
        ) == nil)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 123, modifiers: MacKeyboardShortcut.optionModifier, characters: "\u{F702}",
            isTimingMode: false, isEditingText: false
        ) == .seekBackward)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 124, modifiers: MacKeyboardShortcut.optionModifier, characters: "\u{F703}",
            isTimingMode: true, isEditingText: false
        ) == .seekForward)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 123, modifiers: 0, characters: "\u{F702}",
            isTimingMode: true, isEditingText: false
        ) == .previousUnit)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 124, modifiers: 0, characters: "\u{F703}",
            isTimingMode: true, isEditingText: false
        ) == .nextUnit)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 33, modifiers: 0, characters: "[",
            isTimingMode: true, isEditingText: false
        ) == .nudgeEarlier)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 30, modifiers: 0, characters: "]",
            isTimingMode: true, isEditingText: false
        ) == .nudgeLater)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 126, modifiers: MacKeyboardShortcut.optionModifier, characters: "\u{F700}",
            isTimingMode: true, isEditingText: false
        ) == .nudgeEarlier)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 125, modifiers: MacKeyboardShortcut.optionModifier, characters: "\u{F701}",
            isTimingMode: true, isEditingText: false
        ) == .nudgeLater)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 6, modifiers: MacKeyboardShortcut.commandModifier, characters: "z",
            isTimingMode: true, isEditingText: false
        ) == .undoTiming)
        #expect(MacLyricsEditorShortcutPolicy.action(
            keyCode: 6,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
            characters: "z",
            isTimingMode: true,
            isEditingText: false
        ) == .redoTiming)
    }

    @Test("Title-bar search ignores whitespace and releases focus outside Search")
    func titleBarSearchRouting() {
        #expect(!MacTitleBarSearchPolicy.shouldActivateSearch(for: " ", isOnSearch: false))
        #expect(!MacTitleBarSearchPolicy.shouldActivateSearch(for: "\n\t", isOnSearch: false))
        #expect(MacTitleBarSearchPolicy.shouldActivateSearch(for: " song ", isOnSearch: false))
        #expect(!MacTitleBarSearchPolicy.shouldActivateSearch(for: "song", isOnSearch: true))
        #expect(MacTitleBarSearchPolicy.shouldRevealSearchResults(for: " song ", isOnSearch: true))
        #expect(!MacTitleBarSearchPolicy.shouldRevealSearchResults(for: "song", isOnSearch: false))
        #expect(!MacTitleBarSearchPolicy.shouldRevealSearchResults(for: " \n", isOnSearch: true))
        #expect(MacTitleBarSearchPolicy.shouldReleaseFocus(isOnSearch: false))
        #expect(!MacTitleBarSearchPolicy.shouldReleaseFocus(isOnSearch: true))
        #expect(MacTitleBarSearchPolicy.queryAfterReleasingFocus("  \n") == "")
        #expect(MacTitleBarSearchPolicy.queryAfterReleasingFocus(" song ") == " song ")
    }
}
