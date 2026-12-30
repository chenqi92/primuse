import Foundation

// MARK: - Field / Operator / Combinator / Sort

/// 智能歌单可用的过滤字段。命名跟 Song / playEvents 表的列对齐 ──
/// engine 把字段转成 SQL 时直接用 rawValue 拼列名 (注意防注入由 enum
/// 限制取值实现)。
public enum SmartPlaylistField: String, Codable, CaseIterable, Sendable {
    case title
    case artistName
    case albumTitle
    case albumArtist
    case composer
    case genre
    case mood
    case language
    case comment
    case year
    case discNumber
    case bpm
    case fileFormat
    case directory
    case dateAdded
    case durationSec       // 来源: songs.duration
    case fileSize
    case bitRate
    case sampleRate
    case sourceID
    case playCount         // 来源: PlayHistoryStore (本地聚合)
    case lastPlayedAt      // 来源: PlayHistoryStore
    case isFavorite        // 来源: MusicLibrary 喜欢集合
    case isInPlaylist      // 来源: playlistSongs join (value 是 playlist.id)

    /// 字段是否能在 GRDB SQL 里直接 WHERE。playCount / lastPlayedAt /
    /// isFavorite / isInPlaylist 不在 songs 表上, engine 会先 SQL 出候选, 再用
    /// in-memory 字典 / 集合后处理过滤。
    public var requiresPostFilter: Bool {
        switch self {
        case .playCount, .lastPlayedAt, .isFavorite, .isInPlaylist: return true
        default: return false
        }
    }

    /// 字段 storage 类型 ── 决定 SQL 类型 cast 与 UI 编辑器形态。
    public enum ValueKind: Sendable {
        case text, integer, double, date, boolean
    }

    public var valueKind: ValueKind {
        switch self {
        case .title, .artistName, .albumTitle, .albumArtist, .composer,
             .genre, .mood, .language, .comment, .fileFormat, .directory,
             .sourceID, .isInPlaylist:
            return .text
        case .year, .discNumber, .bpm, .fileSize, .bitRate, .sampleRate, .playCount:
            return .integer
        case .durationSec:
            return .double
        case .dateAdded, .lastPlayedAt:
            return .date
        case .isFavorite:
            return .boolean
        }
    }
}

public enum SmartPlaylistOperator: String, Codable, CaseIterable, Sendable {
    case equals
    case notEquals
    case contains          // 仅 text
    case notContains       // 仅 text
    case greaterThan
    case lessThan
    case between           // value 是 "a|b" 形式

    public func supports(_ kind: SmartPlaylistField.ValueKind) -> Bool {
        switch self {
        case .equals, .notEquals: return true
        case .contains, .notContains: return kind == .text
        case .greaterThan, .lessThan, .between:
            return kind == .integer || kind == .double || kind == .date
        }
    }
}

/// 多条规则或子规则组之间用 AND (all) 还是 OR (any) 组合。
public enum SmartPlaylistCombinator: String, Codable, Sendable {
    case and
    case or

    public static let all: Self = .and
    public static let any: Self = .or

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "and", "all":
            self = .and
        case "or", "any":
            self = .or
        default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unsupported SmartPlaylistCombinator value: \(raw)"
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum SmartPlaylistSortField: String, Codable, CaseIterable, Sendable {
    case title
    case artistName
    case albumTitle
    case dateAdded
    case lastPlayedAt
    case playCount
    case duration
    case random            // 每次 query 重排
}

public enum SmartPlaylistSortDirection: String, Codable, Sendable {
    case ascending
    case descending
}

public enum SmartPlaylistKind: String, Codable, Sendable {
    case rules
    case ai
}

public struct AISmartPlaylistPrompt: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var text: String
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        text: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.text = Self.normalized(text)
        self.createdAt = createdAt
    }

    private static func normalized(_ value: String) -> String {
        String(
            value
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .split(whereSeparator: \Character.isWhitespace)
                .joined(separator: " ")
                .prefix(160)
        )
    }
}

public struct AISmartPlaylistSelection: Codable, Hashable, Sendable {
    public var identity: SongIdentity
    public var reason: String?

    public init(identity: SongIdentity, reason: String? = nil) {
        self.identity = identity
        let normalizedReason = reason?
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " ")
        self.reason = normalizedReason.flatMap {
            $0.isEmpty ? nil : String($0.prefix(120))
        }
    }
}

/// AI 智能歌单保存生成历史和可跨设备解析的歌曲身份。
///
/// 不直接保存 `Song.id` 数组，因为音乐源 UUID 可能因设备而异；`SongIdentity`
/// 会沿用普通歌单的精确 ID、云账号路径和元数据兜底解析语义。
public struct AISmartPlaylistConfiguration: Codable, Hashable, Sendable {
    public static let maximumPromptCount = 50
    public static let maximumSelectionCount = 1_000
    public static let defaultGenerationSongCount = 25
    public static let generationSongCountRange = 1...maximumSelectionCount

