import Foundation

public struct MacKeyboardShortcut: Codable, Equatable, Hashable, Sendable {
    public static let commandModifier = 1 << 0
    public static let optionModifier = 1 << 1
    public static let controlModifier = 1 << 2
    public static let shiftModifier = 1 << 3

    public let keyCode: UInt16
    public let modifiers: Int
    public let keyEquivalent: String?

    public init(keyCode: UInt16, modifiers: Int = 0, keyEquivalent: String? = nil) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyEquivalent = keyEquivalent?.lowercased()
    }

    public var hasShortcutModifier: Bool {
        modifiers & Self.shortcutModifierMask != 0
    }

    public static let shortcutModifierMask = commandModifier
        | optionModifier
        | controlModifier
        | shiftModifier
}

public enum MacKeyboardShortcutAction: String, Codable, CaseIterable, Sendable {
    case playPause
    case nextTrack
    case previousTrack
    case seekForward
    case seekBackward
    case shuffle
    case repeatMode
    case volumeUp
    case volumeDown
    case toggleMute
    case toggleLike
    case focusSearch
    case showMiniPlayer
    case showDesktopLyrics
    case toggleDesktopLyricsLock
    case toggleLyricsIsland
    case toggleMenuBarLyrics
    case toggleFullScreenPlayer
    case openMainWindow
    case toggleQueuePanel
    case toggleNowPlaying
    case openEqualizer
    case locateCurrentSong
    case editCurrentSongTags
    case navigateBack
    case navigateForward

    public var defaultShortcut: MacKeyboardShortcut {
        switch self {
        case .playPause:
            return MacKeyboardShortcut(keyCode: 49, keyEquivalent: " ")
        case .nextTrack:
            return MacKeyboardShortcut(
                keyCode: 124,
                modifiers: MacKeyboardShortcut.commandModifier,
                keyEquivalent: "\u{F703}"
            )
        case .previousTrack:
            return MacKeyboardShortcut(
                keyCode: 123,
                modifiers: MacKeyboardShortcut.commandModifier,
                keyEquivalent: "\u{F702}"
            )
        case .seekForward:
            return MacKeyboardShortcut(
                keyCode: 124,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.optionModifier,
                keyEquivalent: "\u{F703}"
            )
        case .seekBackward:
            return MacKeyboardShortcut(
                keyCode: 123,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.optionModifier,
                keyEquivalent: "\u{F702}"
            )
        case .shuffle:
            return MacKeyboardShortcut(
                keyCode: 1,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
                keyEquivalent: "s"
            )
        case .repeatMode:
            return MacKeyboardShortcut(
                keyCode: 15,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
                keyEquivalent: "r"
            )
        case .volumeUp:
            return MacKeyboardShortcut(
                keyCode: 126,
                modifiers: MacKeyboardShortcut.commandModifier,
                keyEquivalent: "\u{F700}"
            )
        case .volumeDown:
            return MacKeyboardShortcut(
                keyCode: 125,
                modifiers: MacKeyboardShortcut.commandModifier,
                keyEquivalent: "\u{F701}"
            )
        case .toggleMute:
            return MacKeyboardShortcut(
                keyCode: 125,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.optionModifier,
                keyEquivalent: "\u{F701}"
            )
        case .toggleLike:
            return MacKeyboardShortcut(
                keyCode: 4,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
                keyEquivalent: "h"
            )
        case .focusSearch:
            return MacKeyboardShortcut(
                keyCode: 3,
                modifiers: MacKeyboardShortcut.commandModifier,
                keyEquivalent: "f"
            )
        case .showMiniPlayer:
            return MacKeyboardShortcut(
                keyCode: 46,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
                keyEquivalent: "m"
            )
        case .showDesktopLyrics:
            return MacKeyboardShortcut(
                keyCode: 37,
                modifiers: MacKeyboardShortcut.commandModifier,
                keyEquivalent: "l"
            )
        case .toggleDesktopLyricsLock:
            return MacKeyboardShortcut(
                keyCode: 37,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
                keyEquivalent: "l"
            )
        case .toggleLyricsIsland:
            return MacKeyboardShortcut(
                keyCode: 37,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.optionModifier,
                keyEquivalent: "l"
            )
        case .toggleMenuBarLyrics:
            return MacKeyboardShortcut(
                keyCode: 37,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.controlModifier,
                keyEquivalent: "l"
            )
        case .toggleFullScreenPlayer:
            return MacKeyboardShortcut(
                keyCode: 3,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.controlModifier,
                keyEquivalent: "f"
            )
        case .openMainWindow:
            return MacKeyboardShortcut(
                keyCode: 29,
                modifiers: MacKeyboardShortcut.commandModifier,
                keyEquivalent: "0"
            )
        case .toggleQueuePanel:
            return MacKeyboardShortcut(
                keyCode: 32,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
                keyEquivalent: "u"
            )
        case .toggleNowPlaying:
            return MacKeyboardShortcut(
                keyCode: 35,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
                keyEquivalent: "p"
            )
        case .openEqualizer:
            return MacKeyboardShortcut(
                keyCode: 14,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.optionModifier,
                keyEquivalent: "e"
            )
        case .locateCurrentSong:
            return MacKeyboardShortcut(
                keyCode: 38,
                modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
                keyEquivalent: "j"
            )
        case .editCurrentSongTags:
            return MacKeyboardShortcut(
                keyCode: 34,
                modifiers: MacKeyboardShortcut.commandModifier,
                keyEquivalent: "i"
            )
        case .navigateBack:
            return MacKeyboardShortcut(
                keyCode: 33,
                modifiers: MacKeyboardShortcut.commandModifier,
                keyEquivalent: "["
            )
        case .navigateForward:
            return MacKeyboardShortcut(
                keyCode: 30,
                modifiers: MacKeyboardShortcut.commandModifier,
                keyEquivalent: "]"
            )
        }
    }

