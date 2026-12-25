import Foundation

/// System-wide macOS actions that can be triggered via Carbon global hotkeys while Primuse is
/// running in the background.
public enum MacGlobalHotKeyAction: String, Codable, CaseIterable, Sendable {
    case playPause
    case nextTrack
    case previousTrack
    case volumeUp
    case volumeDown
    case toggleMute
    case toggleLike
    case showDesktopLyrics
    case toggleDesktopLyricsLock
    case toggleLyricsIsland
    case toggleMenuBarLyrics
    case showMiniPlayer
    case openMainWindow

    /// Stable non-zero identifier used with Carbon `EventHotKeyID`.
    public var hotKeyIdentifier: UInt32 {
        switch self {
        case .playPause: return 1
        case .nextTrack: return 2
        case .previousTrack: return 3
        case .volumeUp: return 4
        case .volumeDown: return 5
        case .toggleMute: return 6
        case .toggleLike: return 7
        case .showDesktopLyrics: return 8
        case .toggleDesktopLyricsLock: return 9
        case .toggleLyricsIsland: return 10
        case .toggleMenuBarLyrics: return 11
        case .showMiniPlayer: return 12
        case .openMainWindow: return 13
        }
    }

    public static func from(hotKeyIdentifier: UInt32) -> MacGlobalHotKeyAction? {
        allCases.first { $0.hotKeyIdentifier == hotKeyIdentifier }
    }

    /// Matching in-app shortcut action so global and in-app triggers share the same performer
    /// without duplicating dispatch logic.
    public var keyboardShortcutAction: MacKeyboardShortcutAction {
        switch self {
        case .playPause: return .playPause
        case .nextTrack: return .nextTrack
        case .previousTrack: return .previousTrack
        case .volumeUp: return .volumeUp
        case .volumeDown: return .volumeDown
        case .toggleMute: return .toggleMute
        case .toggleLike: return .toggleLike
        case .showDesktopLyrics: return .showDesktopLyrics
        case .toggleDesktopLyricsLock: return .toggleDesktopLyricsLock
        case .toggleLyricsIsland: return .toggleLyricsIsland
        case .toggleMenuBarLyrics: return .toggleMenuBarLyrics
        case .showMiniPlayer: return .showMiniPlayer
        case .openMainWindow: return .openMainWindow
        }
    }

    /// Every global action ships unassigned so users explicitly choose their own shortcuts.
    public var defaultShortcut: MacKeyboardShortcut? { nil }
}

public struct MacGlobalHotKeyConfiguration: Equatable, Sendable {
    public var isEnabled: Bool
    public var bindings: [MacGlobalHotKeyAction: MacKeyboardShortcut]

    public init(
        isEnabled: Bool = false,
        bindings: [MacGlobalHotKeyAction: MacKeyboardShortcut] = MacGlobalHotKeyPolicy.defaultBindings
    ) {
        self.isEnabled = isEnabled
        self.bindings = bindings
    }
}

public enum MacGlobalHotKeyValidation: Equatable, Sendable {
    case accepted
    case reserved
    case modifierRequired
    case optionOnlyNotAllowed
}

public enum MacGlobalHotKeyPolicy {
    public static let storageKey = "primuse.mac.globalHotKeys.v1"
    /// Four-character OSType signature `'PMGH'` for Carbon `EventHotKeyID`.
    public static let hotKeySignature: UInt32 = 0x504D_4748

    // Carbon HIToolbox modifier bit values from <Carbon/HIToolbox/Events.h>.
    public static let carbonCmdKey: UInt32 = 0x0100
    public static let carbonShiftKey: UInt32 = 0x0200
    public static let carbonOptionKey: UInt32 = 0x0800
    public static let carbonControlKey: UInt32 = 0x1000

    private static let modifierOnlyKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
    private static let reservedKeyCodes: Set<UInt16> = [53, 71]
    private static let commandOrControlMask = MacKeyboardShortcut.commandModifier
        | MacKeyboardShortcut.controlModifier
    private static let primaryModifierMask = commandOrControlMask
        | MacKeyboardShortcut.optionModifier

    private static let reservedShortcuts: [MacKeyboardShortcut] = [
        MacKeyboardShortcut(keyCode: 12, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "q"),
        MacKeyboardShortcut(keyCode: 4, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "h"),
        MacKeyboardShortcut(keyCode: 46, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "m"),
        MacKeyboardShortcut(keyCode: 13, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "w"),
        MacKeyboardShortcut(keyCode: 43, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: ","),
        MacKeyboardShortcut(keyCode: 48, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "\t"),
        MacKeyboardShortcut(keyCode: 49, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: " "),
        MacKeyboardShortcut(
            keyCode: 49,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.optionModifier,
            keyEquivalent: " "
        ),
        MacKeyboardShortcut(keyCode: 49, modifiers: MacKeyboardShortcut.controlModifier, keyEquivalent: " "),
        MacKeyboardShortcut(keyCode: 0, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "a"),
        MacKeyboardShortcut(keyCode: 8, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "c"),
        MacKeyboardShortcut(keyCode: 9, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "v"),
        MacKeyboardShortcut(keyCode: 7, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "x"),
        MacKeyboardShortcut(keyCode: 6, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "z"),
        MacKeyboardShortcut(keyCode: 1, modifiers: MacKeyboardShortcut.commandModifier, keyEquivalent: "s"),
        MacKeyboardShortcut(
            keyCode: 20,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
            keyEquivalent: "3"
        ),
        MacKeyboardShortcut(
            keyCode: 21,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
            keyEquivalent: "4"
        ),
        MacKeyboardShortcut(
            keyCode: 23,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.shiftModifier,
            keyEquivalent: "5"
        ),
    ]

