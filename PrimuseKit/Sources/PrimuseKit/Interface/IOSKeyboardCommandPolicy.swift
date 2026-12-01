import Foundation

/// Pure playback and navigation rules shared by iPadOS / iOS external keyboard commands.
public enum IOSKeyboardCommandPolicy {
    public static let seekStepSeconds: TimeInterval = 10
    public static let volumeStep: Float = 0.05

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

    public static func nextRepeatMode(from mode: RepeatMode) -> RepeatMode {
        switch mode {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }

    public static func adjustedVolume(
        current: Float,
        delta: Float,
        applicationVolumeEnabled: Bool
    ) -> Float? {
        guard applicationVolumeEnabled, current.isFinite, delta.isFinite else { return nil }
        let clamped = min(1, max(0, current + delta))
        guard abs(clamped - current) > 0.0001 else { return nil }
        return clamped
    }

    public static func tabIndex(forShortcutDigit digit: Int, tabCount: Int = 4) -> Int? {
        guard tabCount > 0, (1...tabCount).contains(digit) else { return nil }
        return digit - 1
    }

    public static func canToggleLike(hasCurrentSong: Bool, isLiveRadio: Bool) -> Bool {
        hasCurrentSong && !isLiveRadio
    }
}
