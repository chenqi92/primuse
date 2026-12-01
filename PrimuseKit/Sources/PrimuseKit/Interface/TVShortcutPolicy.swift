import Foundation

/// Preferences and gating rules for tvOS Siri Remote multi-press shortcuts.
public enum TVRemoteShortcutPreferences {
    public static let multiPressEnabledKey = "tvRemoteMultiPressShortcutsEnabled"
    public static let multiPressEnabledDefault = true

    /// Disabling multi-press shortcuts removes UIKit double/triple-tap recognizers so single-press
    /// Play/Pause triggers immediately with zero disambiguation latency.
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
}

/// Hardware Bluetooth keyboard actions supported on tvOS without interfering with Focus Engine
/// arrow navigation or active text inputs.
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

    public static func command(
        key: String,
        hasCommandModifier: Bool,
        hasOptionModifier: Bool,
        hasControlModifier: Bool,
        hasShiftModifier: Bool,
        isEditingText: Bool
    ) -> TVHardwareKeyboardCommand? {
        guard !isEditingText, !hasControlModifier, !hasShiftModifier else { return nil }
        let normalized = key.lowercased()

        // Bare Space toggles playback when not typing.
        if !hasCommandModifier && !hasOptionModifier {
            return normalized == " " ? .togglePlayback : nil
        }

        // Command + arrows switch tracks; Option+Command + arrows seek ±10s; Command+F opens Search.
        // Bare arrow keys remain untouched so the tvOS Focus Engine navigates cards normally.
        guard hasCommandModifier else { return nil }
        let isRightArrow = normalized == "\u{F703}" || normalized == "right"
        let isLeftArrow = normalized == "\u{F702}" || normalized == "left"

        if hasOptionModifier {
            if isRightArrow { return .seekForward }
            if isLeftArrow { return .seekBackward }
            return nil
        }

        if isRightArrow { return .nextTrack }
        if isLeftArrow { return .previousTrack }
        if normalized == "f" { return .focusSearch }
        return nil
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
