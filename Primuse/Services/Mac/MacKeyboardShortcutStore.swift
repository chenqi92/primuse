#if os(macOS)
import AppKit
import Carbon.HIToolbox
import Foundation
import Observation
import PrimuseKit
import SwiftUI

@MainActor
@Observable
final class MacKeyboardShortcutStore {
    var shortcuts: [MacKeyboardShortcutAction: MacKeyboardShortcut]
    var recordingAction: MacKeyboardShortcutAction? {
        didSet {
            if (oldValue != nil) != (recordingAction != nil) {
                onRecordingStateChanged?(recordingAction != nil)
            }
        }
    }
    var isEditingText: Bool
    var isEligibleWindow: Bool
    var allowsAppLevelWindowShortcuts: Bool
    @ObservationIgnored var onRecordingStateChanged: (@MainActor (Bool) -> Void)?
    /// 全局快捷键(`MacGlobalHotKeyController`)那边是不是正在录制;见 `isRecordingShortcut`。
    @ObservationIgnored private let isRecordingGlobalHotKey: @MainActor () -> Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let acceptsWindow: @MainActor (NSWindow?) -> Bool
    @ObservationIgnored private let acceptsAppLevelWindow: @MainActor (NSWindow?) -> Bool
    @ObservationIgnored private var lastNonZeroVolume: Float
    @ObservationIgnored private weak var observedKeyWindow: NSWindow?
    @ObservationIgnored nonisolated(unsafe) private var keyWindowObservation: NSKeyValueObservation?
    @ObservationIgnored nonisolated(unsafe) private var firstResponderObservation: NSKeyValueObservation?
    @ObservationIgnored nonisolated(unsafe) private var windowObservers: [NSObjectProtocol]

    init(
        defaults: UserDefaults = .standard,
        observesWindowContext: Bool = true,
        acceptsWindow: @escaping @MainActor (NSWindow?) -> Bool = PrimuseAppDelegate.acceptsKeyboardShortcut(in:),
        acceptsAppLevelWindow: @escaping @MainActor (NSWindow?) -> Bool = PrimuseAppDelegate.acceptsAppLevelWindowShortcut(in:),
        onRecordingStateChanged: (@MainActor (Bool) -> Void)? = nil,
        isRecordingGlobalHotKey: @escaping @MainActor () -> Bool = { false }
    ) {
        self.defaults = defaults
        self.acceptsWindow = acceptsWindow
        self.acceptsAppLevelWindow = acceptsAppLevelWindow
        self.onRecordingStateChanged = onRecordingStateChanged
        self.isRecordingGlobalHotKey = isRecordingGlobalHotKey
        self.shortcuts = MacKeyboardShortcutPolicy.decode(
            defaults.data(forKey: MacKeyboardShortcutPolicy.storageKey)
        )
        self.recordingAction = nil
        self.isEditingText = false
        self.isEligibleWindow = true
        self.allowsAppLevelWindowShortcuts = false
        self.lastNonZeroVolume = 0.5
        self.observedKeyWindow = nil
        self.keyWindowObservation = nil
        self.firstResponderObservation = nil
        self.windowObservers = []

        if observesWindowContext {
            installWindowObservers()
        }
    }

