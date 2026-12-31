import CryptoKit
import Foundation

/// 「自动归为环境音」的规则:符合的歌归到环境音(#586)。
///
/// 规则组、组间「全部 / 任一」、子组、排除组都和智能歌单一样(`SmartPlaylistRuleGroup`),求值也用智能歌单的
/// `SmartPlaylistCompiledFilter`。不同的几处:
/// - 一组规则都没有(或全都不能求值)时一首也不匹配;智能歌单那时是「全部歌曲」。
/// - 只用歌曲自己的字段。播放次数、最后播放、喜欢、评分、在某歌单里不在曲库目录里,而且一播一点就会改变分类;
///   加入日期是「最近 N 天」这种会随时间变的值;音乐源在各设备上的 id 不一样(和整源标签也重叠)。
///   这几种不能选,存下来的(别的版本写的、导入的)原样保留、不求值。
/// - 求值不看本机的艺人拆分设置和界面语言(默认拆分、「未知艺人」按空名字算):同一组规则在手机、Mac、
///   电视上给出同一个答案。
/// - 目录规则只看路径(不看扫描索引给的父目录):重建分组时、App 里判断正在放的歌时手上都没有那一项。
///
/// 存在 UserDefaults 的 `storageKey` 里(JSON),经 iCloud 键值同步到别的设备,整份覆盖、后写的赢。
public struct AmbientSoundRules: Codable, Equatable, Sendable {
    public static let storageKey = "primuse.ambientRules.v1"
    public static let empty = AmbientSoundRules()

    /// 不能用来归类的字段。
    public static let excludedFields: Set<SmartPlaylistField> = [
        .playCount, .lastPlayedAt, .isFavorite, .rating, .isInPlaylist, .dateAdded, .sourceID,
    ]

    /// 编辑器里能选的字段(顺序同智能歌单)。
    public static var editableFields: [SmartPlaylistField] {
        SmartPlaylistField.allCases.filter { !excludedFields.contains($0) }
    }

    public let groups: [SmartPlaylistRuleGroup]
    public let groupCombinator: SmartPlaylistCombinator
    private let compiled: Compiled

    public init(groups: [SmartPlaylistRuleGroup] = [], groupCombinator: SmartPlaylistCombinator = .and) {
        self.groups = groups.map { $0.clampedToMaxDepth() }
        self.groupCombinator = groupCombinator
        compiled = Compiled(groups: self.groups, combinator: groupCombinator)
    }

    private enum CodingKeys: String, CodingKey {
        case groups, groupCombinator
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            groups: try container.decodeIfPresent([SmartPlaylistRuleGroup].self, forKey: .groups) ?? [],
            groupCombinator: try container.decodeIfPresent(SmartPlaylistCombinator.self, forKey: .groupCombinator) ?? .and
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(groups, forKey: .groups)
        try container.encode(groupCombinator, forKey: .groupCombinator)
    }

    public static func == (lhs: AmbientSoundRules, rhs: AmbientSoundRules) -> Bool {
        lhs.groups == rhs.groups && lhs.groupCombinator == rhs.groupCombinator
    }

    /// 没有能求值的规则:一首也不匹配,也不进分组指纹。
    public var isEmpty: Bool { compiled.filter == nil }

    /// 存着的规则条数(含不能求值的),设置页那一行显示它。
    public var ruleCount: Int { groups.reduce(0) { $0 + $1.flattenedRules().count } }

    /// 顶层至少有一组不是「排除」组:全是排除组时几乎整个曲库都会归成环境音,编辑器不让保存。
    public var hasIncludedGroup: Bool { groups.contains { !$0.isExcluded } }

    public func matches(_ song: Song) -> Bool {
        compiled.filter?.matches(song: song, inferenceDirectory: nil) ?? false
    }

