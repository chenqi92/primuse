import Foundation

public enum TVRemoteShortcutPreferences {
    public static let multiPressEnabledKey = "tvRemoteMultiPressShortcutsEnabled"
    public static let multiPressEnabledDefault = true
    public static let triplePressEnabledKey = "tvRemoteTriplePressShortcutEnabled"
    public static let triplePressEnabledDefault = false

    public static func shouldCaptureMultiPress(
        shortcutsEnabled: Bool,
        multiPressPreferenceEnabled: Bool,
        isVisible: Bool,
        isSceneActive: Bool,
        assistiveNavigationActive: Bool
    ) -> Bool {
        shortcutsEnabled
            && multiPressPreferenceEnabled
            && isVisible
            && isSceneActive
            && !assistiveNavigationActive
    }

    public static func shouldCaptureTriplePress(
        shortcutsEnabled: Bool,
        multiPressPreferenceEnabled: Bool,
        triplePressPreferenceEnabled: Bool,
        isVisible: Bool,
        isSceneActive: Bool,
        assistiveNavigationActive: Bool
    ) -> Bool {
        triplePressPreferenceEnabled
            && shouldCaptureMultiPress(
                shortcutsEnabled: shortcutsEnabled,
                multiPressPreferenceEnabled: multiPressPreferenceEnabled,
                isVisible: isVisible,
                isSceneActive: isSceneActive,
                assistiveNavigationActive: assistiveNavigationActive
            )
    }

    public static func transportShortcutsLocalizationKey(
        multiPressEnabled: Bool,
        triplePressEnabled: Bool
    ) -> String {
        guard multiPressEnabled else {
            return "ext.tv.remote.transportShortcuts.instant"
        }
        return triplePressEnabled
            ? "ext.tv.remote.transportShortcuts.triple"
            : "ext.tv.remote.transportShortcuts"
    }
}

public enum TVRemotePlayPauseGestureKind: Hashable, Sendable {
    case singlePress
    case doublePress
    case triplePress
    case longPress
}

public enum TVRemotePlayPauseArbitrationPolicy {
    public static func activeGestures(triplePressEnabled: Bool) -> [TVRemotePlayPauseGestureKind] {
        triplePressEnabled
            ? [.singlePress, .doublePress, .triplePress, .longPress]
            : [.singlePress, .doublePress, .longPress]
    }

    public static func shouldRequireFailure(
        of other: TVRemotePlayPauseGestureKind,
        for gesture: TVRemotePlayPauseGestureKind,
        triplePressEnabled: Bool
    ) -> Bool {
        switch (gesture, other) {
        case (.singlePress, .doublePress),
             (.singlePress, .longPress),
             (.doublePress, .longPress):
            return true
        case (.singlePress, .triplePress),
             (.doublePress, .triplePress),
             (.triplePress, .longPress):
            return triplePressEnabled
        default:
            return false
        }
    }
}

public enum TVHardwareKeyboardCommand: Equatable, Sendable {
    case togglePlayback
    case nextTrack
    case previousTrack
    case seekForward
    case seekBackward
    case focusSearch
}

public enum TVHardwareKeyboardPolicy {
    public static let seekStepSeconds: TimeInterval = 10

    public static func matchedCommand(
        key: String,
        hasCommandModifier: Bool,
        hasOptionModifier: Bool,
        hasControlModifier: Bool,
        hasShiftModifier: Bool,
        canControlPlayback: Bool = true,
        handlesSearchShortcut: Bool = true
    ) -> TVHardwareKeyboardCommand? {
        guard !hasControlModifier, !hasShiftModifier else { return nil }
        let normalized = key.lowercased()

        if !hasCommandModifier && !hasOptionModifier {
            guard canControlPlayback, normalized == " " else { return nil }
            return .togglePlayback
        }

        guard hasCommandModifier else { return nil }
        let isRightArrow = normalized == "\u{F703}" || normalized == "right"
        let isLeftArrow = normalized == "\u{F702}" || normalized == "left"

        if hasOptionModifier {
            guard canControlPlayback else { return nil }
            if isRightArrow { return .seekForward }
            if isLeftArrow { return .seekBackward }
            return nil
        }

        if isRightArrow { return canControlPlayback ? .nextTrack : nil }
        if isLeftArrow { return canControlPlayback ? .previousTrack : nil }
        if normalized == "f" { return handlesSearchShortcut ? .focusSearch : nil }
        return nil
    }

    public static func command(
        key: String,
        hasCommandModifier: Bool,
        hasOptionModifier: Bool,
        hasControlModifier: Bool,
        hasShiftModifier: Bool,
        canControlPlayback: Bool = true,
        handlesSearchShortcut: Bool = true,
        isEditingText: () -> Bool
    ) -> TVHardwareKeyboardCommand? {
        guard let candidate = matchedCommand(
            key: key,
            hasCommandModifier: hasCommandModifier,
            hasOptionModifier: hasOptionModifier,
            hasControlModifier: hasControlModifier,
            hasShiftModifier: hasShiftModifier,
            canControlPlayback: canControlPlayback,
            handlesSearchShortcut: handlesSearchShortcut
        ) else {
            return nil
        }
        guard !isEditingText() else { return nil }
        return candidate
    }

    public static func seekTarget(
        currentTime: TimeInterval,
        duration: TimeInterval,
        delta: TimeInterval
    ) -> TimeInterval? {
        guard duration > 0, currentTime.isFinite, duration.isFinite, delta.isFinite else {
            return nil
        }
        return min(duration, max(0, currentTime + delta))
    }
}
