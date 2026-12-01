#if os(macOS)
import AppKit
import Foundation
import Observation
import PrimuseKit
import SwiftUI

@MainActor
@Observable
final class MacKeyboardShortcutStore {
    var shortcuts: [MacKeyboardShortcutAction: MacKeyboardShortcut]
    var recordingAction: MacKeyboardShortcutAction?
    var isEditingText: Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let syncsWithCloud: Bool
    @ObservationIgnored private var lastNonZeroVolume: Float
    @ObservationIgnored nonisolated(unsafe) private var editingObservers: [NSObjectProtocol]

    init(
        defaults: UserDefaults = .standard,
        syncsWithCloud: Bool = true,
        observesTextEditing: Bool = true
    ) {
        self.defaults = defaults
        self.syncsWithCloud = syncsWithCloud
        self.shortcuts = MacKeyboardShortcutPolicy.decode(
            defaults.data(forKey: MacKeyboardShortcutPolicy.storageKey)
        )
        self.recordingAction = nil
        self.isEditingText = false
        self.lastNonZeroVolume = 0.5
        self.editingObservers = []

        if syncsWithCloud {
            CloudKVSSync.shared.register(key: MacKeyboardShortcutPolicy.storageKey) { [weak self] in
                self?.reloadFromDefaults()
            }
        }
        if observesTextEditing {
            installEditingObservers()
        }
    }

    deinit {
        for observer in editingObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

extension MacKeyboardShortcutStore {
    static let shared = MacKeyboardShortcutStore()

    var suspendsMenuKeyEquivalents: Bool {
        recordingAction != nil || isEditingText
    }

    func shortcut(for action: MacKeyboardShortcutAction) -> MacKeyboardShortcut? {
        shortcuts[action]
    }

    func menuKeyboardShortcut(for action: MacKeyboardShortcutAction) -> KeyboardShortcut? {
        guard !suspendsMenuKeyEquivalents else { return nil }
        return shortcuts[action]?.swiftUIMenuShortcut
    }

    func conflictingAction(
        for shortcut: MacKeyboardShortcut,
        excluding action: MacKeyboardShortcutAction
    ) -> MacKeyboardShortcutAction? {
        MacKeyboardShortcutPolicy.conflictingAction(
            for: shortcut,
            excluding: action,
            in: shortcuts
        )
    }

    func assign(_ shortcut: MacKeyboardShortcut, to action: MacKeyboardShortcutAction) {
        shortcuts = MacKeyboardShortcutPolicy.assigning(shortcut, to: action, in: shortcuts)
        persist()
    }

    func remove(_ action: MacKeyboardShortcutAction) {
        shortcuts.removeValue(forKey: action)
        persist()
    }

    func restoreDefaults() {
        shortcuts = MacKeyboardShortcutPolicy.defaults
        recordingAction = nil
        persist()
    }

    func reloadFromDefaults() {
        let decoded = MacKeyboardShortcutPolicy.decode(
            defaults.data(forKey: MacKeyboardShortcutPolicy.storageKey)
        )
        if shortcuts != decoded {
            shortcuts = decoded
        }
    }

    func toggleMute(on player: AudioPlayerService) {
        let current = player.audioEngine.userVolume
        if current > 0.0001 {
            lastNonZeroVolume = current
            player.setPlaybackVolume(0)
        } else {
            let restored = lastNonZeroVolume > 0.0001 ? lastNonZeroVolume : 0.5
            player.setPlaybackVolume(restored)
        }
    }

    func refreshEditingState() {
        let editing = Self.isEditingText(in: NSApp?.keyWindow)
        if isEditingText != editing {
            isEditingText = editing
        }
    }

    static func isEditingText(in window: NSWindow?) -> Bool {
        if let textView = window?.firstResponder as? NSTextView {
            return textView.isEditable
        }
        if let textField = window?.firstResponder as? NSTextField {
            return textField.isEditable
        }
        return false
    }

    private func persist() {
        defaults.set(
            MacKeyboardShortcutPolicy.encode(shortcuts),
            forKey: MacKeyboardShortcutPolicy.storageKey
        )
        if syncsWithCloud {
            CloudKVSSync.shared.markChanged(key: MacKeyboardShortcutPolicy.storageKey)
        }
    }

    private func installEditingObservers() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSText.didBeginEditingNotification,
            NSText.didEndEditingNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSApplication.didBecomeActiveNotification,
        ]
        editingObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshEditingState()
                }
            }
        }
        refreshEditingState()
    }
}

