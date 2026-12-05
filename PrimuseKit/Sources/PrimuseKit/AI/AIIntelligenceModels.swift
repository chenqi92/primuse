import Foundation

public enum AIProviderKind: String, Codable, CaseIterable, Sendable {
    case builtInLocal
    case openAICompatible
    case appleFoundationModels
    case coreML
}

/// Describes where inference happens. Regional policy is intentionally based
/// on this execution class instead of a provider brand so a future provider can
/// be added without accidentally bypassing the compliance gate.
public enum AIExecutionClass: String, Codable, CaseIterable, Sendable {
    case deterministicLocal
    case localDiscriminativeModel
    case localGenerativeModel
    case appleSystemModel
    case userConfiguredRemote
    case bundledRemote
}

public enum AICapability: String, Codable, CaseIterable, Sendable {
    case semanticSearchInterpretation
    case lyricsTranslation
    case audioTranscription
    case embeddings
    case reranking
    case songAnnotation
    case recommendations
    case commandInterpretation
}

public struct AIProviderDescriptor: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var displayName: String
    public var kind: AIProviderKind
    public var executionClass: AIExecutionClass
    public var capabilities: Set<AICapability>
    public var priority: Int
    public var isEnabled: Bool

    public init(
        id: UUID,
        displayName: String,
        kind: AIProviderKind,
        executionClass: AIExecutionClass,
        capabilities: Set<AICapability>,
        priority: Int = 0,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.executionClass = executionClass
        self.capabilities = capabilities
        self.priority = priority
        self.isEnabled = isEnabled
    }
}

public struct AIProviderModel: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var ownedBy: String?
    public var createdAt: Date?

    public init(id: String, ownedBy: String? = nil, createdAt: Date? = nil) {
        self.id = id
        self.ownedBy = ownedBy
        self.createdAt = createdAt
    }
}

public enum AIProviderRuntimeAvailability: Equatable, Sendable {
    case available
    case unavailable(AIProviderUnavailableReason)
}

public enum AIProviderUnavailableReason: String, Codable, Equatable, Sendable {
    case disabled
    case missingConfiguration
    case missingCredential
    case unsupportedDevice
    case modelNotReady
    case regionRestricted
    case temporarilyUnavailable
}

public struct AISemanticSearchRequest: Equatable, Sendable {
    public var query: String
    public var languageCode: String?
    public var maximumExpansionTerms: Int

    public init(
        query: String,
        languageCode: String? = nil,
        maximumExpansionTerms: Int = 8
    ) {
        self.query = query
        self.languageCode = languageCode
        self.maximumExpansionTerms = max(1, min(maximumExpansionTerms, 16))
    }
}

public struct AISemanticSearchPlan: Codable, Equatable, Sendable {
    public var expandedTerms: [String]
    public var themes: [String]
    public var moods: [String]

    public init(
        expandedTerms: [String] = [],
        themes: [String] = [],
        moods: [String] = []
    ) {
        self.expandedTerms = expandedTerms
        self.themes = themes
        self.moods = moods
    }

    public func normalized(for request: AISemanticSearchRequest) -> AISemanticSearchPlan {
        let original = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()

        func clean(_ values: [String], limit: Int) -> [String] {
            var output: [String] = []
            output.reserveCapacity(min(values.count, limit))
            for rawValue in values {
                let value = rawValue
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                guard !value.isEmpty,
                      value.count <= 48,
                      value.caseInsensitiveCompare(original) != .orderedSame else { continue }
                let key = value.folding(
                    options: [.caseInsensitive, .diacriticInsensitive],
                    locale: .current
                )
                guard seen.insert(key).inserted else { continue }
                output.append(value)
                if output.count == limit { break }
            }
            return output
        }

        return AISemanticSearchPlan(
            expandedTerms: clean(expandedTerms, limit: request.maximumExpansionTerms),
            themes: clean(themes, limit: 6),
            moods: clean(moods, limit: 6)
        )
    }
}

public enum AISemanticSearchStreamEvent: Equatable, Sendable {
    case reset
    case term(String)
    case completed(AISemanticSearchPlan)
}

public enum AIRecommendationScene: String, Codable, CaseIterable, Hashable, Sendable {
    case automatic
    case driving
    case focus
    case workout
    case relaxation
    case bedtime
}

/// A compact, stable vocabulary for the recommendation ribbon. The semantic
/// descriptions deliberately live outside localized display strings so every
/// provider receives the same intent regardless of the device language.
public enum AIRecommendationIntentPreset: String, Codable, CaseIterable, Hashable, Sendable {
    // Keep the original raw value so existing default selections remain valid
    // across upgrades while the user-facing vocabulary becomes strategy based.
    case balanced = "rightNow"
    case familiarContinuity
    case adjacentDiscovery
    case genreExploration
    case catalogRewind
    case recentCatalog

    public static var userManagedCases: [AIRecommendationIntentPreset] {
        allCases.filter { $0 != .balanced }
    }

    public var selectionID: String {
        "preset:\(rawValue)"
    }

    public var localizedTitle: String {
        PMString("ai_recommendation_intent_\(rawValue)")
    }

    public var localizedDetail: String {
        PMString("ai_recommendation_intent_\(rawValue)_detail")
    }

    public var semanticIntent: String? {
        switch self {
        case .balanced:
            return nil
        case .familiarContinuity:
            return "familiar continuity: favor artists and genres aligned with listening preferences; if preferences are sparse, keep a balanced and varied selection"
        case .adjacentDiscovery:
            return "adjacent discovery: favor artists outside listening preferences but near familiar genres or eras; if metadata is sparse, keep a balanced selection"
        case .genreExploration:
            return "genre exploration: favor genres outside dominant listening preferences and broaden variety; if genre metadata is sparse, keep a balanced selection"
        case .catalogRewind:
            return "catalog rewind: favor earlier known release years across several artists; if year is missing, use balanced selection without inferring age"
        case .recentCatalog:
            return "recent catalog: favor later known release years and artists outside listening preferences; if year is missing, use balanced selection"
        }
    }
}

public enum AIRecommendationIntentSelectionPolicy {
    public static let storageKey = "primuse.ai.recommendationIntent.selected.v1"
    public static let defaultSelectionID =
        "preset:\(AIRecommendationIntentPreset.balanced.rawValue)"

    private static let legacyPresetIDs: Set<String> = [
        "preset:nostalgia",
        "preset:unrequitedLove",
        "preset:nightDrive",
        "preset:quietFocus",
        "preset:rainySolitude",
    ]

    public static func normalizedSelectionID(_ selectionID: String) -> String {
        legacyPresetIDs.contains(selectionID) ? defaultSelectionID : selectionID
    }

    public static func normalizedSelectionID(
        _ selectionID: String,
        availableSelectionIDs: Set<String>
    ) -> String {
        let normalizedID = normalizedSelectionID(selectionID)
        guard !availableSelectionIDs.contains(normalizedID) else {
            return normalizedID
        }

        if normalizedID.hasPrefix("custom:") {
            return defaultSelectionID
        }
        if normalizedID.hasPrefix("preset:") {
            let rawValue = String(normalizedID.dropFirst("preset:".count))
            if AIRecommendationIntentPreset(rawValue: rawValue) != nil {
                return defaultSelectionID
            }
        }
        // Preserve preset IDs created by a newer app version so an older device
        // does not erase a forward-compatible cloud selection.
        return normalizedID
    }
}

