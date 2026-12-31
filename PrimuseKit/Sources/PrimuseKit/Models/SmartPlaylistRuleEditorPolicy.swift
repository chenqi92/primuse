import Foundation

/// 智能歌单与环境音规则编辑器共用的值控件路由、值编解码与顶层规则组变更策略。
///
/// iOS 与 macOS 规则行都按这里决定某 `(field, op)` 应该用哪类控件、切字段/切运算符时如何规范化
/// `rule.value`，以及如何编解码 `"days:N"`、ISO8601 日期与 `"min|max"` 区间，保证两端行为一致且
/// 与 `SmartPlaylistCompiledFilter` 的解析规则严格对齐。
public enum SmartPlaylistRuleEditorPolicy {
    public enum ValueControlKind: Equatable, Sendable {
        case text
        case numeric
        case between
        case playlist
        case fileFormat
        case source
        case date
        case favorite
        /// 一个分数(1–5 星或未评分)。
        case rating
        /// 从几星到几星。
        case ratingRange
    }

    public enum DateValue: Equatable, Sendable {
        case recentDays(Int)
        case exactDate(Date)
    }

    public static let defaultRecentDays = 7
    public static let recentDaysRange = 1...3650

    public static func valueControlKind(
        for field: SmartPlaylistField,
        op: SmartPlaylistOperator
    ) -> ValueControlKind {
        switch field.valueKind {
        case .text:
            switch field {
            case .isInPlaylist: return .playlist
            case .fileFormat: return .fileFormat
            case .sourceID: return .source
            default: return .text
            }
        case .integer, .double:
            if field == .rating { return op == .between ? .ratingRange : .rating }
            return op == .between ? .between : .numeric
        case .date:
            return .date
        case .boolean:
            return .favorite
        }
    }

    public static func supportedOperators(for field: SmartPlaylistField) -> [SmartPlaylistOperator] {
        switch field {
        case .isInPlaylist, .isFavorite, .fileFormat, .sourceID:
            return [.equals, .notEquals]
        default:
            if field.valueKind == .date {
                return [.equals, .notEquals, .greaterThan, .lessThan]
            }
            return SmartPlaylistOperator.allCases.filter { $0.supports(field.valueKind) }
        }
    }

    public static func defaultOperator(for field: SmartPlaylistField) -> SmartPlaylistOperator {
        switch field {
        case .isInPlaylist, .isFavorite, .fileFormat, .sourceID:
            return .equals
        default:
            return field.valueKind == .text ? .contains : .equals
        }
    }

    public static func applyFieldSelection(
        _ newField: SmartPlaylistField,
        to rule: inout SmartPlaylistRule
    ) {
        let oldKind = valueControlKind(for: rule.field, op: rule.op)
        rule.field = newField
        if !supportedOperators(for: newField).contains(rule.op) {
            rule.op = defaultOperator(for: newField)
        }
        let newKind = valueControlKind(for: rule.field, op: rule.op)
        switch newKind {
        case .favorite:
            let normalized = rule.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized != "true" && normalized != "false" {
                rule.value = encodeFavorite(true)
            }
        case .date:
            if oldKind != .date || parseDateValue(rule.value) == nil {
                rule.value = encodeRecentDays(defaultRecentDays)
            }
        case .playlist, .fileFormat, .source, .text:
            if oldKind != newKind {
                rule.value = ""
            }
        case .numeric:
            if oldKind == .between {
                let bounds = betweenBounds(rule.value)
                rule.value = !bounds.lower.isEmpty ? bounds.lower : bounds.upper
            } else if oldKind != .numeric {
                rule.value = ""
            }
        case .between:
            if oldKind != .numeric && oldKind != .between {
                rule.value = ""
            }
        case .rating, .ratingRange:
            if oldKind != .rating && oldKind != .ratingRange { rule.value = "" }
            rule.value = SmartPlaylistRatingPolicy.normalizedValue(rule.value, for: rule.op)
        }
    }

    public static func applyOperatorSelection(
        _ newOp: SmartPlaylistOperator,
        to rule: inout SmartPlaylistRule
    ) {
        let oldOp = rule.op
        rule.op = newOp
        guard rule.field.valueKind == .integer || rule.field.valueKind == .double else { return }
        if rule.field == .rating {
            rule.value = SmartPlaylistRatingPolicy.normalizedValue(rule.value, for: newOp)
            return
        }
        if oldOp == .between && newOp != .between {
            let bounds = betweenBounds(rule.value)
            rule.value = !bounds.lower.isEmpty ? bounds.lower : bounds.upper
        }
    }