    /// 预览扫目录时能下推到 SQL 的预筛(同智能歌单:只取顶层「全部」链上确定的条件)。
    public var sqlPrefilters: [SmartPlaylistSQLPrefilter] {
        compiled.filter?.sqlPrefilters ?? []
    }

    /// 进分组指纹的一段:只看会影响结果的内容(不看规则 id),同一组规则在各设备上相同。
    public var fingerprint: String { compiled.fingerprint }

    /// 保存前的样子:去掉没填值的草稿行和空组,规则与组的 id 换成短号。
    public func sanitizedForSave() -> AmbientSoundRules {
        var counter = 0
        func renumbered(_ group: SmartPlaylistRuleGroup) -> SmartPlaylistRuleGroup {
            var copy = group
            counter += 1
            copy.id = "g\(counter)"
            copy.rules = group.rules.map { rule in
                var rule = rule
                counter += 1
                rule.id = "r\(counter)"
                return rule
            }
            copy.subgroups = group.subgroups.map(renumbered)
            return copy
        }
        return AmbientSoundRules(
            groups: groups.compactMap { $0.sanitizedForSave() }.map(renumbered),
            groupCombinator: groupCombinator
        )
    }

    // MARK: - Stored form

    /// UserDefaults / iCloud 键值里的那一份。没有规则时为 nil(删掉这个键)。
    public func storedData() -> Data? {
        guard !groups.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(self)
    }

    /// 读回存着的那一份;没有或读不出来时是空规则。
    public static func decode(_ data: Data?) -> AmbientSoundRules {
        guard let data, !data.isEmpty,
              let rules = try? JSONDecoder().decode(AmbientSoundRules.self, from: data) else { return .empty }
        return rules
    }
}

extension AmbientSoundRules {
    /// 编译好的判断器。只在初始化时建一次,值拷贝只拷这个引用。
    private final class Compiled: Sendable {
        let filter: SmartPlaylistCompiledFilter?
        let fingerprint: String

        init(groups: [SmartPlaylistRuleGroup], combinator: SmartPlaylistCombinator) {
            let evaluable = groups.compactMap { AmbientSoundRules.evaluable($0) }
            guard !evaluable.isEmpty else {
                filter = nil
                fingerprint = "empty"
                return
            }
            let smart = SmartPlaylist(
                id: "ambient-rules", name: "", ruleGroups: evaluable, groupCombinator: combinator, kind: .rules
            )
            let compiled = SmartPlaylistCompiledFilter.compile(
                smart,
                context: SmartPlaylistEvaluationContext(artistConfiguration: .defaultValue, unknownArtistName: "")
            )
            filter = compiled.isEmpty ? nil : compiled
            var text = "c=\(combinator.rawValue)"
            for group in evaluable { AmbientSoundRules.describe(group, into: &text) }
            fingerprint = filter == nil
                ? "empty"
                : SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// 去掉不能求值的规则(被排除的字段、本版本认不出的规则)后的组;什么都不剩时为 nil。
    static func evaluable(_ group: SmartPlaylistRuleGroup, depth: Int = 0) -> SmartPlaylistRuleGroup? {
        guard depth <= SmartPlaylistRuleGroup.maxDepth else { return nil }
        var copy = group
        copy.rules = group.rules.filter { !$0.isUnrecognized && !excludedFields.contains($0.field) }
        copy.subgroups = group.subgroups.compactMap { evaluable($0, depth: depth + 1) }
        return copy.rules.isEmpty && copy.subgroups.isEmpty ? nil : copy
    }

    private static func describe(_ group: SmartPlaylistRuleGroup, into text: inout String) {
        text += "\u{1}G(\(group.combinator.rawValue),\(group.isExcluded)"
        for rule in group.rules {
            text += "\u{2}\(rule.field.rawValue)\u{3}\(rule.op.rawValue)\u{3}\(rule.value)"
        }
        for subgroup in group.subgroups { describe(subgroup, into: &text) }
        text += ")"
    }
}