    /// Actions that open or toggle app-level windows/surfaces and remain available
    /// when the main window is closed or the Settings window is focused, provided
    /// the bound shortcut carries a modifier and the user is neither editing text
    /// nor recording a shortcut.
    public var isAppLevelWindowAction: Bool {
        switch self {
        case .openMainWindow,
             .showMiniPlayer,
             .showDesktopLyrics,
             .toggleDesktopLyricsLock,
             .toggleLyricsIsland,
             .toggleMenuBarLyrics,
             .toggleFullScreenPlayer,
             .openEqualizer:
            return true
        default:
            return false
        }
    }
}

public enum MacKeyboardShortcutValidation: Equatable, Sendable {
    case accepted
    case reserved
    case modifierRequired
}

public enum MacKeyboardShortcutPolicy {
    public static let storageKey = "primuse.mac.keyboardShortcuts.v1"

    private static let modifierOnlyKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
    private static let reservedKeyCodes: Set<UInt16> = [53, 71]
    private static let safeBareKeyCodes: Set<UInt16> = [
        49,
        64, 79, 80, 90, 96, 97, 98, 99, 100, 101, 103, 105, 106, 107,
        109, 111, 113, 118, 120, 122,
    ]
    private static let reservedShortcuts: [MacKeyboardShortcut] = [
        MacKeyboardShortcut(keyCode: 12, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "q"),
        MacKeyboardShortcut(keyCode: 4, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "h"),
        MacKeyboardShortcut(keyCode: 46, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "m"),
        MacKeyboardShortcut(keyCode: 13, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "w"),
        MacKeyboardShortcut(keyCode: 43, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: ","),
        MacKeyboardShortcut(keyCode: 48, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "\t"),
        MacKeyboardShortcut(keyCode: 49, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: " "),
        // Standard macOS Edit menu & fixed app menu commands.
        MacKeyboardShortcut(keyCode: 0, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "a"),
        MacKeyboardShortcut(keyCode: 8, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "c"),
        MacKeyboardShortcut(keyCode: 9, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "v"),
        MacKeyboardShortcut(keyCode: 7, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "x"),
        MacKeyboardShortcut(keyCode: 6, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "z"),
        MacKeyboardShortcut(keyCode: 15, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "r"),
        MacKeyboardShortcut(keyCode: 1, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "s"),
    ]