public enum AIRecommendationIntentPresetVisibilityPolicy {
    public static let storageKey = "primuse.ai.recommendationIntent.hiddenPresets.v1"

    public static func hiddenPresets(_ rawValue: String) -> Set<AIRecommendationIntentPreset> {
        Set(rawValue.split(separator: ",").compactMap { value in
            guard let preset = AIRecommendationIntentPreset(rawValue: String(value)),
                  preset != .balanced else { return nil }
            return preset
        })
    }

    public static func encode(_ hiddenPresets: Set<AIRecommendationIntentPreset>) -> String {
        AIRecommendationIntentPreset.userManagedCases
            .filter { hiddenPresets.contains($0) }
            .map(\.rawValue)
            .joined(separator: ",")
    }

    public static func visiblePresets(_ rawValue: String) -> [AIRecommendationIntentPreset] {
        let hidden = hiddenPresets(rawValue)
        return AIRecommendationIntentPreset.userManagedCases.filter { !hidden.contains($0) }
    }

    public static func hiding(
        _ preset: AIRecommendationIntentPreset,
        in rawValue: String
    ) -> String {
        guard preset != .balanced else { return encode(hiddenPresets(rawValue)) }
        var hidden = hiddenPresets(rawValue)
        hidden.insert(preset)
        return encode(hidden)
    }

    public static func restoringAll() -> String {
        ""
    }
}

public struct AIRecommendationIntentDetails: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var detail: String
    public var prompt: String?

    public init(id: String, title: String, detail: String, prompt: String?) {
        self.id = id
        self.title = title
        self.detail = detail
        self.prompt = prompt
    }
}

public extension AIRecommendationIntentPreset {
    var intentDetails: AIRecommendationIntentDetails {
        AIRecommendationIntentDetails(
            id: selectionID,
            title: localizedTitle,
            detail: localizedDetail,
            prompt: semanticIntent
        )
    }
}

public extension AICustomRecommendationIntent {
    var selectionID: String {
        "custom:\(id.uuidString)"
    }

    var intentDetails: AIRecommendationIntentDetails {
        AIRecommendationIntentDetails(
            id: selectionID,
            title: title,
            detail: prompt,
            prompt: prompt
        )
    }
}

public struct AICustomRecommendationIntent: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var prompt: String

    public init(id: UUID = UUID(), title: String, prompt: String) {
        self.id = id
        self.title = title
        self.prompt = prompt
    }
}

public enum AIRecommendationIntentStoragePolicy {
    public static let storageKey = "primuse.ai.recommendationIntents.v1"
    public static let maximumCustomIntents = 12
    public static let maximumTitleLength = 24
    /// 交给内置 AI 时提示词最多这么长（服务端按这个收）。
    public static let maximumPromptLength = 160
    /// 用自己的 AI 服务时放开到这么长；存下来的也按这个上限，交给内置 AI 时再截到 `maximumPromptLength`。
    public static let maximumCustomProviderPromptLength = AIRecommendationRequest.maximumIntentLength

    public static func maximumPromptLength(usesBuiltInAI: Bool) -> Int {
        usesBuiltInAI ? maximumPromptLength : maximumCustomProviderPromptLength
    }

    public static func decode(_ rawValue: String) -> [AICustomRecommendationIntent] {
        guard let data = rawValue.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(
                [AICustomRecommendationIntent].self,
                from: data
              ) else { return [] }
        return normalized(decoded)
    }

