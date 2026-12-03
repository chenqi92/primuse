import Foundation

extension PlaybackSettings {
    /// The initial lock-screen lyrics implementation shipped disabled, which
    /// made the feature appear absent after an update. Enable it once while
    /// retaining the user's later opt-out as an ordinary persisted setting.
    @discardableResult
    static func applyLockScreenLyricsRolloutIfNeeded(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.object(forKey: lockScreenLyricsRolloutKey) == nil else {
            return false
        }
        var settings = load(defaults: defaults)
        settings.lockScreenLyricsEnabled = true
        settings.save(defaults: defaults)
        defaults.set(true, forKey: lockScreenLyricsRolloutKey)
        return true
    }

    /// The whole payload is persisted on first launch, so the old three-second
    /// value is frozen into existing installs even when crossfade was never used.
    /// Move those to the current default once; a duration picked while
    /// crossfade is on, or any value other than the old default, is a choice
    /// and stays as it is.
    @discardableResult
    static func applyCrossfadeDurationRolloutIfNeeded(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.object(forKey: crossfadeDurationRolloutKey) == nil else {
            return false
        }
        defaults.set(true, forKey: crossfadeDurationRolloutKey)
        var settings = load(defaults: defaults)
        guard !settings.crossfadeEnabled,
              settings.crossfadeDuration == legacyDefaultCrossfadeDuration else {
            return false
        }
        settings.crossfadeDuration = defaultCrossfadeDuration
        settings.save(defaults: defaults)
        return true
    }
}