    public var prompts: [AISmartPlaylistPrompt]
    public var selections: [AISmartPlaylistSelection]
    public var isListeningScene: Bool?
    public var generationSongCount: Int?

    public init(
        prompts: [AISmartPlaylistPrompt] = [],
        selections: [AISmartPlaylistSelection] = [],
        isListeningScene: Bool? = nil,
        generationSongCount: Int? = nil
    ) {
        self.prompts = Array(prompts.suffix(Self.maximumPromptCount))
        self.selections = Self.uniqueSelections(selections)
        self.isListeningScene = isListeningScene
        self.generationSongCount = generationSongCount
    }

    public var effectiveGenerationSongCount: Int {
        guard let generationSongCount, Self.generationSongCountRange.contains(generationSongCount) else {
            return Self.defaultGenerationSongCount
        }
        return generationSongCount
    }

    public static func generationSongCount(from input: String, locale: Locale) -> Int? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text == maximumSelectionCount.formatted(.number.locale(locale)) { return maximumSelectionCount }
        guard !text.isEmpty, text.unicodeScalars.allSatisfy({ $0.properties.numericType == .decimal }),
              let count = Int(text.compactMap(\.wholeNumberValue).map(String.init).joined()),
              generationSongCountRange.contains(count) else { return nil }
        return count
    }

    public var lastPrompt: String? {
        prompts.last?.text
    }

    public func appending(
        prompt: String,
        selections additions: [AISmartPlaylistSelection],
        at date: Date = Date()
    ) -> AISmartPlaylistConfiguration {
        var nextPrompts = prompts
        let nextPrompt = AISmartPlaylistPrompt(text: prompt, createdAt: date)
        if !nextPrompt.text.isEmpty {
            nextPrompts.append(nextPrompt)
        }
        return AISmartPlaylistConfiguration(
            prompts: nextPrompts,
            selections: selections + additions,
            isListeningScene: isListeningScene,
            generationSongCount: generationSongCount
        )
    }

    public func replacingScene(
        prompt: String,
        selections: [AISmartPlaylistSelection],
        at date: Date = Date()
    ) -> AISmartPlaylistConfiguration {
        AISmartPlaylistConfiguration(
            prompts: [AISmartPlaylistPrompt(text: prompt, createdAt: date)],
            selections: selections,
            isListeningScene: true,
            generationSongCount: generationSongCount
        )
    }

    private static func uniqueSelections(
        _ selections: [AISmartPlaylistSelection]
    ) -> [AISmartPlaylistSelection] {
        var seen = Set<String>()
        var result: [AISmartPlaylistSelection] = []
        result.reserveCapacity(min(selections.count, maximumSelectionCount))
        for selection in selections {
            let key = identityKey(selection.identity)
            guard seen.insert(key).inserted else { continue }
            result.append(selection)
            if result.count == maximumSelectionCount { break }
        }
        return result
    }

    public static func identityKey(_ identity: SongIdentity) -> String {
        if let accountID = identity.cloudAccountID, !identity.filePath.isEmpty {
            return "cloud:\(accountID)\u{1F}\(identity.filePath)"
        }
        if !identity.songID.isEmpty {
            return "song:\(identity.songID)"
        }
        return "metadata:\(identity.title)\u{1F}\(identity.artistName ?? "")\u{1F}\(identity.duration)"
    }
}

public enum ListeningSceneTemplate: String, CaseIterable, Identifiable, Sendable {
    case proposal, romance, heartbreak, running, studying

    public var id: String { rawValue }
    public var titleKey: String { "listening_scene_" + rawValue }
    public var promptKey: String { titleKey + "_prompt" }

    public var symbolName: String {
        switch self {
        case .proposal: "heart.circle"
        case .romance: "heart.fill"
        case .heartbreak: "cloud.rain"
        case .running: "figure.run"
        case .studying: "book"
        }
    }
}

// MARK: - Rule

public struct SmartPlaylistRule: Codable, Hashable, Sendable, Identifiable {
    /// 本版本不认识的字段或运算符的原文(更新的版本写的规则)。规则照原样留着、保存时原样写回,
    /// 引擎不求值它。改动 `field` / `op` 即视为用户重新编辑,原文随之作废。
    public struct Unrecognized: Hashable, Sendable {
        public var field: String
        public var op: String
    }

    public var id: String
    public var field: SmartPlaylistField {
        didSet { unrecognized = nil }
    }
    public var op: SmartPlaylistOperator {
        didSet { unrecognized = nil }
    }
    /// 字符串化的值 ── integer / double / date 由 engine 按 field.valueKind
    /// 解析。这样 rules JSON 可以稳定 round-trip 跨设备 (Swift Date 编码差异
    /// 导致直接 Codable Any 不可行)。
    /// between 用 "min|max" 编码。
    public var value: String
    /// 非 nil 时 `field` / `op` 只是占位,真实内容是这里的原文。
    public private(set) var unrecognized: Unrecognized?