    private struct StoragePayload: Codable {
        let version: Int
        let bindings: [StoredBinding]
    }

    private struct StoredBinding: Codable {
        let action: String
        let shortcut: MacKeyboardShortcut?
    }

    public static var defaults: [MacKeyboardShortcutAction: MacKeyboardShortcut] {
        Dictionary(uniqueKeysWithValues: MacKeyboardShortcutAction.allCases.map {
            ($0, $0.defaultShortcut)
        })
    }

    public static func validate(_ shortcut: MacKeyboardShortcut) -> MacKeyboardShortcutValidation {
        if modifierOnlyKeyCodes.contains(shortcut.keyCode)
            || reservedKeyCodes.contains(shortcut.keyCode)
            || reservedShortcuts.contains(where: { shortcutsMatch($0, shortcut) }) {
            return .reserved
        }
        if !shortcut.hasShortcutModifier && !safeBareKeyCodes.contains(shortcut.keyCode) {
            return .modifierRequired
        }
        return .accepted
    }

    public static func action(
        matching shortcut: MacKeyboardShortcut,
        in shortcuts: [MacKeyboardShortcutAction: MacKeyboardShortcut]
    ) -> MacKeyboardShortcutAction? {
        MacKeyboardShortcutAction.allCases.first {
            shortcuts[$0].map { shortcutsMatch($0, shortcut) } == true
        }
    }

    public static func conflictingAction(
        for shortcut: MacKeyboardShortcut,
        excluding action: MacKeyboardShortcutAction,
        in shortcuts: [MacKeyboardShortcutAction: MacKeyboardShortcut]
    ) -> MacKeyboardShortcutAction? {
        MacKeyboardShortcutAction.allCases.first {
            $0 != action && shortcuts[$0].map { shortcutsMatch($0, shortcut) } == true
        }
    }

    /// Standard US shifted symbols mapped back to their unshifted base keys so
    /// Shift+digit/punctuation shortcuts match consistently across legacy stored
    /// bindings and AppKit's `charactersIgnoringModifiers` behavior.
    public static let shiftedSymbolToBaseKey: [String: String] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5",
        "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\",
        ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    public static func shortcutsMatch(
        _ lhs: MacKeyboardShortcut,
        _ rhs: MacKeyboardShortcut
    ) -> Bool {
        guard lhs.modifiers == rhs.modifiers else { return false }
        if let lhsKey = lhs.keyEquivalent, !lhsKey.isEmpty,
           let rhsKey = rhs.keyEquivalent, !rhsKey.isEmpty {
            if lhsKey.lowercased() == rhsKey.lowercased() {
                return true
            }
            if lhs.modifiers & MacKeyboardShortcut.shiftModifier != 0 {
                let lhsBase = shiftedSymbolToBaseKey[lhsKey] ?? lhsKey.lowercased()
                let rhsBase = shiftedSymbolToBaseKey[rhsKey] ?? rhsKey.lowercased()
                if lhsBase == rhsBase {
                    return true
                }
            }
            // Non-Latin keyboard layouts (Cyrillic, Greek, Arabic, Hebrew, etc.) produce
            // non-ASCII charactersIgnoringModifiers; fall back to physical keyCode while
            // keeping semantic matching across Latin layouts (e.g. QWERTY/AZERTY) intact.
            if isASCIIOrFunctionKey(lhsKey) != isASCIIOrFunctionKey(rhsKey) {
                return lhs.keyCode == rhs.keyCode
            }
            return false
        }
        return lhs.keyCode == rhs.keyCode
    }

