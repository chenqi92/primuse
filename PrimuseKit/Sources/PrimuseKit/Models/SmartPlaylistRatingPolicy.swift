import Foundation

/// 「评分」规则怎么写、怎么比,和「按评分新建歌单」勾选的分数怎么变成规则。
///
/// 评分不在曲库目录里,求值前先按打过分的歌算出一份成员集合(同「我喜欢」):只收几首时可以直接按 id 查,
/// 不必把整库走一遍。
public enum SmartPlaylistRatingPolicy {
    public static let stars = 1...5
    /// 规则里代表「没打过分」的值。
    public static let unrated = 0
    /// 规则编辑器里刚选「评分」时的分数。
    public static let defaultStars = 5
    /// 「按评分新建歌单」一打开时勾着的分数。
    public static let defaultSelection: Set<Int> = [4, 5]

    // MARK: - 规则的值

    /// 规则里写的一个分数;不是 0...5 的整数时为 nil。
    public static func parse(_ value: String) -> Int? {
        guard let number = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)),
              number == unrated || stars.contains(number) else { return nil }
        return number
    }

    /// 「介于」的两头;有一头不是分数,或者前头比后头大时为 nil。
    public static func range(_ value: String) -> ClosedRange<Int>? {
        let bounds = SmartPlaylistRuleEditorPolicy.betweenBounds(value)
        guard let lower = parse(bounds.lower), let upper = parse(bounds.upper), lower <= upper else { return nil }
        return lower...upper
    }

    public static func isValid(_ value: String, for op: SmartPlaylistOperator) -> Bool {
        op == .between ? range(value) != nil : parse(value) != nil
    }

    /// 切到「评分」字段或换运算符后把值收成控件能显示的样子:「介于」要两头,别的只要一个分数。
    public static func normalizedValue(_ value: String, for op: SmartPlaylistOperator) -> String {
        let bounds = SmartPlaylistRuleEditorPolicy.betweenBounds(value)
        let lower = parse(bounds.lower)
        let upper = parse(bounds.upper)
        guard op == .between else { return String(lower ?? upper ?? defaultStars) }
        let first = max(stars.lowerBound, lower ?? defaultStars)
        let last = max(stars.lowerBound, upper ?? stars.upperBound)
        return encodeRange(min(first, last)...max(first, last))
    }

    public static func encodeRange(_ range: ClosedRange<Int>) -> String {
        SmartPlaylistRuleEditorPolicy.encodeBetween(lower: String(range.lowerBound), upper: String(range.upperBound))
    }

    // MARK: - 求值

    /// 「低于几分」只算打过分的歌;要没打过分的,用「等于 未评分」。
    static func matches(rating: Int, _ rule: SmartPlaylistRule) -> Bool {
        if rule.op == .between {
            return range(rule.value)?.contains(rating) ?? false
        }
        guard let target = parse(rule.value) else { return false }
        switch rule.op {
        case .equals: return rating == target
        case .notEquals: return rating != target
        case .greaterThan: return rating > target
        case .lessThan: return rating != unrated && rating < target
        default: return false
        }
    }

    /// 没打过分的歌不在 `ratings` 里。规则连它们也算时,记下的是打过分却不符合的那些。
    static func matcher(
        for rule: SmartPlaylistRule, ratings: [String: Int]
    ) -> SmartPlaylistCompiledFilter.CompiledMatcher {
        let includesUnrated = matches(rating: unrated, rule)
        var members = Set<String>()
        for (songID, rating) in ratings where stars.contains(rating) && matches(rating: rating, rule) != includesUnrated {
            members.insert(songID)
        }
        return .songMembers(expected: !includesUnrated, members: members)
    }

    // MARK: - 勾选的分数

    /// 勾选的分数收成连着的几段:1、2、3、5 是 1...3 和 5...5。
    public static func runs(of selection: Set<Int>) -> [ClosedRange<Int>] {
        var runs: [ClosedRange<Int>] = []
        for star in selection.filter(stars.contains).sorted() {
            if let last = runs.last, last.upperBound + 1 == star {
                runs[runs.count - 1] = last.lowerBound...star
            } else {
                runs.append(star...star)
            }
        }
        return runs
    }

    /// 勾选的分数对应的规则组:连着的一段一条「介于」,单独一个一条「等于」,几段之间满足任一。一个也没勾时为 nil。
    public static func ruleGroup(for selection: Set<Int>) -> SmartPlaylistRuleGroup? {
        let rules = runs(of: selection).map { run in
            run.count == 1
                ? SmartPlaylistRule(field: .rating, op: .equals, value: String(run.lowerBound))
                : SmartPlaylistRule(field: .rating, op: .between, value: encodeRange(run))
        }
        guard !rules.isEmpty else { return nil }
        return SmartPlaylistRuleGroup(rules: rules, combinator: rules.count == 1 ? .and : .or)
    }

    /// 勾选的分数写成「4–5」「1, 3–5」。
    public static func label(for selection: Set<Int>) -> String {
        runs(of: selection)
            .map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)–\($0.upperBound)" }
            .joined(separator: ", ")
    }

    /// 自动更新的那种歌单:打了这些分数的歌自己进来,改了分数的自己出去。
    public static func smartPlaylist(
        id: String = UUID().uuidString, name: String, selection: Set<Int>
    ) -> SmartPlaylist? {
        guard let group = ruleGroup(for: selection) else { return nil }
        return SmartPlaylist(
            id: id, name: name, rules: group.rules, combinator: group.combinator,
            ruleGroups: [group], groupCombinator: .and, kind: .rules
        )
    }
}