    public static func encode(_ intents: [AICustomRecommendationIntent]) -> String {
        guard let data = try? JSONEncoder().encode(normalized(intents)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func makeIntent(
        id: UUID = UUID(),
        title: String,
        prompt: String
    ) -> AICustomRecommendationIntent? {
        let title = clean(title, limit: maximumTitleLength)
        let prompt = clean(prompt, limit: maximumCustomProviderPromptLength)
        guard !title.isEmpty, !prompt.isEmpty else { return nil }
        return AICustomRecommendationIntent(id: id, title: title, prompt: prompt)
    }

    private static func normalized(
        _ intents: [AICustomRecommendationIntent]
    ) -> [AICustomRecommendationIntent] {
        var seenIDs = Set<UUID>()
        var seenTitles = Set<String>()
        var output: [AICustomRecommendationIntent] = []
        for intent in intents {
            guard seenIDs.insert(intent.id).inserted,
                  let value = makeIntent(
                    id: intent.id,
                    title: intent.title,
                    prompt: intent.prompt
                  ) else { continue }
            guard seenTitles.insert(titleKey(value.title)).inserted else { continue }
            output.append(value)
            if output.count == maximumCustomIntents { break }
        }
        return output
    }

    /// 改一条自定义方向,位置和 id 不变。名字或提示词清空、名字和别的自定义方向撞了时为 nil。
    public static func updating(
        id: UUID,
        title: String,
        prompt: String,
        in intents: [AICustomRecommendationIntent]
    ) -> [AICustomRecommendationIntent]? {
        guard let index = intents.firstIndex(where: { $0.id == id }),
              let updated = makeIntent(id: id, title: title, prompt: prompt) else { return nil }
        let key = titleKey(updated.title)
        guard !intents.contains(where: { $0.id != id && titleKey($0.title) == key }) else { return nil }
        var output = intents
        output[index] = updated
        return output
    }

    static func titleKey(_ title: String) -> String {
        title.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    static func clean(_ rawValue: String, limit: Int) -> String {
        let value = rawValue
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(value.prefix(limit))
    }
}

/// 用户改过的内置选歌方向:只记和内置不同的字段,没改的跟着内置走(换系统语言照样翻译)。
public struct AIRecommendationIntentPresetOverride: Codable, Hashable, Sendable {
    public var title: String?
    public var prompt: String?

    public init(title: String? = nil, prompt: String? = nil) {
        self.title = title
        self.prompt = prompt
    }

    public var isEmpty: Bool { title == nil && prompt == nil }
}

public enum AIRecommendationIntentPresetOverridePolicy {
    public static let storageKey = "primuse.ai.recommendationIntent.presetOverrides.v1"

    /// 按内置方向的 rawValue 存;认不出的键(更新版本加的方向)原样留着。
    public static func decode(_ rawValue: String) -> [String: AIRecommendationIntentPresetOverride] {
        guard let data = rawValue.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(
                [String: AIRecommendationIntentPresetOverride].self,
                from: data
              ) else { return [:] }
        return decoded.compactMapValues(normalized)
    }

    public static func encode(_ overrides: [String: AIRecommendationIntentPresetOverride]) -> String {
        let kept = overrides.compactMapValues(normalized)
        guard !kept.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(kept) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func override(
        for preset: AIRecommendationIntentPreset,
        in rawValue: String
    ) -> AIRecommendationIntentPresetOverride? {
        decode(rawValue)[preset.rawValue]
    }

    /// 改写一个内置方向。和内置相同或留空的字段不记,两项都和内置一样时删掉这一条。
    public static func setting(
        _ preset: AIRecommendationIntentPreset,
        title: String,
        prompt: String,
        in rawValue: String
    ) -> String {
        var overrides = decode(rawValue)
        guard preset != .balanced else { return encode(overrides) }
        let title = AIRecommendationIntentStoragePolicy.clean(
            title,
            limit: AIRecommendationIntentStoragePolicy.maximumTitleLength
        )
        let prompt = AIRecommendationIntentStoragePolicy.clean(
            prompt,
            limit: AIRecommendationIntentStoragePolicy.maximumCustomProviderPromptLength
        )
        let value = AIRecommendationIntentPresetOverride(
            title: title.isEmpty || title == preset.localizedTitle ? nil : title,
            prompt: prompt.isEmpty || prompt == preset.semanticIntent ? nil : prompt
        )
        overrides[preset.rawValue] = value.isEmpty ? nil : value
        return encode(overrides)
    }

    public static func removing(_ preset: AIRecommendationIntentPreset, in rawValue: String) -> String {
        var overrides = decode(rawValue)
        overrides[preset.rawValue] = nil
        return encode(overrides)
    }

    private static func normalized(
        _ value: AIRecommendationIntentPresetOverride
    ) -> AIRecommendationIntentPresetOverride? {
        let title = value.title.map {
            AIRecommendationIntentStoragePolicy.clean($0, limit: AIRecommendationIntentStoragePolicy.maximumTitleLength)
        }
        let prompt = value.prompt.map {
            AIRecommendationIntentStoragePolicy.clean(
                $0,
                limit: AIRecommendationIntentStoragePolicy.maximumCustomProviderPromptLength
            )
        }
        let output = AIRecommendationIntentPresetOverride(
            title: title?.isEmpty == false ? title : nil,
            prompt: prompt?.isEmpty == false ? prompt : nil
        )
        return output.isEmpty ? nil : output
    }
}

/// 推荐页上能选的一个选歌方向:「无额外方向」、内置方向(含用户的改写)或自定义方向。
public struct AIRecommendationIntentOption: Identifiable, Hashable, Sendable {
    public enum Source: Hashable, Sendable {
        /// 「无额外方向」。
        case defaultSelection
        case preset(AIRecommendationIntentPreset)
        case custom(UUID)
    }

    public var id: String
    public var source: Source
    public var title: String
    /// 列表里的第二行:内置方向没改提示词时是内置说明,改过的和自定义的就是提示词本身。
    public var detail: String
    /// 交给智能服务的提示词;「无额外方向」为 nil。
    public var prompt: String?
    /// 内置方向被改过名字或提示词。
    public var isModifiedPreset: Bool

    public init(
        id: String,
        source: Source,
        title: String,
        detail: String,
        prompt: String?,
        isModifiedPreset: Bool = false
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.detail = detail
        self.prompt = prompt
        self.isModifiedPreset = isModifiedPreset
    }
}

/// 三份存储(自定义方向、隐藏的内置方向、内置方向的改写)合成推荐页上的方向列表。手机、Mac、电视共用。
public enum AIRecommendationIntentCatalog {
    public static func options(
        customRawValue: String,
        hiddenPresetsRawValue: String,
        presetOverridesRawValue: String
    ) -> [AIRecommendationIntentOption] {
        let balanced = AIRecommendationIntentPreset.balanced
        var options = [
            AIRecommendationIntentOption(
                id: balanced.selectionID,
                source: .defaultSelection,
                title: balanced.localizedTitle,
                detail: balanced.localizedDetail,
                prompt: nil
            ),
        ]
        let overrides = AIRecommendationIntentPresetOverridePolicy.decode(presetOverridesRawValue)
        for preset in AIRecommendationIntentPresetVisibilityPolicy.visiblePresets(hiddenPresetsRawValue) {
            let override = overrides[preset.rawValue]
            options.append(AIRecommendationIntentOption(
                id: preset.selectionID,
                source: .preset(preset),
                title: override?.title ?? preset.localizedTitle,
                detail: override?.prompt ?? preset.localizedDetail,
                prompt: override?.prompt ?? preset.semanticIntent,
                isModifiedPreset: override != nil
            ))
        }
        for intent in AIRecommendationIntentStoragePolicy.decode(customRawValue) {
            options.append(AIRecommendationIntentOption(
                id: intent.selectionID,
                source: .custom(intent.id),
                title: intent.title,
                detail: intent.prompt,
                prompt: intent.prompt
            ))
        }
        return options
    }

    /// 名字和列表里别的方向撞了(不分大小写和变音符号)。`excludingID` 是正在改的那一条。
    public static func hasTitleConflict(
        _ title: String,
        excludingID: String?,
        in options: [AIRecommendationIntentOption]
    ) -> Bool {
        let key = AIRecommendationIntentStoragePolicy.titleKey(
            AIRecommendationIntentStoragePolicy.clean(
                title,
                limit: AIRecommendationIntentStoragePolicy.maximumTitleLength
            )
        )
        guard !key.isEmpty else { return false }
        return options.contains {
            $0.id != excludingID && AIRecommendationIntentStoragePolicy.titleKey($0.title) == key
        }
    }
}

/// 资料库「智能推荐」里一个场景自己的设置:每次加载几首、多久重新问一次智能服务、要不要推荐 MV。
public struct AIRecommendationSceneSettings: Codable, Hashable, Sendable {
    public static let songCountChoices = [12, 20, 30]
    public static let defaultSongCount = 12
    public static let `default` = AIRecommendationSceneSettings()
    /// 场景能单独选的刷新档位;「跟随默认」(nil)之外不再给「自动」,免得两种默认叫法并存。
    public static let refreshIntervalChoices: [AIRecommendationRefreshInterval] = [
        .realtime, .hourly, .sixHours, .daily,
    ]

    /// 每次加载(含「加载更多」)要几首。
    public var songCount: Int
    /// nil:跟随「智能」设置里的刷新频率。
    public var refreshInterval: AIRecommendationRefreshInterval?
    public var showsMusicVideos: Bool

    public init(
        songCount: Int = AIRecommendationSceneSettings.defaultSongCount,
        refreshInterval: AIRecommendationRefreshInterval? = nil,
        showsMusicVideos: Bool = true
    ) {
        self.songCount = Self.clampedSongCount(songCount)
        self.refreshInterval = refreshInterval == .automatic ? nil : refreshInterval
        self.showsMusicVideos = showsMusicVideos
    }

    private enum CodingKeys: String, CodingKey {
        case songCount, refreshInterval, showsMusicVideos
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let songCount = (try? container.decodeIfPresent(Int.self, forKey: .songCount)) ?? nil
        let interval = ((try? container.decodeIfPresent(String.self, forKey: .refreshInterval)) ?? nil)
            .flatMap(AIRecommendationRefreshInterval.init(rawValue:))
        let showsMusicVideos = (try? container.decodeIfPresent(Bool.self, forKey: .showsMusicVideos)) ?? nil
        self.init(
            songCount: songCount ?? Self.defaultSongCount,
            refreshInterval: interval,
            showsMusicVideos: showsMusicVideos ?? true
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(songCount, forKey: .songCount)
        try container.encodeIfPresent(refreshInterval?.rawValue, forKey: .refreshInterval)
        try container.encode(showsMusicVideos, forKey: .showsMusicVideos)
    }

    /// 本地先算出的候选池:够翻两三页,最多是一次请求收得下的候选数。
    public var candidatePoolSize: Int {
        min(AIRecommendationRequest.maximumCandidates, max(36, songCount * 3))
    }

    /// 智能服务至少要给回几首才算这一页完整(约八成)。
    public var minimumResults: Int {
        max(1, (songCount * 4 + 4) / 5)
    }

    private static func clampedSongCount(_ value: Int) -> Int {
        min(max(1, value), AIRecommendationRequest.maximumSongSelections)
    }
}

/// 资料库「智能推荐」的场景:哪些显示在推荐页上,以及各场景自己的设置。
public struct AIRecommendationSceneConfiguration: Codable, Hashable, Sendable {
    /// 关掉的场景(rawValue);认不出的(更新版本加的场景)原样留着。
    public private(set) var hiddenScenes: [String]
    public private(set) var sceneSettings: [String: AIRecommendationSceneSettings]

    public init(
        hiddenScenes: [String] = [],
        sceneSettings: [String: AIRecommendationSceneSettings] = [:]
    ) {
        self.hiddenScenes = []
        self.sceneSettings = [:]
        for raw in hiddenScenes where !self.hiddenScenes.contains(raw) {
            self.hiddenScenes.append(raw)
        }
        for (raw, settings) in sceneSettings where settings != .default {
            self.sceneSettings[raw] = settings
        }
        normalizeHiddenScenes()
    }

    private enum CodingKeys: String, CodingKey {
        case hiddenScenes, sceneSettings
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            hiddenScenes: ((try? container.decodeIfPresent([String].self, forKey: .hiddenScenes)) ?? nil) ?? [],
            sceneSettings: ((try? container.decodeIfPresent(
                [String: AIRecommendationSceneSettings].self,
                forKey: .sceneSettings
            )) ?? nil) ?? [:]
        )
    }

    public var isDefault: Bool { hiddenScenes.isEmpty && sceneSettings.isEmpty }

    public func settings(for scene: AIRecommendationScene) -> AIRecommendationSceneSettings {
        sceneSettings[scene.rawValue] ?? .default
    }

    public mutating func setSettings(
        _ settings: AIRecommendationSceneSettings,
        for scene: AIRecommendationScene
    ) {
        sceneSettings[scene.rawValue] = settings == .default ? nil : settings
    }

    public func isVisible(_ scene: AIRecommendationScene) -> Bool {
        !hiddenScenes.contains(scene.rawValue)
    }

    /// 推荐页上排出来的场景,至少一个。
    public var visibleScenes: [AIRecommendationScene] {
        let visible = AIRecommendationScene.allCases.filter { isVisible($0) }
        return visible.isEmpty ? AIRecommendationScene.allCases : visible
    }

    /// 最后一个还显示的场景不能关。
    public func canHide(_ scene: AIRecommendationScene) -> Bool {
        isVisible(scene) && visibleScenes.count > 1
    }

    public mutating func setVisible(_ visible: Bool, for scene: AIRecommendationScene) {
        if visible {
            hiddenScenes.removeAll { $0 == scene.rawValue }
        } else if canHide(scene) {
            hiddenScenes.append(scene.rawValue)
            normalizeHiddenScenes()
        }
    }

    /// 选中的场景被关掉了就换成第一个还显示的。
    public func resolvedSelection(_ scene: AIRecommendationScene) -> AIRecommendationScene {
        isVisible(scene) ? scene : visibleScenes[0]
    }

    /// 已知场景按内置顺序在前,认不出的留在后面;全部已知场景都关掉时一个也不算关。
    private mutating func normalizeHiddenScenes() {
        let known = AIRecommendationScene.allCases.map(\.rawValue)
        let hidden = hiddenScenes
        var ordered = known.filter { hidden.contains($0) }
        if ordered.count == known.count { ordered = [] }
        hiddenScenes = ordered + hidden.filter { !known.contains($0) }
    }
}

public enum AIRecommendationSceneConfigurationPolicy {
    public static let storageKey = "primuse.ai.recommendationScenes.v1"

    public static func decode(_ rawValue: String) -> AIRecommendationSceneConfiguration {
        guard let data = rawValue.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(AIRecommendationSceneConfiguration.self, from: data)
        else { return AIRecommendationSceneConfiguration() }
        return decoded
    }

    /// 全是默认时存空串。
    public static func encode(_ configuration: AIRecommendationSceneConfiguration) -> String {
        guard !configuration.isDefault else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(configuration) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

public enum AIRecommendationSceneResolver {
    public static func resolved(
        _ scene: AIRecommendationScene,
        at date: Date = Date(),
        calendar: Calendar = .current
    ) -> AIRecommendationScene {
        guard scene == .automatic else { return scene }
        let hour = calendar.component(.hour, from: date)
        let weekday = calendar.component(.weekday, from: date)
        let isWeekday = (2...6).contains(weekday)
        if hour >= 22 || hour < 6 { return .bedtime }
        if isWeekday, (6..<10).contains(hour) || (17..<20).contains(hour) {
            return .driving
        }
        if isWeekday, (10..<17).contains(hour) { return .focus }
        return .relaxation
    }
}

public struct AIRecommendationPreference: Codable, Hashable, Sendable {
    public var title: String
    public var artist: String
    public var genre: String?
    public var playCount: Int

    public init(title: String, artist: String, genre: String? = nil, playCount: Int) {
        self.title = title
        self.artist = artist
        self.genre = genre
        self.playCount = playCount
    }
}

public struct AIRecommendationCandidate: Identifiable, Codable, Hashable, Sendable {
    public var songID: String
    public var title: String
    public var artist: String
    public var genre: String?
    public var year: Int?
    public var durationSeconds: Int

    public var id: String { songID }

    public init(
        songID: String,
        title: String,
        artist: String,
        genre: String? = nil,
        year: Int? = nil,
        durationSeconds: Int = 0
    ) {
        self.songID = songID
        self.title = title
        self.artist = artist
        self.genre = genre
        self.year = year
        self.durationSeconds = durationSeconds
    }
}

/// 推荐以什么为单位:单曲、整张专辑,或开头几张专辑、其余单曲的混排。
public enum AIRecommendationUnit: String, Codable, CaseIterable, Hashable, Sendable {
    case songs
    case albums
    case mixed

    public static let storageKey = "primuse.ai.recommendationUnit.v1"
    public static let defaultUnit: AIRecommendationUnit = .mixed

    /// 存着的设置;没存过或认不出时是默认的混合。
    public static func stored(_ rawValue: String?) -> AIRecommendationUnit {
        rawValue.flatMap(AIRecommendationUnit.init(rawValue:)) ?? defaultUnit
    }

    /// 首页「为你推荐」开头放几张专辑卡。
    public var albumSlotCount: Int {
        switch self {
        case .songs: 0
        case .albums: 6
        case .mixed: 2
        }
    }

    public var includesSongs: Bool { self != .albums }
    public var includesAlbums: Bool { self != .songs }
}

public enum AIRecommendationItemKind: String, Codable, Hashable, Sendable {
    case song
    case album
}

/// 一整张专辑候选。候选由本地 `AlbumRecommender` 挑出(CUE 分轨的整张也算一张),
/// 智能服务只在其中重排、写理由。
public struct AIRecommendationAlbumCandidate: Identifiable, Codable, Hashable, Sendable {
    /// 专辑在曲库里的标识,原样带回,播放时按它找整张专辑的曲目。
    public var albumKey: String
    public var title: String
    public var artist: String
    public var genre: String?
    public var year: Int?
    public var trackCount: Int
    public var durationSeconds: Int

    public var id: String { albumKey }

    public init(
        albumKey: String,
        title: String,
        artist: String,
        genre: String? = nil,
        year: Int? = nil,
        trackCount: Int,
        durationSeconds: Int = 0
    ) {
        self.albumKey = albumKey
        self.title = title
        self.artist = artist
        self.genre = genre
        self.year = year
        self.trackCount = trackCount
        self.durationSeconds = durationSeconds
    }
}

public struct AIRecommendationRequest: Hashable, Sendable {
    /// 新版内置 AI 一次收 100 首候选、最多挑 30 首;旧版服务只用前 36 首、最多 12 首,
    /// 多送的被它截掉,照样能答。首页、资料库、电视仍按各自的 36 首 / 12 首请求。
    public static let maximumCandidates = 100
    /// 提示词（`intent`）上限：自己的 AI 服务放开到这么长；内置 AI 只收 `maximumBuiltInIntentLength`，
    /// 发给它之前再截（`builtInIntent`）。
    public static let maximumIntentLength = 2_000
    public static let maximumBuiltInIntentLength = 160

    /// 交给内置 AI 的那份提示词。
    public var builtInIntent: String? {
        intent.map { String($0.prefix(Self.maximumBuiltInIntentLength)) }
    }
    public static let maximumSongSelections = 30
    public static let maximumAlbumCandidates = 12
    public static let maximumAlbumSelections = 6

    public var scene: AIRecommendationScene
    public var intent: String?
    public var languageCode: String?
    public var preferences: [AIRecommendationPreference]
    public var candidates: [AIRecommendationCandidate]
    public var maximumResults: Int
    public var minimumResults: Int
    public var unit: AIRecommendationUnit
    /// 只在 `unit` 含专辑时保留。
    public var albumCandidates: [AIRecommendationAlbumCandidate]
    /// 最多挑几张专辑;没有专辑候选时是 0。
    public var maximumAlbumResults: Int

    public init(
        scene: AIRecommendationScene,
        intent: String? = nil,
        languageCode: String? = nil,
        preferences: [AIRecommendationPreference],
        candidates: [AIRecommendationCandidate],
        maximumResults: Int = 12,
        minimumResults: Int = 10,
        unit: AIRecommendationUnit = .songs,
        albumCandidates: [AIRecommendationAlbumCandidate] = [],
        maximumAlbumResults: Int? = nil
    ) {
        self.scene = scene
        let normalizedIntent = intent?
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedIntent, !normalizedIntent.isEmpty {
            self.intent = String(normalizedIntent.prefix(Self.maximumIntentLength))
        } else {
            self.intent = nil
        }
        self.languageCode = languageCode
        self.preferences = Array(preferences.prefix(12))
        self.candidates = Array(candidates.prefix(Self.maximumCandidates))
        let availableResultCount = max(1, self.candidates.count)
        self.maximumResults = max(1, min(min(maximumResults, Self.maximumSongSelections), availableResultCount))
        self.minimumResults = max(1, min(minimumResults, self.maximumResults))
        self.unit = unit
        var seenAlbumKeys = Set<String>()
        let albums = unit.includesAlbums
            ? albumCandidates.filter {
                !$0.albumKey.isEmpty && seenAlbumKeys.insert($0.albumKey).inserted
            }
            : []
        self.albumCandidates = Array(albums.prefix(Self.maximumAlbumCandidates))
        if self.albumCandidates.isEmpty {
            self.maximumAlbumResults = 0
        } else {
            self.maximumAlbumResults = max(1, min(
                maximumAlbumResults ?? unit.albumSlotCount,
                Self.maximumAlbumSelections,
                self.albumCandidates.count
            ))
        }
    }
}

public struct AIRecommendationSelection: Codable, Hashable, Sendable {
    public var kind: AIRecommendationItemKind
    /// 单曲的标识;专辑时为空。
    public var songID: String
    /// 整张专辑的标识;单曲时为 nil。
    public var albumKey: String?
    public var reason: String

    public init(songID: String, reason: String) {
        self.kind = .song
        self.songID = songID
        self.albumKey = nil
        self.reason = reason
    }

    public init(albumKey: String, reason: String) {
        self.kind = .album
        self.songID = ""
        self.albumKey = albumKey
        self.reason = reason
    }

    /// 单曲与专辑共用一套去重键,彼此不会撞上。
    public var itemID: String {
        kind == .album ? "album:" + (albumKey ?? "") : songID
    }

    private enum CodingKeys: String, CodingKey { case kind, songID, albumKey, reason }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decodeIfPresent(AIRecommendationItemKind.self, forKey: .kind) ?? .song
        songID = try container.decodeIfPresent(String.self, forKey: .songID) ?? ""
        albumKey = try container.decodeIfPresent(String.self, forKey: .albumKey)
        reason = try container.decode(String.self, forKey: .reason)
    }
}

public struct AIRecommendationPlan: Codable, Hashable, Sendable {
    public var summary: String
    public var selections: [AIRecommendationSelection]
    public var isPartial: Bool

    public init(
        summary: String = "",
        selections: [AIRecommendationSelection] = [],
        isPartial: Bool = false
    ) {
        self.summary = summary
        self.selections = selections
        self.isPartial = isPartial
    }

    private enum CodingKeys: String, CodingKey { case summary, selections, isPartial }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        selections = try container.decode([AIRecommendationSelection].self, forKey: .selections)
        isPartial = try container.decodeIfPresent(Bool.self, forKey: .isPartial) ?? false
    }

    public func normalized(for request: AIRecommendationRequest) -> AIRecommendationPlan {
        let allowedIDs = Set(request.candidates.map(\.songID))
        let allowedAlbumKeys = Set(request.albumCandidates.map(\.albumKey))
        var seen = Set<String>()
        var songCount = 0
        var albumCount = 0
        var limitedSelections: [AIRecommendationSelection] = []
        for selection in selections {
            switch selection.kind {
            case .song:
                guard allowedIDs.contains(selection.songID),
                      seen.insert(selection.itemID).inserted else { continue }
            case .album:
                guard let albumKey = selection.albumKey,
                      allowedAlbumKeys.contains(albumKey),
                      seen.insert(selection.itemID).inserted else { continue }
            }
            let reason = selection.reason
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            guard !reason.isEmpty else { continue }
            let boundedReason = AIOutputLanguage.filtered(String(reason.prefix(120)), languageCode: request.languageCode)
            switch selection.kind {
            case .song:
                guard songCount < request.maximumResults else { continue }
                songCount += 1
                limitedSelections.append(
                    AIRecommendationSelection(songID: selection.songID, reason: boundedReason)
                )
            case .album:
                guard albumCount < request.maximumAlbumResults,
                      let albumKey = selection.albumKey else { continue }
                albumCount += 1
                limitedSelections.append(
                    AIRecommendationSelection(albumKey: albumKey, reason: boundedReason)
                )
            }
        }
        // Quantity and variety guide ranking; they must not discard valid,
        // already playable selections when a response is incomplete. An
        // albums-only answer is judged by the service's own flag: a service
        // that predates albums answers with songs only.
        let tooFewSongs = request.unit.includesSongs && songCount < request.minimumResults
        return AIRecommendationPlan(
            summary: AIOutputLanguage.filtered(String(
                summary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180)
            ), languageCode: request.languageCode),
            selections: limitedSelections,
            isPartial: isPartial || tooFewSongs
        )
    }

    public var songSelections: [AIRecommendationSelection] {
        selections.filter { $0.kind == .song }
    }

    public var albumSelections: [AIRecommendationSelection] {
        selections.filter { $0.kind == .album }
    }
}

/// 智能推荐多久重新问一次服务。间隔之内同一处推荐沿用上次的结果(按这次的候选过滤),
/// 放了几首歌、重开 App、来回切页面都不再问。
public enum AIRecommendationRefreshInterval: String, Codable, CaseIterable, Hashable, Sendable {
    /// 用内置 AI 时按 `builtInAutomaticInterval`,用自己的服务时实时。
    case automatic
    /// 候选一变就重新问;同一份候选仍只问一次。
    case realtime
    case hourly
    case sixHours
    case daily

    public static let storageKey = "primuse.ai.recommendationRefreshInterval.v1"
    public static let defaultInterval: AIRecommendationRefreshInterval = .automatic
    public static let builtInAutomaticInterval: AIRecommendationRefreshInterval = .sixHours

    /// 存着的设置;没存过或认不出时是自动。
    public static func stored(_ rawValue: String?) -> AIRecommendationRefreshInterval {
        rawValue.flatMap(AIRecommendationRefreshInterval.init(rawValue:)) ?? defaultInterval
    }

    /// 自动换算成实际的档位;其余原样。
    public func resolved(usesBuiltIn: Bool) -> AIRecommendationRefreshInterval {
        guard self == .automatic else { return self }
        return usesBuiltIn ? Self.builtInAutomaticInterval : .realtime
    }

    /// 结果按时间沿用多久;nil 是不按时间沿用(实时)。
    public var reuseWindow: TimeInterval? {
        switch self {
        case .automatic, .realtime: nil
        case .hourly: 60 * 60
        case .sixHours: 6 * 60 * 60
        case .daily: 24 * 60 * 60
        }
    }
}

/// 哪一处的智能推荐。各处候选条数和意图不同,结果分开沿用。
public enum AIRecommendationSurface: String, Codable, Hashable, Sendable {
    case home
    case library
    case tvHome
    case tvLibrary
}

/// 某一处推荐上一次问到的结果,以及是谁、什么时候给的。
public struct AIRecommendationReuseEntry: Codable, Hashable, Sendable {
    public var plan: AIRecommendationPlan
    public var providerName: String
    public var fallbackDepth: Int
    /// 给出结果的服务;它不再参与推荐时这份结果就不沿用。
    public var route: String
    /// 问的时候按时段换算出的场景。
    public var scene: AIRecommendationScene
    public var createdAt: Date

    public init(
        plan: AIRecommendationPlan,
        providerName: String,
        fallbackDepth: Int,
        route: String,
        scene: AIRecommendationScene,
        createdAt: Date
    ) {
        self.plan = plan
        self.providerName = providerName
        self.fallbackDepth = fallbackDepth
        self.route = route
        self.scene = scene
        self.createdAt = createdAt
    }
}

public enum AIRecommendationReusePolicy {
    public static let maximumEntries = 16
    /// 时钟往回拨超过这么多,就当结果已经过期。
    public static let clockSkewTolerance: TimeInterval = 5 * 60

    /// 同一处、同样的选择共用一份结果:用户选的场景(不是按时段换算后的)、意图、单位、语言。
    /// 候选和听歌偏好不在里面 —— 它们随每次播放变化,正是刷新间隔里要忽略的部分。
    public static func slotKey(
        surface: AIRecommendationSurface,
        sceneSelection: AIRecommendationScene,
        request: AIRecommendationRequest
    ) -> String {
        var parts = [
            surface.rawValue,
            sceneSelection.rawValue,
            request.unit.rawValue,
            request.languageCode ?? "",
            request.intent ?? "",
        ]
        // 资料库的场景可以一次要 20、30 首:按条数分开记,调多以后不拿少的那份顶替。
        // 12 首及以下(首页、电视与默认设置)不加,原有的结果照旧沿用。
        if request.maximumResults > AIRecommendationSceneSettings.defaultSongCount {
            parts.append("n\(request.maximumResults)")
        }
        return parts.joined(separator: "\u{1F}")
    }

    public static func isFresh(
        _ entry: AIRecommendationReuseEntry,
        interval: AIRecommendationRefreshInterval,
        now: Date
    ) -> Bool {
        guard let window = interval.reuseWindow else { return false }
        let age = now.timeIntervalSince(entry.createdAt)
        return age >= -clockSkewTolerance && age < window
    }

    /// 能沿用时给出按这次候选过滤后的结果;过期、换了服务,或挑中的已全不在候选里时为 nil。
    /// 过滤后变少不算不完整:是否完整只看当初那份。
    public static func reusablePlan(
        _ entry: AIRecommendationReuseEntry,
        for request: AIRecommendationRequest,
        routes: Set<String>,
        interval: AIRecommendationRefreshInterval,
        now: Date
    ) -> AIRecommendationPlan? {
        guard routes.contains(entry.route),
              isFresh(entry, interval: interval, now: now) else { return nil }
        let adapted = entry.plan.normalized(for: request)
        guard !adapted.selections.isEmpty else { return nil }
        return AIRecommendationPlan(
            summary: adapted.summary,
            selections: adapted.selections,
            isPartial: entry.plan.isPartial
        )
    }

    /// 记下一份新结果,只留最近的 `maximumEntries` 处。没挑出东西的不记。
    public static func storing(
        _ entry: AIRecommendationReuseEntry,
        for slot: String,
        in entries: [String: AIRecommendationReuseEntry]
    ) -> [String: AIRecommendationReuseEntry] {
        guard !entry.plan.selections.isEmpty else { return entries }
        var updated = entries
        updated[slot] = entry
        if updated.count > maximumEntries {
            let kept = updated.sorted { $0.value.createdAt > $1.value.createdAt }
                .prefix(maximumEntries)
            updated = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        return updated
    }
}

public enum AIRecommendationStreamEvent: Hashable, Sendable {
    case reset
    case selection(AIRecommendationSelection)
    case completed(AIRecommendationPlan)
}

public enum AILyricsTranslationStreamEvent: Equatable, Sendable {
    case reset
    case translation(id: String, text: String)
    case completed([String: String])
}

public struct AIRecommendationRefreshState: Hashable, Sendable {
    public var contentRevision: String
    public var isSceneActive: Bool

    public init(contentRevision: String, isSceneActive: Bool) {
        self.contentRevision = contentRevision
        self.isSceneActive = isSceneActive
    }

    public var shouldRefresh: Bool {
        isSceneActive
    }
}

public struct AISemanticLibraryMatchCandidate: Equatable, Sendable {
    public var songID: String
    public var title: String
    public var score: Int
    public var relatedConcept: String
    public var conceptOrder: Int

    public init(
        songID: String,
        title: String,
        score: Int,
        relatedConcept: String,
        conceptOrder: Int
    ) {
        self.songID = songID
        self.title = title
        self.score = score
        self.relatedConcept = relatedConcept
        self.conceptOrder = conceptOrder
    }
}

public enum AISemanticLibraryAggregationPolicy {
    public static func concepts(
        from plan: AISemanticSearchPlan,
        limit: Int = 8
    ) -> [String] {
        guard limit > 0 else { return [] }
        var concepts: [String] = []
        var keys = Set<String>()
        for rawValue in plan.expandedTerms + plan.themes + plan.moods {
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = value.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            guard !value.isEmpty, keys.insert(key).inserted else { continue }
            concepts.append(value)
            if concepts.count == limit { break }
        }
        return concepts
    }

    public static func rankedMatches(
        _ candidates: [AISemanticLibraryMatchCandidate],
        limit: Int = 30
    ) -> [AISemanticLibraryMatchCandidate] {
        guard limit > 0 else { return [] }
        var bestBySongID: [String: AISemanticLibraryMatchCandidate] = [:]
        for candidate in candidates where !candidate.songID.isEmpty {
            guard let current = bestBySongID[candidate.songID] else {
                bestBySongID[candidate.songID] = candidate
                continue
            }
            if candidate.score > current.score
                || (candidate.score == current.score
                    && candidate.conceptOrder < current.conceptOrder) {
                bestBySongID[candidate.songID] = candidate
            }
        }

        let titleLocale = Locale(identifier: "en_US_POSIX")
        return Array(bestBySongID.values.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let titleOrder = lhs.title.compare(
                rhs.title,
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: titleLocale
            )
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return lhs.songID < rhs.songID
        }.prefix(limit))
    }
}

public struct LibrarySearchComposition: Equatable, Sendable {
    public var primaryResultIDs: [String]
    public var intelligentSupplementIDs: [String]

    public init(primaryResultIDs: [String], intelligentSupplementIDs: [String]) {
        self.primaryResultIDs = primaryResultIDs
        self.intelligentSupplementIDs = intelligentSupplementIDs
    }
}

/// Keeps deterministic keyword matches as the complete primary result set and
/// treats semantic matches as an optional, deduplicated supplement.
public enum LibrarySearchCompositionPolicy {
    public static func compose(
        primaryResultIDs: [String],
        intelligentResultIDs: [String]?,
        intelligentAvailable: Bool,
        supplementLimit: Int = 30
    ) -> LibrarySearchComposition {
        var seenPrimary = Set<String>()
        let primary = primaryResultIDs.filter {
            !$0.isEmpty && seenPrimary.insert($0).inserted
        }
        guard intelligentAvailable,
              supplementLimit > 0,
              let intelligentResultIDs else {
            return LibrarySearchComposition(
                primaryResultIDs: primary,
                intelligentSupplementIDs: []
            )
        }

        var seen = seenPrimary
        var supplement: [String] = []
        supplement.reserveCapacity(min(supplementLimit, intelligentResultIDs.count))
        for id in intelligentResultIDs where !id.isEmpty && seen.insert(id).inserted {
            supplement.append(id)
            if supplement.count == supplementLimit { break }
        }
        return LibrarySearchComposition(
            primaryResultIDs: primary,
            intelligentSupplementIDs: supplement
        )
    }
}

public struct AIEmbeddingRequest: Equatable, Sendable {
    public var texts: [String]
    public var dimensions: Int?

    public init(texts: [String], dimensions: Int? = nil) {
        self.texts = texts
        self.dimensions = dimensions
    }
}

public struct AIAudioTranscriptionRequest: Equatable, Sendable {
    public var audioFileURL: URL
    public var mimeType: String
    public var displayName: String
    public var languageCodes: [String]
    public var customVocabulary: [String]

    public init(
        audioFileURL: URL,
        mimeType: String,
        displayName: String,
        languageCodes: [String] = [],
        customVocabulary: [String] = []
    ) {
        self.audioFileURL = audioFileURL
        self.mimeType = mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = String(
            displayName
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(120)
        )
        self.languageCodes = Array(languageCodes.lazy.compactMap { rawValue in
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : String(value.prefix(24))
        }.prefix(4))
        var seenVocabulary = Set<String>()
        var sanitizedVocabulary: [String] = []
        sanitizedVocabulary.reserveCapacity(min(customVocabulary.count, 100))
        for rawValue in customVocabulary {
            guard sanitizedVocabulary.count < 100 else { break }
            let value = rawValue
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .split(whereSeparator: \Character.isWhitespace)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let boundedValue = String(value.prefix(100))
            let normalized = boundedValue.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            guard !boundedValue.isEmpty, seenVocabulary.insert(normalized).inserted else {
                continue
            }
            sanitizedVocabulary.append(boundedValue)
        }
        self.customVocabulary = sanitizedVocabulary
    }
}

public struct AIAudioTranscriptionWord: Codable, Equatable, Sendable {
    public var text: String
    public var startTime: TimeInterval
    public var endTime: TimeInterval

    public init(text: String, startTime: TimeInterval, endTime: TimeInterval) {
        self.text = text
        self.startTime = max(0, startTime.isFinite ? startTime : 0)
        self.endTime = max(self.startTime, endTime.isFinite ? endTime : self.startTime)
    }
}

public struct AIAudioTranscriptionResult: Codable, Equatable, Sendable {
    public var transcript: String
    public var words: [AIAudioTranscriptionWord]

    public init(transcript: String = "", words: [AIAudioTranscriptionWord] = []) {
        self.transcript = transcript
        self.words = words
    }

    public var isEmpty: Bool {
        transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && words.isEmpty
    }
}

/// Turns provider word annotations into an editable ELRC document. The
/// grouping is deliberately deterministic so changing providers later does
/// not require rewriting the lyrics editor or playback renderer.
public enum AIAudioTranscriptionLyricsFormatter {
    public static func document(
        from result: AIAudioTranscriptionResult,
        maximumLineLength: Int = 32,
        maximumLineDuration: TimeInterval = 8
    ) -> LyricsEditorDocument {
        let words = result.words
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted {
                if $0.startTime != $1.startTime { return $0.startTime < $1.startTime }
                return $0.endTime < $1.endTime
            }
        guard !words.isEmpty else {
            let lines = result.transcript
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: .newlines)
                .flatMap(splitPlainTranscript)
                .compactMap { rawValue -> EditableLyricLine? in
                    let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    return value.isEmpty ? nil : EditableLyricLine(text: value)
                }
            return LyricsEditorDocument(lines: lines)
        }

        let lengthLimit = max(12, min(maximumLineLength, 80))
        let durationLimit = max(2, min(maximumLineDuration, 20))
        var groups: [[AIAudioTranscriptionWord]] = []
        var current: [AIAudioTranscriptionWord] = []

        func flush() {
            guard !current.isEmpty else { return }
            groups.append(current)
            current.removeAll(keepingCapacity: true)
        }

        for word in words {
            if let first = current.first, let previous = current.last {
                let candidate = joinedText(current + [word])
                let duration = word.endTime - first.startTime
                let gap = word.startTime - previous.endTime
                if candidate.count > lengthLimit || duration > durationLimit || gap > 1.2 {
                    flush()
                }
            }
            current.append(word)
            if endsSentence(word.text), joinedText(current).count >= 8 {
                flush()
            }
        }
        flush()

        let lines = groups.compactMap { group -> EditableLyricLine? in
            guard let first = group.first else { return nil }
            let pairs = Array(zip(group, normalizedTokens(group)))
            let text = pairs.map(\.1).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let syllables = pairs.indices.map { index -> LyricSyllable in
                let (word, token) = pairs[index]
                let isLast = index == pairs.count - 1
                let end = max(word.startTime, isLast ? word.endTime : pairs[index + 1].0.startTime)
                return LyricSyllable(text: token, start: word.startTime, end: end, endTiming: isLast ? .explicit : .inferred)
            }
            return EditableLyricLine(timestamp: first.startTime, text: text, syllables: syllables)
        }
        return LyricsEditorDocument(lines: lines)
    }

    private static func splitPlainTranscript(_ value: String) -> [String] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var output: [String] = []
        var current = ""
        for character in trimmed {
            current.append(character)
            if endsSentence(String(character)) || current.count >= 48 {
                output.append(current)
                current = ""
            }
        }
        if !current.isEmpty { output.append(current) }
        return output
    }

    private static func joinedText(_ words: [AIAudioTranscriptionWord]) -> String {
        normalizedTokens(words).joined()
    }

    private static func normalizedTokens(_ words: [AIAudioTranscriptionWord]) -> [String] {
        var output: [String] = []
        for word in words {
            let value = word.text
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            let needsSpace = output.last.map { previous in
                guard let previousCharacter = previous.last,
                      let nextCharacter = value.first else { return false }
                return !isCJK(previousCharacter)
                    && !isCJK(nextCharacter)
                    && !isClosingPunctuation(nextCharacter)
                    && !previousCharacter.isWhitespace
            } ?? false
            output.append((needsSpace ? " " : "") + value)
        }
        return output
    }

    private static func endsSentence(_ value: String) -> Bool {
        guard let character = value.trimmingCharacters(in: .whitespacesAndNewlines).last else {
            return false
        }
        return ".!?。！？；;".contains(character)
    }

    private static func isClosingPunctuation(_ character: Character) -> Bool {
        ",.!?:;，。！？：；、)]}）】》」』".contains(character)
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            (0x2E80...0x9FFF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
                || (0x20000...0x2FA1F).contains(scalar.value)
        }
    }
}

public struct AIEmbeddingResult: Equatable, Sendable {
    public var vectors: [[Float]]
    public var model: String