    public init(
        id: String = UUID().uuidString,
        field: SmartPlaylistField,
        op: SmartPlaylistOperator,
        value: String
    ) {
        self.id = id
        self.field = field
        self.op = op
        self.value = value
        self.unrecognized = nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, field, op, value
    }

    /// 字段或运算符的原始值不认识时不让整条歌单(进而整份同步记录、整份曲库快照)解码失败:
    /// 保留原文,规则本身不参与求值。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let rawField = try c.decode(String.self, forKey: .field)
        let rawOp = try c.decode(String.self, forKey: .op)
        value = try c.decode(String.self, forKey: .value)
        let knownField = SmartPlaylistField(rawValue: rawField)
        let knownOp = SmartPlaylistOperator(rawValue: rawOp)
        field = knownField ?? .title
        op = knownOp ?? .equals
        unrecognized = (knownField == nil || knownOp == nil) ? Unrecognized(field: rawField, op: rawOp) : nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(unrecognized?.field ?? field.rawValue, forKey: .field)
        try c.encode(unrecognized?.op ?? op.rawValue, forKey: .op)
        try c.encode(value, forKey: .value)
    }

    /// 本版本无法求值的规则(见 `unrecognized`)。
    public var isUnrecognized: Bool { unrecognized != nil }

    /// 没填值的草稿行:编辑器保存前清掉(`SmartPlaylistRuleGroup.sanitizedForSave`),与以前一样不看运算符。
    public var isEffectivelyEmpty: Bool {
        // 不认识的规则不是草稿行,保存时不能丢。
        if isUnrecognized { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if op == .between {
            let parts = trimmed.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            let lo = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hi = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            return lo.isEmpty && hi.isEmpty
        }
        return false
    }

    /// 求值时可以当没有的空值规则。已经存下来的规则(别的设备、旧版本、导入来的)里,文本字段的
    /// equals / notEquals 配空值有确定含义(「没有流派 / 没有备注的歌」,以前的引擎也这样求值),不算;
    /// 其余(contains、数字、日期、between 的空值)没有可用含义,在有别的有效规则的歌单里忽略
    /// (见 `SmartPlaylistCompiledFilter.compile`)。
    public var isIgnorableBlank: Bool {
        guard isEffectivelyEmpty else { return false }
        return !(field.valueKind == .text && (op == .equals || op == .notEquals))
    }
}

public struct SmartPlaylistRuleGroup: Codable, Hashable, Sendable, Identifiable {
    /// 子规则组最大嵌套深度 (根组 depth = 0, 最多嵌套到 depth = 4), 防止异常数据无限递归。
    public static let maxDepth = 4

    public var id: String
    public var rules: [SmartPlaylistRule]
    public var combinator: SmartPlaylistCombinator
    /// true = 排除组。组内先按 combinator 命中, 最终结果取反。
    public var isExcluded: Bool
    public var subgroups: [SmartPlaylistRuleGroup]

    public init(
        id: String = UUID().uuidString,
        rules: [SmartPlaylistRule] = [],
        combinator: SmartPlaylistCombinator = .and,
        isExcluded: Bool = false,
        subgroups: [SmartPlaylistRuleGroup] = []
    ) {
        self.id = id
        self.rules = rules
        self.combinator = combinator
        self.isExcluded = isExcluded
        self.subgroups = subgroups
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case rules
        case combinator
        case ruleCombinator
        case isExcluded
        case subgroups
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        self.rules = try container.decodeIfPresent([SmartPlaylistRule].self, forKey: .rules) ?? []
        self.combinator = try container.decodeIfPresent(SmartPlaylistCombinator.self, forKey: .combinator)
            ?? container.decodeIfPresent(SmartPlaylistCombinator.self, forKey: .ruleCombinator)
            ?? .and
        self.isExcluded = try container.decodeIfPresent(Bool.self, forKey: .isExcluded) ?? false
        let decodedSubgroups = try container.decodeIfPresent([SmartPlaylistRuleGroup].self, forKey: .subgroups) ?? []
        self.subgroups = Self.clampSubgroups(decodedSubgroups, depth: 1)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(rules, forKey: .rules)
        try container.encode(combinator, forKey: .combinator)
        try container.encode(isExcluded, forKey: .isExcluded)
        let clamped = Self.clampSubgroups(subgroups, depth: 1)
        if !clamped.isEmpty {
            try container.encode(clamped, forKey: .subgroups)
        }
    }

