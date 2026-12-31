import PrimuseKit
import SwiftUI

/// 规则编辑器里「评分」的值:一个分数,或从几星到几星。菜单收起时的样子由两端各自给。
struct SmartRatingValueControl<MenuLabel: View>: View {
    @Binding var value: String
    let op: SmartPlaylistOperator
    @ViewBuilder let menuLabel: (String) -> MenuLabel

    var body: some View {
        Group {
            if op == .between {
                let range = bounds
                HStack(spacing: 8) {
                    menu(range.lowerBound, includesUnrated: false) { lower in
                        value = SmartPlaylistRatingPolicy.encodeRange(lower...max(lower, range.upperBound))
                    }
                    Text(verbatim: "─").foregroundStyle(.secondary)
                    menu(range.upperBound, includesUnrated: false) { upper in
                        value = SmartPlaylistRatingPolicy.encodeRange(min(range.lowerBound, upper)...upper)
                    }
                }
            } else {
                menu(SmartPlaylistRatingPolicy.parse(value) ?? SmartPlaylistRatingPolicy.defaultStars, includesUnrated: true) {
                    value = String($0)
                }
            }
        }
        .onAppear {
            // 存下来的值不是分数(别处写的)时收成菜单上显示的那一个,免得看着选了、其实一首也不匹配。
            if !SmartPlaylistRatingPolicy.isValid(value, for: op) {
                value = SmartPlaylistRatingPolicy.normalizedValue(value, for: op)
            }
        }
    }

    private var bounds: ClosedRange<Int> {
        SmartPlaylistRatingPolicy.range(value)
            ?? SmartPlaylistRatingPolicy.range(SmartPlaylistRatingPolicy.normalizedValue(value, for: .between))
            ?? SmartPlaylistRatingPolicy.stars
    }

    private func menu(_ rating: Int, includesUnrated: Bool, select: @escaping (Int) -> Void) -> some View {
        Menu {
            ForEach(SmartPlaylistRatingPolicy.stars.reversed(), id: \.self) { star in
                Button { select(star) } label: { Text(verbatim: SmartRatingText.label(star)) }
            }
            if includesUnrated {
                Divider()
                Button { select(SmartPlaylistRatingPolicy.unrated) } label: {
                    Text(verbatim: SmartRatingText.label(SmartPlaylistRatingPolicy.unrated))
                }
            }
        } label: {
            menuLabel(SmartRatingText.label(rating))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("smart_field_rating"))
        .accessibilityValue(Text(verbatim: SmartRatingText.spoken(rating)))
    }
}

/// 规则里的分数写成什么。
enum SmartRatingText {
    static func label(_ rating: Int) -> String {
        rating == SmartPlaylistRatingPolicy.unrated ? String(localized: "smart_value_unrated") : String(repeating: "★", count: rating)
    }

    static func spoken(_ rating: Int) -> String {
        rating == SmartPlaylistRatingPolicy.unrated
            ? String(localized: "smart_value_unrated")
            : String(format: String(localized: "library_review_star_format"), rating)
    }

    /// 歌单说明里那一行规则的值。
    static func summary(of rule: SmartPlaylistRule) -> String {
        if let range = SmartPlaylistRatingPolicy.range(rule.value), rule.op == .between {
            return "\(range.lowerBound)–\(range.upperBound)"
        }
        return rule.value == String(SmartPlaylistRatingPolicy.unrated) ? String(localized: "smart_value_unrated") : rule.value
    }
}