extension MacKeyboardShortcutAction {
    var localizedTitle: String {
        switch self {
        case .playPause: return String(localized: "play_pause")
        case .nextTrack: return String(localized: "next_song")
        case .previousTrack: return String(localized: "previous_song")
        case .seekForward: return String(localized: "keyboard_shortcut_seek_forward")
        case .seekBackward: return String(localized: "keyboard_shortcut_seek_backward")
        case .shuffle: return String(localized: "shuffle")
        case .repeatMode: return String(localized: "repeat")
        case .volumeUp: return String(localized: "volume_up")
        case .volumeDown: return String(localized: "volume_down")
        case .toggleMute: return String(localized: "keyboard_shortcut_toggle_mute")
        case .toggleLike: return String(localized: "keyboard_shortcut_toggle_like")
        case .focusSearch: return String(localized: "search_title")
        case .showMiniPlayer: return String(localized: "mini_player")
        case .showDesktopLyrics: return String(localized: "show_desktop_lyrics")
        case .toggleDesktopLyricsLock: return String(localized: "toggle_desktop_lyrics_lock")
        case .toggleLyricsIsland: return String(localized: "desktop_lyrics_island")
        case .toggleMenuBarLyrics: return String(localized: "menu_bar_lyrics")
        case .toggleFullScreenPlayer: return String(localized: "full_screen_player")
        case .openMainWindow: return String(localized: "open_main_window")
        case .toggleQueuePanel: return String(localized: "keyboard_shortcut_toggle_queue")
        case .toggleNowPlaying: return String(localized: "keyboard_shortcut_toggle_now_playing")
        case .openEqualizer: return String(localized: "equalizer")
        case .locateCurrentSong: return String(localized: "show_in_library")
        case .editCurrentSongTags: return String(localized: "keyboard_shortcut_edit_tags")
        case .navigateBack: return String(localized: "keyboard_shortcut_navigate_back")
        case .navigateForward: return String(localized: "keyboard_shortcut_navigate_forward")
        }
    }
}

extension MacKeyboardShortcut {
    @MainActor
    static func appKitShortcut(from event: NSEvent) -> MacKeyboardShortcut {
        var modifiers = 0
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) { modifiers |= commandModifier }
        if flags.contains(.option) { modifiers |= optionModifier }
        if flags.contains(.control) { modifiers |= controlModifier }
        if flags.contains(.shift) { modifiers |= shiftModifier }
        return MacKeyboardShortcut(
            keyCode: event.keyCode,
            modifiers: modifiers,
            keyEquivalent: event.charactersIgnoringModifiers
        )
    }

    var displayString: String {
        var result = ""
        if modifiers & Self.controlModifier != 0 { result += "⌃" }
        if modifiers & Self.optionModifier != 0 { result += "⌥" }
        if modifiers & Self.shiftModifier != 0 { result += "⇧" }
        if modifiers & Self.commandModifier != 0 { result += "⌘" }
        return result + Self.semanticKeyName(keyEquivalent, fallbackKeyCode: keyCode)
    }

    /// SwiftUI menu-bar shortcut representation. Bare keys (such as Space or F-keys) return nil
    /// so `NSMenu` never hijacks typing; they are handled by the app-level key monitor instead.
    var swiftUIMenuShortcut: KeyboardShortcut? {
        guard hasShortcutModifier, let equivalent = swiftUIKeyEquivalent else { return nil }
        return KeyboardShortcut(equivalent, modifiers: swiftUIEventModifiers)
    }

    var swiftUIEventModifiers: SwiftUI.EventModifiers {
        var result: SwiftUI.EventModifiers = []
        if modifiers & Self.commandModifier != 0 { result.insert(.command) }
        if modifiers & Self.optionModifier != 0 { result.insert(.option) }
        if modifiers & Self.controlModifier != 0 { result.insert(.control) }
        if modifiers & Self.shiftModifier != 0 { result.insert(.shift) }
        return result
    }

    var swiftUIKeyEquivalent: KeyEquivalent? {
        if let keyEquivalent, !keyEquivalent.isEmpty {
            switch keyEquivalent {
            case " ": return .space
            case "\t": return .tab
            case "\r": return .return
            case "\u{7F}": return .delete
            case "\u{F700}": return .upArrow
            case "\u{F701}": return .downArrow
            case "\u{F702}": return .leftArrow
            case "\u{F703}": return .rightArrow
            case "\u{F728}": return .deleteForward
            case "\u{F729}": return .home
            case "\u{F72B}": return .end
            case "\u{F72C}": return .pageUp
            case "\u{F72D}": return .pageDown
            default:
                if keyEquivalent.count == 1, let first = keyEquivalent.first, first.isASCII {
                    return KeyEquivalent(first)
                }
            }
        }
        return Self.fallbackSwiftUIKeyEquivalent(for: keyCode)
    }

    private static func fallbackSwiftUIKeyEquivalent(for keyCode: UInt16) -> KeyEquivalent? {
        switch keyCode {
        case 49: return .space
        case 48: return .tab
        case 36, 76: return .return
        case 51: return .delete
        case 117: return .deleteForward
        case 126: return .upArrow
        case 125: return .downArrow
        case 123: return .leftArrow
        case 124: return .rightArrow
        default:
            let name = keyName(for: keyCode)
            guard name.count == 1, let character = name.lowercased().first, character.isASCII else {
                return nil
            }
            return KeyEquivalent(character)
        }
    }

    private static func semanticKeyName(_ key: String?, fallbackKeyCode: UInt16) -> String {
        let names: [String: String] = [
            " ": "Space", "\t": "⇥", "\r": "↩", "\u{7F}": "⌫",
            "\u{F700}": "↑", "\u{F701}": "↓", "\u{F702}": "←", "\u{F703}": "→",
            "\u{F704}": "F1", "\u{F705}": "F2", "\u{F706}": "F3", "\u{F707}": "F4",
            "\u{F708}": "F5", "\u{F709}": "F6", "\u{F70A}": "F7", "\u{F70B}": "F8",
            "\u{F70C}": "F9", "\u{F70D}": "F10", "\u{F70E}": "F11", "\u{F70F}": "F12",
            "\u{F710}": "F13", "\u{F711}": "F14", "\u{F712}": "F15", "\u{F713}": "F16",
            "\u{F714}": "F17", "\u{F715}": "F18", "\u{F716}": "F19", "\u{F717}": "F20",
        ]
        if let key, let name = names[key] { return name }
        if let key, key.count == 1 { return key.uppercased() }
        return keyName(for: fallbackKeyCode)
    }

    private static func keyName(for keyCode: UInt16) -> String {
        let names: [UInt16: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
            8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
            16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
            23: "5", 24: "=", 25: "9", 26: "7", 27: "−", 28: "8", 29: "0",
            30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 36: "↩",
            37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",",
            44: "/", 45: "N", 46: "M", 47: ".", 48: "⇥", 49: "Space",
            50: "`", 51: "⌫", 52: "⌤", 53: "⎋", 65: ".", 67: "*", 69: "+",
            71: "Clear", 75: "/", 76: "⌅", 78: "−", 81: "=", 82: "0", 83: "1",
            84: "2", 85: "3", 86: "4", 87: "5", 88: "6", 89: "7", 91: "8",
            92: "9", 96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8",
            101: "F9", 103: "F11", 105: "F13", 106: "F16", 107: "F14",
            109: "F10", 111: "F12", 113: "F15", 114: "Help", 115: "↖",
            116: "⇞", 117: "⌦", 118: "F4", 119: "↘", 120: "F2", 121: "⇟",
            122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑",
            64: "F17", 79: "F18", 80: "F19", 90: "F20",
        ]
        return names[keyCode] ?? "Key \(keyCode)"
    }
}

