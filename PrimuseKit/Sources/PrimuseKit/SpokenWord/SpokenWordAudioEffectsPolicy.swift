import Foundation
import Observation

/// Per-show or per-book spoken-word audio effects override; nil fields follow global settings.
public struct SpokenWordAudioEffectsOverride: Codable, Equatable, Hashable, Sendable {
    public var smartSpeedLevel: SmartSpeedLevel?
    public var voiceBoostEnabled: Bool?
    /// 音量增益(dB,`SpokenWordGainPolicy.levels` 里的一档)。旧版本存的没有这一项,解出 nil(跟着全局)。
    public var gainDB: Int?

    public init(smartSpeedLevel: SmartSpeedLevel? = nil, voiceBoostEnabled: Bool? = nil, gainDB: Int? = nil) {
        self.smartSpeedLevel = smartSpeedLevel
        self.voiceBoostEnabled = voiceBoostEnabled
        self.gainDB = gainDB
    }

    public var isEmpty: Bool {
        smartSpeedLevel == nil && voiceBoostEnabled == nil && gainDB == nil
    }
}

public enum SpokenWordAudioEffectsPolicy {
    public static func globalSmartSpeedLevel(
        enabled: Bool,
        preferredLevel: SmartSpeedLevel
    ) -> SmartSpeedLevel {
        guard enabled else { return .off }
        return preferredLevel == .off ? .standard : preferredLevel
    }

    public static func effectiveSmartSpeedLevel(
        space: ListeningSpace?,
        override: SpokenWordAudioEffectsOverride?,
        globalLevel: SmartSpeedLevel
    ) -> SmartSpeedLevel {
        switch space {
        case .podcast, .spokenWord:
            return override?.smartSpeedLevel ?? globalLevel
        case .radio, .music, .ambient, nil:
            return .off
        }
    }

    public static func effectiveVoiceBoost(
        space: ListeningSpace?,
        override: SpokenWordAudioEffectsOverride?,
        globalSpokenWordEnabled: Bool,
        globalRadioEnabled: Bool = false
    ) -> Bool {
        VoiceBoostActivationPolicy.isActive(
            space: space,
            spokenWordEnabled: override?.voiceBoostEnabled ?? globalSpokenWordEnabled,
            radioEnabled: override?.voiceBoostEnabled ?? globalRadioEnabled
        )
    }

    public static func storedSmartSpeedOverride(
        for level: SmartSpeedLevel,
        global: SmartSpeedLevel
    ) -> SmartSpeedLevel? {
        level == global ? nil : level
    }

    public static func storedVoiceBoostOverride(
        for enabled: Bool,
        global: Bool
    ) -> Bool? {
        enabled == global ? nil : enabled
    }
}

@MainActor
@Observable
public final class SpokenWordAudioEffectsPreferences {
    public private(set) var revision = 0
    private var overrides: [String: SpokenWordAudioEffectsOverride]
    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: SpokenWordAudioEffectsOverride].self, from: data) {
            overrides = decoded.filter { !$0.value.isEmpty }
        } else {
            overrides = [:]
        }
    }
}

extension SpokenWordAudioEffectsPreferences {
    public static let shared = SpokenWordAudioEffectsPreferences()
    public static let didChange = Notification.Name("primuse.spokenWordAudioEffectsDidChange")
    public static let storageKey = "primuse.spokenWord.audioEffectsOverrides.v1"

    public func override(forScopeID scopeID: String) -> SpokenWordAudioEffectsOverride? {
        guard !scopeID.isEmpty else { return nil }
        return overrides[scopeID]
    }

    public func hasOverride(forScopeID scopeID: String) -> Bool {
        override(forScopeID: scopeID) != nil
    }

    public func setSmartSpeedLevel(_ level: SmartSpeedLevel?, forScopeID scopeID: String) {
        guard !scopeID.isEmpty else { return }
        var entry = overrides[scopeID] ?? SpokenWordAudioEffectsOverride()
        guard entry.smartSpeedLevel != level else { return }
        entry.smartSpeedLevel = level
        store(entry, forScopeID: scopeID)
    }

    public func setVoiceBoostEnabled(_ enabled: Bool?, forScopeID scopeID: String) {
        guard !scopeID.isEmpty else { return }
        var entry = overrides[scopeID] ?? SpokenWordAudioEffectsOverride()
        guard entry.voiceBoostEnabled != enabled else { return }
        entry.voiceBoostEnabled = enabled
        store(entry, forScopeID: scopeID)
    }

    public func setGainDB(_ gainDB: Int?, forScopeID scopeID: String) {
        guard !scopeID.isEmpty else { return }
        var entry = overrides[scopeID] ?? SpokenWordAudioEffectsOverride()
        let value = gainDB.map(SpokenWordGainPolicy.sanitized)
        guard entry.gainDB != value else { return }
        entry.gainDB = value
        store(entry, forScopeID: scopeID)
    }

    public func clear(forScopeID scopeID: String) {
        guard !scopeID.isEmpty, overrides.removeValue(forKey: scopeID) != nil else { return }
        persist()
    }

    public func clear(forScopeIDs scopeIDs: [String]) {
        var removedAny = false
        for scopeID in scopeIDs where !scopeID.isEmpty && overrides.removeValue(forKey: scopeID) != nil {
            removedAny = true
        }
        if removedAny { persist() }
    }

    public func carryBookState(renames: [String: String]) {
        let original = overrides
        for oldID in renames.keys.sorted() {
            guard let newID = renames[oldID], !newID.isEmpty,
                  overrides[newID] == nil, let value = original[oldID] else { continue }
            overrides[newID] = value
        }
        if overrides != original { persist() }
    }

    private func store(_ entry: SpokenWordAudioEffectsOverride, forScopeID scopeID: String) {
        if entry.isEmpty {
            overrides.removeValue(forKey: scopeID)
        } else {
            overrides[scopeID] = entry
        }
        persist()
    }

    private func persist() {
        revision &+= 1
        if overrides.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
        } else if let data = try? JSONEncoder().encode(overrides) {
            defaults.set(data, forKey: Self.storageKey)
        }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