    // MARK: - Favorite

    public static func isFavoriteTrue(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "false"
    }

    public static func encodeFavorite(_ isLiked: Bool) -> String {
        isLiked ? "true" : "false"
    }

    // MARK: - Between ("min|max")

    public static func betweenBounds(_ value: String) -> (lower: String, upper: String) {
        let split = value.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let lower = split.first.map(String.init) ?? ""
        let upper = split.count > 1 ? String(split[1]) : ""
        return (lower, upper)
    }

    public static func encodeBetween(lower: String, upper: String) -> String {
        let sanitizedLower = lower.replacingOccurrences(of: "|", with: "")
        let sanitizedUpper = upper.replacingOccurrences(of: "|", with: "")
        let trimmedLower = sanitizedLower.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUpper = sanitizedUpper.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedLower.isEmpty && trimmedUpper.isEmpty {
            return ""
        }
        return "\(sanitizedLower)|\(sanitizedUpper)"
    }

    // MARK: - Date ("days:N" & ISO8601)

    public static func parseDateValue(_ raw: String) -> DateValue? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("days:") {
            let suffix = trimmed.dropFirst("days:".count)
            guard let days = Int(suffix), days >= 0 else { return nil }
            return .recentDays(days)
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return .exactDate(date)
        }
        let standard = ISO8601DateFormatter()
        if let date = standard.date(from: trimmed) {
            return .exactDate(date)
        }
        return nil
    }

    public static func clampedRecentDays(_ days: Int) -> Int {
        min(max(days, recentDaysRange.lowerBound), recentDaysRange.upperBound)
    }

    public static func encodeRecentDays(_ days: Int) -> String {
        "days:\(clampedRecentDays(days))"
    }

    public static func encodeExactDate(_ date: Date, calendar: Calendar = .current) -> String {
        let startOfDay = calendar.startOfDay(for: date)
        return ISO8601DateFormatter().string(from: startOfDay)
    }

    // MARK: - Discrete Picker Resolution

    public static func selectedAudioFormat(for value: String) -> AudioFormat? {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        return AudioFormat(rawValue: normalized)
    }

    public static func formatDisplayName(for value: String, noneLabel: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return noneLabel }
        return selectedAudioFormat(for: trimmed)?.displayName ?? trimmed
    }

    public static func matchingPlaylist(for value: String, in playlists: [Playlist]) -> Playlist? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return playlists.first { $0.id == trimmed }
    }

    public static func playlistDisplayName(
        for value: String,
        playlists: [Playlist],
        noneLabel: String
    ) -> String {
        matchingPlaylist(for: value, in: playlists)?.name ?? noneLabel
    }

    public static func matchingSource(for value: String, in sources: [MusicSource]) -> MusicSource? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return sources.first { $0.id == trimmed }
    }

    public static func sourceDisplayName(
        for value: String,
        sources: [MusicSource],
        noneLabel: String
    ) -> String {
        matchingSource(for: value, in: sources)?.name ?? noneLabel
    }

    // MARK: - Top-Level Rule Group Mutations

    public static func defaultRuleGroup(
        combinator: SmartPlaylistCombinator = .and,
        isExcluded: Bool = false
    ) -> SmartPlaylistRuleGroup {
        SmartPlaylistRuleGroup(
            rules: [SmartPlaylistRule(field: .title, op: .contains, value: "")],
            combinator: combinator,
            isExcluded: isExcluded
        )
    }

    public static func appendTopLevelGroup(
        to groups: inout [SmartPlaylistRuleGroup],
        combinator: SmartPlaylistCombinator = .and,
        isExcluded: Bool = false
    ) {
        groups.append(defaultRuleGroup(combinator: combinator, isExcluded: isExcluded))
    }

    public static func removeTopLevelGroup(
        id: String,
        from groups: inout [SmartPlaylistRuleGroup]
    ) {
        groups.removeAll { $0.id == id }
        if groups.isEmpty {
            groups = [defaultRuleGroup()]
        }
    }

    public static func toggleTopLevelGroupExclusion(
        at index: Int,
        in groups: inout [SmartPlaylistRuleGroup]
    ) {
        guard groups.indices.contains(index) else { return }
        groups[index].isExcluded.toggle()
    }
}