    public func clampedToMaxDepth(depth: Int = 0) -> SmartPlaylistRuleGroup {
        var copy = self
        copy.subgroups = depth < Self.maxDepth ? Self.clampSubgroups(subgroups, depth: depth + 1) : []
        return copy
    }

    private static func clampSubgroups(_ groups: [SmartPlaylistRuleGroup], depth: Int) -> [SmartPlaylistRuleGroup] {
        guard depth <= maxDepth else { return [] }
        return groups.map { $0.clampedToMaxDepth(depth: depth) }
    }

    /// 展开当前组及最大深度以内的全部规则, 供缓存依赖检测与规则计数复用。
    public func flattenedRules(depth: Int = 0) -> [SmartPlaylistRule] {
        guard depth < Self.maxDepth else { return rules }
        return rules + subgroups.flatMap { $0.flattenedRules(depth: depth + 1) }
    }

    /// 剔除空规则与空子组; 整组无任何有效规则或子组时返回 nil。
    public func sanitizedForSave(depth: Int = 0) -> SmartPlaylistRuleGroup? {
        guard depth <= Self.maxDepth else { return nil }
        var copy = self
        copy.rules = rules.filter { !$0.isEffectivelyEmpty }
        copy.subgroups = depth < Self.maxDepth
            ? subgroups.compactMap { $0.sanitizedForSave(depth: depth + 1) }
            : []
        guard !copy.rules.isEmpty || !copy.subgroups.isEmpty else { return nil }
        return copy
    }
}

// MARK: - Smart Playlist

public struct SmartPlaylist: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    /// Legacy v1 flat rules. Kept for decoding older snapshots and for older
    /// clients that do not yet understand grouped rules.
    public var rules: [SmartPlaylistRule]
    public var combinator: SmartPlaylistCombinator
    /// v2+ grouped rules (supporting nested `subgroups`). Multiple groups are
    /// combined by `groupCombinator`; excluded groups act as NOT(group).
    /// nil/empty means fall back to legacy flat rules.
    public var ruleGroups: [SmartPlaylistRuleGroup]?
    /// 分组之间的组合方式: `.and` = 所有组都要满足 (默认, 兼容旧数据);
    /// `.or` = 任一组满足即可。Optional 让旧 JSON 缺这个键时解码成 nil → 当 .and,
    /// 维持历史行为; 旧客户端解码新 JSON 时也会忽略这个未知键。
    public var groupCombinator: SmartPlaylistCombinator?
    /// nil means the legacy rule-based type. Keeping this optional lets older
    /// snapshots decode without a custom migration.
    public var kind: SmartPlaylistKind?
    /// Present only for AI playlists. Rule playlists keep this nil.
    public var aiConfiguration: AISmartPlaylistConfiguration?
    /// nil 跟随最近一次选歌描述，空串表示用户已主动清空简介。
    public var descriptionText: String?
    public var displayDescription: String {
        descriptionText ?? (effectiveKind == .ai ? aiConfiguration?.lastPrompt : nil) ?? ""
    }
    /// 匹配上限 (nil = 不限)。命中超过此数时按 sortField 截断。
    public var limit: Int?
    public var sortField: SmartPlaylistSortField
    public var sortDirection: SmartPlaylistSortDirection
    public var createdAt: Date
    public var updatedAt: Date
    /// soft-delete (跟普通 Playlist 一致, 给 CloudKit 收敛留窗口)。
    public var isDeleted: Bool
    public var deletedAt: Date?

    public init(
        id: String = UUID().uuidString,
        name: String,
        rules: [SmartPlaylistRule] = [],
        combinator: SmartPlaylistCombinator = .and,
        ruleGroups: [SmartPlaylistRuleGroup]? = nil,
        groupCombinator: SmartPlaylistCombinator? = nil,
        kind: SmartPlaylistKind? = nil,
        aiConfiguration: AISmartPlaylistConfiguration? = nil,
        limit: Int? = nil,
        sortField: SmartPlaylistSortField = .dateAdded,
        sortDirection: SmartPlaylistSortDirection = .descending,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        isDeleted: Bool = false,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.rules = rules
        self.combinator = combinator
        self.ruleGroups = ruleGroups
        self.groupCombinator = groupCombinator
        self.kind = kind
        self.aiConfiguration = aiConfiguration
        self.limit = limit
        self.sortField = sortField
        self.sortDirection = sortDirection
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case rules
        case combinator
        case ruleCombinator
        case ruleGroups
        case groupCombinator
        case kind
        case aiConfiguration
        case descriptionText
        case limit
        case sortField
        case sortDirection
        case createdAt
        case updatedAt
        case isDeleted
        case deletedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.rules = try container.decodeIfPresent([SmartPlaylistRule].self, forKey: .rules) ?? []
        self.combinator = try container.decodeIfPresent(SmartPlaylistCombinator.self, forKey: .combinator)
            ?? container.decodeIfPresent(SmartPlaylistCombinator.self, forKey: .ruleCombinator)
            ?? .and
        self.ruleGroups = try container.decodeIfPresent([SmartPlaylistRuleGroup].self, forKey: .ruleGroups)?
            .map { $0.clampedToMaxDepth() }
        self.groupCombinator = try container.decodeIfPresent(SmartPlaylistCombinator.self, forKey: .groupCombinator)
        self.kind = try container.decodeIfPresent(SmartPlaylistKind.self, forKey: .kind)
        self.aiConfiguration = try container.decodeIfPresent(AISmartPlaylistConfiguration.self, forKey: .aiConfiguration)
        descriptionText = try container.decodeIfPresent(String.self, forKey: .descriptionText)
        self.limit = try container.decodeIfPresent(Int.self, forKey: .limit)
        self.sortField = try container.decodeIfPresent(SmartPlaylistSortField.self, forKey: .sortField) ?? .dateAdded
        self.sortDirection = try container.decodeIfPresent(SmartPlaylistSortDirection.self, forKey: .sortDirection) ?? .descending
        let decodedCreatedAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
            ?? Date(timeIntervalSinceReferenceDate: 0)
        self.createdAt = decodedCreatedAt
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? decodedCreatedAt
        self.isDeleted = try container.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
        self.deletedAt = try container.decodeIfPresent(Date.self, forKey: .deletedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(rules, forKey: .rules)
        try container.encode(combinator, forKey: .combinator)
        try container.encodeIfPresent(ruleGroups, forKey: .ruleGroups)
        try container.encodeIfPresent(groupCombinator, forKey: .groupCombinator)
        try container.encodeIfPresent(kind, forKey: .kind)
        try container.encodeIfPresent(aiConfiguration, forKey: .aiConfiguration)
        try container.encodeIfPresent(descriptionText, forKey: .descriptionText)
        try container.encodeIfPresent(limit, forKey: .limit)
        try container.encode(sortField, forKey: .sortField)
        try container.encode(sortDirection, forKey: .sortDirection)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(isDeleted, forKey: .isDeleted)
        try container.encodeIfPresent(deletedAt, forKey: .deletedAt)
    }

    public var effectiveRuleGroups: [SmartPlaylistRuleGroup] {
        if let ruleGroups, !ruleGroups.isEmpty {
            return ruleGroups
        }
        if rules.isEmpty {
            return []
        }
        return [
            SmartPlaylistRuleGroup(
                rules: rules,
                combinator: combinator,
                isExcluded: false
            )
        ]
    }

    /// 分组之间的有效组合方式 (旧数据 / nil → AND, 维持历史行为)。
    public var effectiveGroupCombinator: SmartPlaylistCombinator {
        groupCombinator ?? .and
    }

    public var effectiveKind: SmartPlaylistKind {
        kind ?? (aiConfiguration == nil ? .rules : .ai)
    }

    public var allRules: [SmartPlaylistRule] {
        effectiveRuleGroups.flatMap { $0.flattenedRules() }
    }

    public var ruleCount: Int {
        allRules.count
    }
}