    public init(vectors: [[Float]], model: String) {
        self.vectors = vectors
        self.model = model
    }
}

public protocol MusicIntelligenceProvider: Sendable {
    var descriptor: AIProviderDescriptor { get }
    func runtimeAvailability() async -> AIProviderRuntimeAvailability
}

public protocol AISemanticSearchProviding: MusicIntelligenceProvider {
    func interpretSearch(_ request: AISemanticSearchRequest) async throws -> AISemanticSearchPlan
}

public protocol AIRecommendationProviding: MusicIntelligenceProvider {
    func recommendations(_ request: AIRecommendationRequest) async throws -> AIRecommendationPlan
}

public protocol AILyricsTranslationProviding: MusicIntelligenceProvider {
    func translateLyrics(
        _ candidates: [LyricTranslationCandidate],
        targetLanguageCode: String
    ) async throws -> [String: String]
}

public protocol AIAudioTranscriptionProviding: MusicIntelligenceProvider {
    func transcribeAudio(
        _ request: AIAudioTranscriptionRequest
    ) async throws -> AIAudioTranscriptionResult
}

public protocol AIEmbeddingProviding: MusicIntelligenceProvider {
    func embeddings(_ request: AIEmbeddingRequest) async throws -> AIEmbeddingResult
}

public enum MusicIntelligenceError: Error, Equatable, Sendable {
    case unavailable(AIProviderUnavailableReason)
    case invalidConfiguration
    case invalidResponse
    case requestFailed(statusCode: Int)
    case timedOut
}

public enum AIRecommendationQueueSyncDecision: Equatable, Sendable {
    case unchanged
    case append([String])
    case relinquish
}

/// Keeps a queue started from partial streaming recommendations in sync without
/// taking ownership back after the listener changes or reorders that queue.
public enum AIRecommendationQueueSyncPolicy {
    public static func decision(
        expectedQueueSongIDs: [String],
        actualQueueSongIDs: [String],
        desiredQueueSongIDs: [String]
    ) -> AIRecommendationQueueSyncDecision {
        guard actualQueueSongIDs == expectedQueueSongIDs else {
            return .relinquish
        }
        guard desiredQueueSongIDs.starts(with: expectedQueueSongIDs) else {
            return .relinquish
        }

        let additions = Array(desiredQueueSongIDs.dropFirst(expectedQueueSongIDs.count))
        return additions.isEmpty ? .unchanged : .append(additions)
    }
}

/// Builds a durable playback order from a recommendation surface whose
/// visible results may still be arriving. Locally ranked candidates can form
/// a fallback tail so playback remains continuous even if the view disappears
/// and cancels the presentation task, while the visible order and start index
/// retain their normal list semantics.
public enum AIRecommendationPlaybackQueuePolicy {
    public static func orderedSongIDs(
        visibleSongIDs: [String],
        fallbackSongIDs: [String],
        selectedSongID: String
    ) -> [String] {
        var seen = Set<String>()
        let visible = visibleSongIDs.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard visible.contains(selectedSongID) else {
            return []
        }

        let fallback = fallbackSongIDs.filter {
            !$0.isEmpty && seen.insert($0).inserted
        }
        return visible + fallback
    }
}

/// 一排推荐里的一张卡:整张专辑或一首歌。
public enum AIRecommendationFeedEntry: Hashable, Sendable, Identifiable {
    case album(String)
    case song(String)