    private static func isASCIIOrFunctionKey(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { $0.isASCII || (0xF700...0xF8FF).contains($0.value) }
    }

    public static func assigning(
        _ shortcut: MacKeyboardShortcut,
        to action: MacKeyboardShortcutAction,
        in shortcuts: [MacKeyboardShortcutAction: MacKeyboardShortcut]
    ) -> [MacKeyboardShortcutAction: MacKeyboardShortcut] {
        var result = shortcuts
        if let conflict = conflictingAction(
            for: shortcut,
            excluding: action,
            in: shortcuts
        ) {
            result.removeValue(forKey: conflict)
        }
        result[action] = shortcut
        return result
    }

    public static func encode(
        _ shortcuts: [MacKeyboardShortcutAction: MacKeyboardShortcut]
    ) -> Data? {
        let payload = StoragePayload(
            version: 1,
            bindings: MacKeyboardShortcutAction.allCases.map {
                StoredBinding(action: $0.rawValue, shortcut: shortcuts[$0])
            }
        )
        return try? JSONEncoder().encode(payload)
    }

    public static func decode(_ data: Data?) -> [MacKeyboardShortcutAction: MacKeyboardShortcut] {
        guard let data else { return defaults }
        let decoder = JSONDecoder()

        if let payload = try? decoder.decode(StoragePayload.self, from: data) {
            var result: [MacKeyboardShortcutAction: MacKeyboardShortcut] = [:]
            let storedActions = Set(payload.bindings.map(\.action))
            var invalidatedActions: Set<MacKeyboardShortcutAction> = []
            for action in MacKeyboardShortcutAction.allCases {
                guard storedActions.contains(action.rawValue) else { continue }
                guard let shortcut = payload.bindings.first(where: {
                    $0.action == action.rawValue
                })?.shortcut else { continue }
                guard validate(shortcut) == .accepted else {
                    invalidatedActions.insert(action)
                    continue
                }
                result = assigning(shortcut, to: action, in: result)
            }
            // New actions and bindings that no longer validate fall back to their
            // default only when that shortcut is free.
            for action in MacKeyboardShortcutAction.allCases
                where !storedActions.contains(action.rawValue) || invalidatedActions.contains(action) {
                let shortcut = action.defaultShortcut
                if conflictingAction(for: shortcut, excluding: action, in: result) == nil {
                    result[action] = shortcut
                }
            }
            return result
        }

        // Migrate the initial dictionary-only format used by development builds.
        guard let raw = try? decoder.decode([String: MacKeyboardShortcut].self, from: data) else {
            return defaults
        }
        var result = defaults
        for action in MacKeyboardShortcutAction.allCases {
            guard let shortcut = raw[action.rawValue],
                  validate(shortcut) == .accepted else { continue }
            result = assigning(shortcut, to: action, in: result)
        }
        return result
    }

    public static func shouldHandleEvent(
        isEditingText: Bool,
        isEligibleWindow: Bool,
        isRecordingShortcut: Bool
    ) -> Bool {
        !isEditingText && isEligibleWindow && !isRecordingShortcut
    }

    public static func shouldHandleAction(
        _ action: MacKeyboardShortcutAction,
        shortcut: MacKeyboardShortcut,
        isEditingText: Bool,
        isEligibleWindow: Bool,
        allowsAppLevelWindowShortcuts: Bool,
        isRecordingShortcut: Bool
    ) -> Bool {
        guard !isEditingText, !isRecordingShortcut else { return false }
        if isEligibleWindow { return true }
        return allowsAppLevelWindowShortcuts
            && action.isAppLevelWindowAction
            && shortcut.hasShortcutModifier
    }

    public static func shouldPerform(
        action: MacKeyboardShortcutAction,
        isRepeat: Bool
    ) -> Bool {
        !isRepeat
            || action == .volumeUp
            || action == .volumeDown
    }
}