// MARK: - Compiled Nested Rule Tree Evaluation

public struct SmartPlaylistEvaluationContext: Sendable {
    public var artistConfiguration: ArtistNameConfiguration
    public var unknownArtistName: String
    public var countBySongID: [String: Int]
    public var lastPlayedBySongID: [String: Date]
    public var playlistMembersByID: [String: Set<String>]
    public var likedMembers: Set<String>
    public var now: Date
    public var calendar: Calendar

    public init(
        artistConfiguration: ArtistNameConfiguration = .defaultValue,
        unknownArtistName: String = "",
        countBySongID: [String: Int] = [:],
        lastPlayedBySongID: [String: Date] = [:],
        playlistMembersByID: [String: Set<String>] = [:],
        likedMembers: Set<String> = [],
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        self.artistConfiguration = artistConfiguration
        self.unknownArtistName = unknownArtistName
        self.countBySongID = countBySongID
        self.lastPlayedBySongID = lastPlayedBySongID
        self.playlistMembersByID = playlistMembersByID
        self.likedMembers = likedMembers
        self.now = now
        self.calendar = calendar
    }
}

/// 预编译后的递归规则树，支持任意层级（受 `SmartPlaylistRuleGroup.maxDepth` 保护）的
/// `AND` / `OR` / `isExcluded` 求值及顶层确定性 `AND` 预筛提取。
public struct SmartPlaylistCompiledFilter: Sendable {
    let activeGroups: [CompiledGroup]
    let groupCombinator: SmartPlaylistCombinator
    private let artistConfiguration: ArtistNameConfiguration
    private let unknownArtistName: String
    private let countBySongID: [String: Int]
    private let lastPlayedBySongID: [String: Date]