    deinit {
        keyWindowObservation?.invalidate()
        firstResponderObservation?.invalidate()
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

extension MacKeyboardShortcutStore {
    /// 和全局快捷键接在一起:应用内开始录制时全局快捷键先停,两边谁在录制按键都不当快捷键用。
    /// 建它的那一刻(启动时装按键监听)全局快捷键也开始注册,退出时自己撤掉(`startUntilTermination`)。
    static let shared: MacKeyboardShortcutStore = {
        let globalHotKeys = MacGlobalHotKeyController.shared
        return MacKeyboardShortcutStore(
            onRecordingStateChanged: { isRecording in
                globalHotKeys.setInAppRecordingSuspended(isRecording)
            },
            isRecordingGlobalHotKey: { globalHotKeys.recordingAction != nil }
        )
    }()

    /// 应用内或全局快捷键正在录制:这时的按键是录进录制框的,按键监听和菜单快捷键都不拿它当快捷键用。
    var isRecordingShortcut: Bool {
        recordingAction != nil || isRecordingGlobalHotKey()
    }

    var suspendsMenuKeyEquivalents: Bool {
        isRecordingShortcut || isEditingText || !isEligibleWindow
    }

    func shortcut(for action: MacKeyboardShortcutAction) -> MacKeyboardShortcut? {
        shortcuts[action]
    }

    static func allowsDuringTextEditing(
        action: MacKeyboardShortcutAction,
        shortcut: MacKeyboardShortcut,
        isEligibleWindow: Bool,
        isRecordingShortcut: Bool
    ) -> Bool {
        guard action == .toggleFullScreenPlayer,
              isEligibleWindow,
              !isRecordingShortcut else {
            return false
        }
        return (shortcut.modifiers & MacKeyboardShortcut.commandModifier) != 0
    }

    func menuKeyboardShortcut(for action: MacKeyboardShortcutAction) -> KeyboardShortcut? {
        guard let shortcut = shortcuts[action] else { return nil }
        guard MacKeyboardShortcutPolicy.shouldHandleAction(
            action,
            shortcut: shortcut,
            isEditingText: isEditingText,
            isEligibleWindow: isEligibleWindow,
            allowsAppLevelWindowShortcuts: allowsAppLevelWindowShortcuts,
            isRecordingShortcut: isRecordingShortcut
        ) || Self.allowsDuringTextEditing(
            action: action,
            shortcut: shortcut,
            isEligibleWindow: isEligibleWindow,
            isRecordingShortcut: isRecordingShortcut
        ) else {
            return nil
        }
        return shortcut.swiftUIMenuShortcut
    }

    func menuToggleBinding(
        action: MacKeyboardShortcutAction? = nil,
        get: @escaping @MainActor () -> Bool,
        set: @escaping @MainActor (Bool) -> Void
    ) -> Binding<Bool> {
        Binding(
            get: get,
            set: { value in
                guard PrimuseAppDelegate.canHandleMenuKeyEquivalent(for: action) else { return }
                set(value)
            }
        )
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
        recordingAction = nil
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

    func observeKeyWindow(_ window: NSWindow?) {
        if observedKeyWindow !== window {
            firstResponderObservation?.invalidate()
            firstResponderObservation = nil
            observedKeyWindow = window
            if let window {
                firstResponderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.refreshWindowContext(for: self.observedKeyWindow)
                        }
                    } else {
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            self.refreshWindowContext(for: self.observedKeyWindow)
                        }
                    }
                }
            }
        }
        refreshWindowContext(for: window)
    }

    func refreshWindowContext(for window: NSWindow?) {
        let editing = Self.isEditingText(in: window)
        if isEditingText != editing {
            isEditingText = editing
        }
        let eligible = acceptsWindow(window)
        if isEligibleWindow != eligible {
            isEligibleWindow = eligible
        }
        let allowsAppLevel = acceptsAppLevelWindow(window)
        if allowsAppLevelWindowShortcuts != allowsAppLevel {
            allowsAppLevelWindowShortcuts = allowsAppLevel
        }
    }

    static func isEditingText(in window: NSWindow?) -> Bool {
        guard let responder = window?.firstResponder else { return false }
        if let text = responder as? NSText {
            return text.isEditable || text.isFieldEditor
        }
        if let textField = responder as? NSTextField {
            return textField.isEditable
        }
        return false
    }

    private func persist() {
        defaults.set(
            MacKeyboardShortcutPolicy.encode(shortcuts),
            forKey: MacKeyboardShortcutPolicy.storageKey
        )
    }

    private func installWindowObservers() {
        keyWindowObservation = NSApp?.observe(\.keyWindow, options: [.new]) { [weak self] _, _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.observeKeyWindow(NSApp?.keyWindow)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.observeKeyWindow(NSApp?.keyWindow)
                }
            }
        }

        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.willBeginSheetNotification,
            NSWindow.didEndSheetNotification,
            NSWindow.willCloseNotification,
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
        ]
        windowObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let notifiedWindow = note.object as? NSWindow
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch name {
                    case NSWindow.willCloseNotification:
                        if let closing = notifiedWindow, closing === self.observedKeyWindow {
                            let nextKey = NSApp?.keyWindow === closing ? nil : NSApp?.keyWindow
                            self.observeKeyWindow(nextKey)
                        }
                    case NSWindow.willBeginSheetNotification:
                        if let sheetHost = notifiedWindow,
                           sheetHost === (self.observedKeyWindow ?? NSApp?.keyWindow) {
                            self.isEligibleWindow = false
                            self.allowsAppLevelWindowShortcuts = false
                        }
                    case NSWindow.didEndSheetNotification:
                        self.observeKeyWindow(NSApp?.keyWindow)
                        DispatchQueue.main.async { [weak self] in
                            self?.observeKeyWindow(NSApp?.keyWindow)
                        }
                    default:
                        self.observeKeyWindow(NSApp?.keyWindow)
                    }
                }
            }
        }
        observeKeyWindow(NSApp?.keyWindow)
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
        let keyEquivalent = normalizedKeyEquivalent(
            raw: event.charactersIgnoringModifiers,
            keyCode: event.keyCode,
            hasShift: flags.contains(.shift)
        )
        return MacKeyboardShortcut(
            keyCode: event.keyCode,
            modifiers: modifiers,
            keyEquivalent: keyEquivalent
        )
    }

    /// `NSEvent.charactersIgnoringModifiers` still applies Shift on non-letter keys
    /// (e.g. Shift+3 reports "#" on US QWERTY). Restore the base unshifted character
    /// via `UCKeyTranslate` (or physical keyCode fallback) so reserved checks and
    /// stored key equivalents stay canonical.
    static func normalizedKeyEquivalent(
        raw: String?,
        keyCode: UInt16,
        hasShift: Bool,
        translateUnshifted: (UInt16) -> String? = {
            unshiftedCharacterFromCurrentLayout(for: $0) ?? fallbackUnshiftedKeyEquivalent(for: $0)
        }
    ) -> String? {
        guard hasShift, needsUnshiftedKeyEquivalent(raw) else { return raw }
        if let base = translateUnshifted(keyCode), !base.isEmpty {
            return base
        }
        return raw
    }

    private static func needsUnshiftedKeyEquivalent(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty else { return true }
        if raw == "\u{19}" { return true }
        if raw == " " || raw == "\t" || raw == "\r" || raw == "\u{7F}" { return false }
        if raw.unicodeScalars.allSatisfy({ (0xF700...0xF8FF).contains($0.value) }) { return false }
        if raw.count == 1, let first = raw.first,
           first.isLetter || (first.isASCII && first.isNumber) {
            return false
        }
        return true
    }

    private static func unshiftedCharacterFromCurrentLayout(for keyCode: UInt16) -> String? {
        func layoutData(from source: TISInputSource?) -> CFData? {
            guard let source,
                  let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
                return nil
            }
            return Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        }

        let currentSource = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        let asciiSource = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        guard let cfData = layoutData(from: currentSource) ?? layoutData(from: asciiSource),
              let bytePtr = CFDataGetBytePtr(cfData) else {
            return nil
        }
        let layoutPtr = UnsafeRawPointer(bytePtr).assumingMemoryBound(to: UCKeyboardLayout.self)
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var actualLength = 0
        let status = UCKeyTranslate(
            layoutPtr,
            keyCode,
            UInt16(kUCKeyActionDown),
            0,
            UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysBit),
            &deadKeyState,
            chars.count,
            &actualLength,
            &chars
        )
        guard status == noErr, actualLength > 0 else { return nil }
        let string = String(utf16CodeUnits: chars, count: actualLength)
        guard string.count == 1 else { return nil }
        return string
    }

    private static func fallbackUnshiftedKeyEquivalent(for keyCode: UInt16) -> String? {
        let map: [UInt16: String] = [
            18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5",
            24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
            30: "]", 33: "[", 39: "'", 41: ";", 42: "\\", 43: ",",
            44: "/", 47: ".", 48: "\t", 50: "`",
        ]
        return map[keyCode]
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
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.playPause)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .playPause))

            Button("next_song") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.nextTrack)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .nextTrack))

            Button("previous_song") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.previousTrack)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .previousTrack))

            Button("keyboard_shortcut_seek_forward") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.seekForward)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .seekForward))

            Button("keyboard_shortcut_seek_backward") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.seekBackward)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .seekBackward))

            Divider()

            Button("shuffle") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.shuffle)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .shuffle))

            Button("repeat") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.repeatMode)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .repeatMode))

            Button("keyboard_shortcut_toggle_like") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.toggleLike)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleLike))

            Divider()

            Button("volume_up") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.volumeUp)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .volumeUp))

            Button("volume_down") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.volumeDown)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .volumeDown))

            Button("keyboard_shortcut_toggle_mute") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.toggleMute)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleMute))

            Divider()

            Button("equalizer") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.openEqualizer)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .openEqualizer))

            Button("show_in_library") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.locateCurrentSong)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .locateCurrentSong))

            Button("keyboard_shortcut_edit_tags") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.editCurrentSongTags)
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