/// Maps `⌘1`–`⌘6` to top-level macOS sidebar destinations (Home + first five visible library sections).
public enum MacSidebarShortcutPolicy {
    private static let keyCodeToIndex: [UInt16: Int] = [
        18: 0, // 1
        19: 1, // 2
        20: 2, // 3
        21: 3, // 4
        23: 4, // 5
        22: 5, // 6
    ]

    public static func destinationIndex(
        for shortcut: MacKeyboardShortcut,
        customShortcuts: [MacKeyboardShortcutAction: MacKeyboardShortcut]
    ) -> Int? {
        guard shortcut.modifiers == MacKeyboardShortcut.commandModifier else { return nil }
        // User-assigned custom shortcuts always take precedence over sidebar quick-jump digits.
        if MacKeyboardShortcutPolicy.action(matching: shortcut, in: customShortcuts) != nil {
            return nil
        }
        if let key = shortcut.keyEquivalent, key.count == 1,
           let digit = Int(key), (1...6).contains(digit) {
            return digit - 1
        }
        return keyCodeToIndex[shortcut.keyCode]
    }
}

/// Keyboard shortcuts active inside `LyricsEditorView` when no text field is being edited.
public enum MacLyricsEditorShortcutPolicy {
    public enum Action: Equatable, Sendable {
        case togglePlayPause
        case seekBackward
        case seekForward
        case stampCurrentUnit
        case previousUnit
        case nextUnit
        case nudgeEarlier
        case nudgeLater
        case undoTiming
        case redoTiming
        case save
    }

    public static func action(
        keyCode: UInt16,
        modifiers: Int,
        characters: String?,
        isTimingMode: Bool,
        isEditingText: Bool,
        isBlocked: Bool = false
    ) -> Action? {
        guard !isBlocked else { return nil }
        let key = characters?.lowercased()
        if modifiers == MacKeyboardShortcut.commandModifier, key == "s" {
            return .save
        }
        guard !isEditingText else { return nil }
        if isTimingMode {
            if modifiers == MacKeyboardShortcut.commandModifier, key == "z" {
                return .undoTiming
            }
            if modifiers == (MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier),
               key == "z" {
                return .redoTiming
            }
        }
        if modifiers == MacKeyboardShortcut.optionModifier {
            if keyCode == 123 || key == "\u{F702}" { return .seekBackward }
            if keyCode == 124 || key == "\u{F703}" { return .seekForward }
            if isTimingMode {
                if keyCode == 126 || key == "\u{F700}" { return .nudgeEarlier }
                if keyCode == 125 || key == "\u{F701}" { return .nudgeLater }
            }
            return nil
        }
        guard modifiers == 0 else { return nil }
        if keyCode == 49 || key == " " { return .togglePlayPause }
        guard isTimingMode else { return nil }
        if key == "t" {
            return .stampCurrentUnit
        }
        if keyCode == 123 || key == "\u{F702}" { return .previousUnit }
        if keyCode == 124 || key == "\u{F703}" { return .nextUnit }
        if key == "[" { return .nudgeEarlier }
        if key == "]" { return .nudgeLater }
        return nil
    }
}

/// Keeps the title-bar search field from stealing the bare-space playback
/// shortcut after navigation leaves Search.
public enum MacTitleBarSearchPolicy {
    public static func shouldActivateSearch(for query: String, isOnSearch: Bool) -> Bool {
        !isOnSearch && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Already on Search, but a detail page or the player may be covering the
    /// results; typing again should bring the results back.
    public static func shouldRevealSearchResults(for query: String, isOnSearch: Bool) -> Bool {
        isOnSearch && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func shouldReleaseFocus(isOnSearch: Bool) -> Bool {
        !isOnSearch
    }

    public static func queryAfterReleasingFocus(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : query
    }
}