struct MacPlaybackCommands: Commands {
    @State private var shortcutStore = MacKeyboardShortcutStore.shared

    var body: some Commands {
        CommandMenu("playback_menu") {
            Button("play_pause") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.playPause)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .playPause))

            Button("next_song") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.nextTrack)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .nextTrack))

            Button("previous_song") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.previousTrack)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .previousTrack))

            Button("keyboard_shortcut_seek_forward") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.seekForward)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .seekForward))

            Button("keyboard_shortcut_seek_backward") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.seekBackward)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .seekBackward))

            Divider()

            Button("shuffle") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.shuffle)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .shuffle))

            Button("repeat") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.repeatMode)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .repeatMode))

            Button("keyboard_shortcut_toggle_like") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.toggleLike)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleLike))

            Divider()

            Button("volume_up") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.volumeUp)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .volumeUp))

            Button("volume_down") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.volumeDown)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .volumeDown))

            Button("keyboard_shortcut_toggle_mute") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.toggleMute)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleMute))

            Divider()

            Button("equalizer") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.openEqualizer)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .openEqualizer))

            Button("show_in_library") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.locateCurrentSong)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .locateCurrentSong))

            Button("keyboard_shortcut_edit_tags") {
                PrimuseAppDelegate.shared?.performKeyboardShortcut(.editCurrentSongTags)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .editCurrentSongTags))
        }
    }
}

extension Notification.Name {
    static let primuseToggleQueuePanel = Notification.Name("primuse.mac.toggleQueuePanel")
    static let primuseToggleNowPlaying = Notification.Name("primuse.mac.toggleNowPlaying")
    static let primuseLocateCurrentSong = Notification.Name("primuse.mac.locateCurrentSong")
    static let primuseEditCurrentSongTags = Notification.Name("primuse.mac.editCurrentSongTags")
    static let primuseNavigateBack = Notification.Name("primuse.mac.navigateBack")
    static let primuseNavigateForward = Notification.Name("primuse.mac.navigateForward")
    static let primuseSelectSidebarIndex = Notification.Name("primuse.mac.selectSidebarIndex")
}
#endif
