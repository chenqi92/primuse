import Foundation
import Observation

/// 单个节目、单本书或单个电台的音频辅助覆盖项；字段为 nil 表示跟随全局设置。
public struct SpokenWordAudioEffectsOverride: Codable, Equatable, Hashable, Sendable {
    public var smartSpeedLevel: SmartSpeedLevel?
    public var voiceBoostEnabled: Bool?

    public init(smartSpeedLevel: SmartSpeedLevel? = nil, voiceBoostEnabled: Bool? = nil) {
        self.smartSpeedLevel = smartSpeedLevel
        self.voiceBoostEnabled = voiceBoostEnabled
    }

    public var isEmpty: Bool {
        smartSpeedLevel == nil && voiceBoostEnabled == nil
    }
}

/// 跨收听空间（播客、有声书、电台）共用的音频辅助（智能速度 + 语音增强）解析策略。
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
        let fallback = VoiceBoostActivationPolicy.isActive(
            space: space,
            spokenWordEnabled: globalSpokenWordEnabled,
            radioEnabled: globalRadioEnabled
        )
        switch space {
        case .podcast, .spokenWord, .radio:
            return override?.voiceBoostEnabled ?? fallback
        case .music, .ambient, nil:
            return false
        }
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

    public static func radioScopeID(forStationID stationID: String) -> String {
        "radio:\(stationID)"
    }
}

/// 按节目/按书/按电台保存音频辅助覆盖项，持久化在 UserDefaults。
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

    public func clear(forScopeID scopeID: String) {
        guard !scopeID.isEmpty, overrides.removeValue(forKey: scopeID) != nil else { return }
        persist()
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