    public var isEmpty: Bool { activeGroups.isEmpty }

    /// 流式匹配下一批候选曲目时复用编译好的规则树。
    public func withPlayStatistics(counts: [String: Int], lastPlayed: [String: Date]) -> Self {
        Self(activeGroups: activeGroups, groupCombinator: groupCombinator,
             artistConfiguration: artistConfiguration, unknownArtistName: unknownArtistName,
             countBySongID: counts, lastPlayedBySongID: lastPlayed)
    }

    public static func compile(
        _ smart: SmartPlaylist,
        context: SmartPlaylistEvaluationContext = .init()
    ) -> SmartPlaylistCompiledFilter {
        // 草稿行(没有含义的空值)只在歌单里还有别的有效规则时忽略;全是这类规则时照旧求值,
        // 不让一个原本选得很窄的歌单忽然变成「全部歌曲」。
        let dropsBlankRules = smart.allRules.contains { !$0.isUnrecognized && !$0.isIgnorableBlank }
        let groups = smart.effectiveRuleGroups.compactMap {
            compileGroup($0, depth: 0, dropsBlankRules: dropsBlankRules, context: context)
        }
        return SmartPlaylistCompiledFilter(
            activeGroups: groups,
            groupCombinator: smart.effectiveGroupCombinator,
            artistConfiguration: context.artistConfiguration,
            unknownArtistName: context.unknownArtistName,
            countBySongID: context.countBySongID,
            lastPlayedBySongID: context.lastPlayedBySongID
        )
    }

    public func matches(song: Song, inferenceDirectory: String? = nil) -> Bool {
        guard !activeGroups.isEmpty else { return true }
        return evaluateGroups(activeGroups, combinator: groupCombinator, song: song, inferenceDirectory: inferenceDirectory)
    }

    private static func compileGroup(
        _ group: SmartPlaylistRuleGroup,
        depth: Int,
        dropsBlankRules: Bool,
        context: SmartPlaylistEvaluationContext
    ) -> CompiledGroup? {
        guard depth <= SmartPlaylistRuleGroup.maxDepth else { return nil }
        // 文本 equals / notEquals 的空值有确定含义,从不丢;本版本不认识的规则(更新版本写的字段)
        // 原样保留但不求值。
        let compiledRules = group.rules
            .filter { !$0.isUnrecognized && !(dropsBlankRules && $0.isIgnorableBlank) }
            .map { compileRule($0, context: context) }
        let compiledSubgroups = depth < SmartPlaylistRuleGroup.maxDepth
            ? group.subgroups.compactMap { compileGroup($0, depth: depth + 1, dropsBlankRules: dropsBlankRules, context: context) }
            : []
        guard !compiledRules.isEmpty || !compiledSubgroups.isEmpty else { return nil }
        return CompiledGroup(
            rules: compiledRules, subgroups: compiledSubgroups,
            combinator: group.combinator, isExcluded: group.isExcluded
        )
    }