    public var id: String {
        switch self {
        case .album(let albumKey): "album:" + albumKey
        case .song(let songID): "song:" + songID
        }
    }
}

/// 首页「为你推荐」怎么排:按推荐单位先放几张专辑,再放歌曲。专辑位先用智能服务
/// 挑的,它没给(服务端还不认专辑、没开智能推荐、请求失败)或给得不够时,用本地
/// `AlbumRecommender` 的结果补齐;只要整张专辑却一张完整专辑都没有时,退回歌曲,
/// 这一排不会空着。
public enum AIRecommendationFeedComposer {
    public static func compose(
        unit: AIRecommendationUnit,
        intelligentAlbumKeys: [String],
        localAlbumKeys: [String],
        songIDs: [String],
        albumSlots: Int? = nil
    ) -> [AIRecommendationFeedEntry] {
        let slots = max(0, albumSlots ?? unit.albumSlotCount)
        let localSet = Set(localAlbumKeys)
        var seenAlbums = Set<String>()
        var albums: [String] = []
        if unit.includesAlbums, slots > 0 {
            // 智能服务挑的只认本地候选里的专辑,播放时一定找得到曲目。
            for key in intelligentAlbumKeys
            where localSet.contains(key) && seenAlbums.insert(key).inserted {
                albums.append(key)
                if albums.count == slots { break }
            }
            for key in localAlbumKeys where albums.count < slots && seenAlbums.insert(key).inserted {
                albums.append(key)
            }
        }
        var seenSongs = Set<String>()
        let songs = songIDs.filter { !$0.isEmpty && seenSongs.insert($0).inserted }
        if unit == .albums {
            return albums.isEmpty ? songs.map(AIRecommendationFeedEntry.song) : albums.map(AIRecommendationFeedEntry.album)
        }
        return albums.map(AIRecommendationFeedEntry.album) + songs.map(AIRecommendationFeedEntry.song)
    }
}