    private struct StoragePayload: Codable {
        let version: Int
        let enabled: Bool
        let bindings: [StoredBinding]
    }

    private struct StoredBinding: Codable {
        let action: String
        let shortcut: MacKeyboardShortcut?
    }

    public static var defaultBindings: [MacGlobalHotKeyAction: MacKeyboardShortcut] {
        [:]
    }

    public static var defaultConfiguration: MacGlobalHotKeyConfiguration {
        MacGlobalHotKeyConfiguration(isEnabled: false, bindings: defaultBindings)
    }

    public static func validate(_ shortcut: MacKeyboardShortcut) -> MacGlobalHotKeyValidation {
        if modifierOnlyKeyCodes.contains(shortcut.keyCode)
            || reservedKeyCodes.contains(shortcut.keyCode)
            || reservedShortcuts.contains(where: { matchesReservedShortcut($0, shortcut) }) {
            return .reserved
        }
        let modifiers = shortcut.modifiers & MacKeyboardShortcut.shortcutModifierMask
        if modifiers & primaryModifierMask == 0 {
            return .modifierRequired
        }
        if modifiers & commandOrControlMask == 0 {
            return .optionOnlyNotAllowed
        }
        return .accepted
    }

    private static func matchesReservedShortcut(
        _ reserved: MacKeyboardShortcut,
        _ candidate: MacKeyboardShortcut
    ) -> Bool {
        if MacKeyboardShortcutPolicy.shortcutsMatch(reserved, candidate) {
            return true
        }
        // Fallback by physical keyCode for shifted reserved shortcuts (e.g. ⇧⌘3/4/5)
        // so non-US shifted symbols like "§" or "£" on number-row keys cannot bypass validation.
        guard reserved.modifiers == candidate.modifiers,
              reserved.keyCode == candidate.keyCode,
              reserved.modifiers & MacKeyboardShortcut.shiftModifier != 0 else {
            return false
        }
        if let key = candidate.keyEquivalent, !key.isEmpty,
           key.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) }) {
            return false
        }
        return true
    }

    public static func carbonModifiers(from modifiers: Int) -> UInt32 {
        var result: UInt32 = 0
        if modifiers & MacKeyboardShortcut.commandModifier != 0 { result |= carbonCmdKey }
        if modifiers & MacKeyboardShortcut.shiftModifier != 0 { result |= carbonShiftKey }
        if modifiers & MacKeyboardShortcut.optionModifier != 0 { result |= carbonOptionKey }
        if modifiers & MacKeyboardShortcut.controlModifier != 0 { result |= carbonControlKey }
        return result
    }

    public static func conflictingAction(
        for shortcut: MacKeyboardShortcut,
        excluding action: MacGlobalHotKeyAction,
        in bindings: [MacGlobalHotKeyAction: MacKeyboardShortcut]
    ) -> MacGlobalHotKeyAction? {
        MacGlobalHotKeyAction.allCases.first {
            $0 != action && bindings[$0].map { MacKeyboardShortcutPolicy.shortcutsMatch($0, shortcut) } == true
        }
    }

    public static func matchingInAppAction(
        for shortcut: MacKeyboardShortcut,
        in inAppShortcuts: [MacKeyboardShortcutAction: MacKeyboardShortcut]
    ) -> MacKeyboardShortcutAction? {
        MacKeyboardShortcutPolicy.action(matching: shortcut, in: inAppShortcuts)
    }

    public static func inAppConflicts(
        for bindings: [MacGlobalHotKeyAction: MacKeyboardShortcut],
        inAppShortcuts: [MacKeyboardShortcutAction: MacKeyboardShortcut]
    ) -> [MacGlobalHotKeyAction: MacKeyboardShortcutAction] {
        var conflicts: [MacGlobalHotKeyAction: MacKeyboardShortcutAction] = [:]
        for action in MacGlobalHotKeyAction.allCases {
            guard let shortcut = bindings[action],
                  let inAppAction = matchingInAppAction(for: shortcut, in: inAppShortcuts) else {
                continue
            }
            conflicts[action] = inAppAction
        }
        return conflicts
    }

    public static func assigning(
        _ shortcut: MacKeyboardShortcut,
        to action: MacGlobalHotKeyAction,
        in bindings: [MacGlobalHotKeyAction: MacKeyboardShortcut]
    ) -> [MacGlobalHotKeyAction: MacKeyboardShortcut] {
        var result = bindings
        if let conflict = conflictingAction(for: shortcut, excluding: action, in: bindings) {
            result.removeValue(forKey: conflict)
        }
        result[action] = shortcut
        return result
    }

    public static func encode(_ configuration: MacGlobalHotKeyConfiguration) -> Data? {
        let payload = StoragePayload(
            version: 1,
            enabled: configuration.isEnabled,
            bindings: MacGlobalHotKeyAction.allCases.map {
                StoredBinding(action: $0.rawValue, shortcut: configuration.bindings[$0])
            }
        )
        return try? JSONEncoder().encode(payload)
    }

    public static func decode(_ data: Data?) -> MacGlobalHotKeyConfiguration {
        guard let data,
              let payload = try? JSONDecoder().decode(StoragePayload.self, from: data) else {
            return defaultConfiguration
        }
        var bindings: [MacGlobalHotKeyAction: MacKeyboardShortcut] = [:]
        let storedActions = Set(payload.bindings.map(\.action))
        for action in MacGlobalHotKeyAction.allCases {
            guard storedActions.contains(action.rawValue) else { continue }
            guard let shortcut = payload.bindings.first(where: { $0.action == action.rawValue })?.shortcut,
                  validate(shortcut) == .accepted else { continue }
            bindings = assigning(shortcut, to: action, in: bindings)
        }
        return MacGlobalHotKeyConfiguration(isEnabled: payload.enabled, bindings: bindings)
    }
}