    private static func compileRule(_ rule: SmartPlaylistRule, context: SmartPlaylistEvaluationContext) -> CompiledRule {
        let matcher: CompiledMatcher
        switch rule.field {
        case .title, .artistName, .albumTitle, .albumArtist, .composer,
             .genre, .mood, .language, .comment, .fileFormat, .sourceID:
            matcher = .string(rule.value.lowercased())
        case .directory:
            matcher = .string(SmartPlaylistDirectoryPolicy.normalizedTarget(rule.value))
        case .year, .discNumber, .bpm, .fileSize, .bitRate, .sampleRate, .playCount:
            let trimmed = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if rule.op == .between {
                let parts = trimmed.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                matcher = (parts.count == 2 && Int(parts[0]) != nil && Int(parts[1]) != nil)
                    ? .intRange(Int(parts[0])!, Int(parts[1])!) : .never
            } else {
                matcher = Int(trimmed).map(CompiledMatcher.intValue) ?? .never
            }
        case .durationSec:
            let trimmed = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if rule.op == .between {
                let parts = trimmed.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                matcher = (parts.count == 2 && Double(parts[0]) != nil && Double(parts[1]) != nil)
                    ? .doubleRange(Double(parts[0])!, Double(parts[1])!) : .never
            } else {
                matcher = Double(trimmed).map(CompiledMatcher.doubleValue) ?? .never
            }
        case .dateAdded, .lastPlayedAt:
            matcher = .date(compileDateMatcher(value: rule.value, op: rule.op, now: context.now, calendar: context.calendar))
        case .isFavorite:
            let parsedBool: Bool? = switch rule.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": true
            case "false", "0", "no": false
            default: nil
            }
            if let parsedBool, rule.op == .equals || rule.op == .notEquals {
                matcher = .favoriteMembers(expected: rule.op == .equals ? parsedBool : !parsedBool, members: context.likedMembers)
            } else {
                matcher = .never
            }
        case .isInPlaylist:
            matcher = (rule.op == .equals || rule.op == .notEquals)
                ? .playlistMembers(context.playlistMembersByID[rule.value] ?? []) : .never
        }
        return CompiledRule(field: rule.field, op: rule.op, matcher: matcher)
    }

    private static func compileDateMatcher(
        value: String, op: SmartPlaylistOperator, now: Date, calendar: Calendar
    ) -> CompiledDateMatcher {
        if value.hasPrefix("days:"), let threshold = parseDate(value, now: now, calendar: calendar) {
            switch op {
            case .equals, .greaterThan: return .atOrAfter(threshold)
            case .notEquals, .lessThan: return .before(threshold)
            default: return .never
            }
        }
        switch op {
        case .equals:
            guard let target = parseDate(value, now: now, calendar: calendar),
                  let dayInterval = calendar.dateInterval(of: .day, for: target) else { return .never }
            return .inDay(dayInterval.start, dayInterval.end)
        case .notEquals:
            guard let target = parseDate(value, now: now, calendar: calendar),
                  let dayInterval = calendar.dateInterval(of: .day, for: target) else { return .never }
            return .notInDay(dayInterval.start, dayInterval.end)
        case .greaterThan:
            return parseDate(value, now: now, calendar: calendar).map(CompiledDateMatcher.after) ?? .never
        case .lessThan:
            return parseDate(value, now: now, calendar: calendar).map(CompiledDateMatcher.before) ?? .never
        case .between:
            let parts = value.split(separator: "|")
            guard parts.count == 2,
                  let lo = parseDate(String(parts[0]), now: now, calendar: calendar),
                  let hi = parseDate(String(parts[1]), now: now, calendar: calendar) else { return .never }
            return .between(lo, hi)
        default:
            return .never
        }
    }

    private static func parseDate(_ text: String, now: Date, calendar: Calendar) -> Date? {
        if text.hasPrefix("days:"), let days = Int(text.dropFirst("days:".count)), days >= 0 {
            return calendar.date(byAdding: .day, value: -days, to: now)
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private func evaluateGroups(
        _ groups: [CompiledGroup], combinator: SmartPlaylistCombinator, song: Song, inferenceDirectory: String?
    ) -> Bool {
        let eval: (CompiledGroup) -> Bool = { evaluateGroup($0, song: song, inferenceDirectory: inferenceDirectory) }
        return combinator == .and ? groups.allSatisfy(eval) : groups.contains(where: eval)
    }

    private func evaluateGroup(_ group: CompiledGroup, song: Song, inferenceDirectory: String?) -> Bool {
        let evalRule: (CompiledRule) -> Bool = { evaluateRule($0, song: song, inferenceDirectory: inferenceDirectory) }
        let evalSub: (CompiledGroup) -> Bool = { evaluateGroup($0, song: song, inferenceDirectory: inferenceDirectory) }
        let inner = group.combinator == .and
            ? (group.rules.allSatisfy(evalRule) && group.subgroups.allSatisfy(evalSub))
            : (group.rules.contains(where: evalRule) || group.subgroups.contains(where: evalSub))
        return group.isExcluded ? !inner : inner
    }

    private func evaluateRule(_ rule: CompiledRule, song: Song, inferenceDirectory: String?) -> Bool {
        switch rule.field {
        case .title: return Self.compareString(song.title, rule)
        case .artistName:
            let names = LibraryGroupingReference.resolvedArtistNames(
                for: song, configuration: artistConfiguration, unknownArtist: unknownArtistName
            )
            return Self.compareStrings(names, rule)
        case .albumTitle: return Self.compareString(song.albumTitle ?? "", rule)
        case .albumArtist: return Self.compareString(song.albumArtistName ?? "", rule)
        case .composer: return Self.compareString(song.composer ?? "", rule)
        case .genre: return Self.compareStrings(GenreTagValues.browseNames(for: song), rule)
        case .mood: return Self.compareStrings(MoodTagValues.browseNames(for: song), rule)
        case .language: return Self.compareString(song.language ?? "", rule)
        case .comment: return Self.compareString(song.comment ?? "", rule)
        case .fileFormat:
            let codec = song.codecFormat
            return Self.compareStrings(
                codec == song.fileFormat ? [codec.rawValue] : [song.fileFormat.rawValue, codec.rawValue], rule
            )
        case .directory:
            guard case .string(let target) = rule.matcher else { return false }
            return SmartPlaylistDirectoryPolicy.matches(
                song: song, inferenceDirectory: inferenceDirectory, op: rule.op, normalizedTarget: target
            )
        case .sourceID: return Self.compareString(song.sourceID, rule)
        case .year: return Self.compareInt(song.year, rule)
        case .discNumber: return Self.compareInt(song.discNumber, rule)
        case .bpm: return Self.compareInt(song.bpm, rule)
        case .fileSize: return Self.compareInt(Int(song.fileSize), rule)
        case .bitRate: return Self.compareInt(song.bitRate, rule)
        case .sampleRate: return Self.compareInt(song.sampleRate, rule)
        case .durationSec: return Self.compareDouble(song.duration, rule)
        case .dateAdded: return Self.compareDate(song.dateAdded, rule)
        case .playCount: return Self.compareInt(countBySongID[song.id] ?? 0, rule)
        case .lastPlayedAt: return Self.compareDate(lastPlayedBySongID[song.id], rule)
        case .isFavorite:
            guard case .favoriteMembers(let expected, let members) = rule.matcher else { return false }
            return members.contains(song.id) == expected
        case .isInPlaylist:
            guard case .playlistMembers(let members) = rule.matcher else { return false }
            let inSet = members.contains(song.id)
            return rule.op == .equals ? inSet : (rule.op == .notEquals ? !inSet : false)
        }
    }

    private static func compareString(_ value: String, _ rule: CompiledRule) -> Bool {
        guard case .string(let target) = rule.matcher else { return false }
        let v = value.lowercased()
        switch rule.op {
        case .equals: return v == target
        case .notEquals: return v != target
        case .contains: return v.contains(target)
        case .notContains: return !v.contains(target)
        default: return false
        }
    }

    private static func compareStrings(_ values: [String], _ rule: CompiledRule) -> Bool {
        let values = values.isEmpty ? [""] : values
        return (rule.op == .notEquals || rule.op == .notContains)
            ? values.allSatisfy { compareString($0, rule) }
            : values.contains { compareString($0, rule) }
    }

    private static func compareInt(_ value: Int?, _ rule: CompiledRule) -> Bool {
        let v = value ?? 0
        switch (rule.op, rule.matcher) {
        case (.equals, .intValue(let target)): return target == v
        case (.notEquals, .intValue(let target)): return target != v
        case (.greaterThan, .intValue(let target)): return v > target
        case (.lessThan, .intValue(let target)): return v < target
        case (.between, .intRange(let lo, let hi)): return v >= lo && v <= hi
        default: return false
        }
    }

    private static func compareDouble(_ value: Double, _ rule: CompiledRule) -> Bool {
        switch (rule.op, rule.matcher) {
        case (.equals, .doubleValue(let target)): return abs(target - value) < 0.0001
        case (.notEquals, .doubleValue(let target)): return abs(target - value) >= 0.0001
        case (.greaterThan, .doubleValue(let target)): return value > target
        case (.lessThan, .doubleValue(let target)): return value < target
        case (.between, .doubleRange(let lo, let hi)): return value >= lo && value <= hi
        default: return false
        }
    }

    private static func compareDate(_ value: Date?, _ rule: CompiledRule) -> Bool {
        guard let value, case .date(let matcher) = rule.matcher else { return false }
        switch matcher {
        case .atOrAfter(let threshold):
            return value.timeIntervalSinceReferenceDate >= threshold.timeIntervalSinceReferenceDate
        case .after(let threshold): return value > threshold
        case .before(let threshold): return value < threshold
        case .inDay(let start, let end): return value.timeIntervalSinceReferenceDate >= start.timeIntervalSinceReferenceDate && value < end
        case .notInDay(let start, let end): return value < start || value.timeIntervalSinceReferenceDate >= end.timeIntervalSinceReferenceDate
        case .between(let lo, let hi):
            return value.timeIntervalSinceReferenceDate >= lo.timeIntervalSinceReferenceDate
                && value.timeIntervalSinceReferenceDate <= hi.timeIntervalSinceReferenceDate
        case .never: return false
        }
    }

    struct CompiledGroup: Sendable {
        let rules: [CompiledRule]
        let subgroups: [CompiledGroup]
        let combinator: SmartPlaylistCombinator
        let isExcluded: Bool
    }

    struct CompiledRule: Sendable {
        let field: SmartPlaylistField
        let op: SmartPlaylistOperator
        let matcher: CompiledMatcher
    }

    enum CompiledMatcher: Sendable {
        case string(String)
        case intValue(Int)
        case intRange(Int, Int)
        case doubleValue(Double)
        case doubleRange(Double, Double)
        case date(CompiledDateMatcher)
        case favoriteMembers(expected: Bool, members: Set<String>)
        case playlistMembers(Set<String>)
        case never
    }

    enum CompiledDateMatcher: Sendable {
        case atOrAfter(Date)
        case after(Date)
        case before(Date)
        case inDay(Date, Date)
        case notInDay(Date, Date)
        case between(Date, Date)
        case never
    }
}
