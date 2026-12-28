import Foundation
import PrimuseKit
import SwiftUI

struct DeveloperTipBadgeMedallion: View {
    let badge: DeveloperTipBadge
    let stage: Int
    var reverse = false
    var size: CGFloat = 58

    var body: some View {
        let side = reverse ? "reverse" : "front"
        Image("Tip-\(badge.rawValue)-\(side)-\(max(1, stage))")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct TipFigures {
    let count: String
    let amounts: [String]
    let caption: String

    init(_ stats: DeveloperTipStats, locale: Locale) {
        count = stats.count.formatted(.number.locale(locale))
        caption = String(format: String(localized: "developer_tips_count_format"), count)
        var lines = stats.amounts.keys.sorted().map { code in
            let style = Decimal.FormatStyle.Currency(code: code, locale: locale)
            let value = stats.amounts[code, default: 0]
            return value.formatted(stats.amounts.count > 1 ? style.presentation(.isoCode) : style)
        }
        if stats.missingPrices > 0 {
            if lines.isEmpty {
                lines = ["—"]
            } else {
                lines = lines.map { "≥\u{202F}" + $0 }
            }
        }
        amounts = lines
    }
}

struct DeveloperTipBadgeShowcase: View {
    let summary: DeveloperTipSummary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @State private var selection: DeveloperTipBadge?
    @State private var flipped: Bool

    init(summary: DeveloperTipSummary, flipped: Bool = false) {
        self.summary = summary
        _flipped = State(initialValue: flipped)
    }

    private var heroSize: CGFloat {
        #if os(tvOS)
        312
        #else
        236
        #endif
    }

    private var selected: DeveloperTipBadge? {
        if let selection, summary[selection].count > 0 { return selection }
        return summary.latestBadge
    }

    var body: some View {
        if let badge = selected {
            VStack(spacing: 14) {
                let stats = summary[badge]
                let figures = TipFigures(stats, locale: locale)
                hero(badge, stage: stats.stage, figures: figures)
                if summary.earned.count > 1 {
                    selector(current: badge)
                }
                if flipped {
                    if figures.amounts.count > 2 {
                        figuresRow(title: LocalizedStringKey(badge.localizationKey), figures: figures)
                    }
                    Divider()
                    figuresRow(title: "developer_tips_total", figures: TipFigures(summary.total, locale: locale))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .onChange(of: selected) { _, _ in flipped = false }
        }
    }

    private func hero(_ badge: DeveloperTipBadge, stage: Int, figures: TipFigures) -> some View {
        let action: LocalizedStringKey = flipped ? "developer_tips_front" : "developer_tips_back"
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.52)) { flipped.toggle() }
        } label: {
            VStack(spacing: 8) {
                ZStack {
                    DeveloperTipBadgeMedallion(badge: badge, stage: stage, size: heroSize)
                        .modifier(MedalTurn(angle: flipped ? 180 : 0))
                    ZStack {
                        DeveloperTipBadgeMedallion(badge: badge, stage: stage, reverse: true, size: heroSize)
                        inscription(figures)
                    }
                    .modifier(MedalTurn(angle: flipped ? 0 : -180))
                }
                .shadow(color: .black.opacity(0.15), radius: 7, y: 5)
                Text(LocalizedStringKey(badge.localizationKey)).font(.headline)
                Label(action, systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(LocalizedStringKey(badge.localizationKey)) + Text(" ") + Text(action))
        .accessibilityValue(Text(verbatim: flipped ? ([figures.caption] + figures.amounts).joined(separator: ", ") : ""))
        .accessibilityIdentifier("developerTip.badge.hero")
    }

    private func inscription(_ figures: TipFigures) -> some View {
        VStack(spacing: heroSize * 0.028) {
            inscriptionLine(title: "developer_tips_count", value: figures.count)
            inscriptionLine(
                title: "developer_tips_amount",
                value: figures.amounts.count > 2 ? "…" : figures.amounts.joined(separator: "\n")
            )
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .frame(width: heroSize * 0.365)
    }

    private func inscriptionLine(title: LocalizedStringKey, value: String) -> some View {
        VStack(spacing: 1) {
            Text(title)
                .font(.system(size: heroSize * 0.053, weight: .medium))
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: heroSize * 0.089, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(2)
        }
        .minimumScaleFactor(0.55)
        .frame(height: heroSize * 0.179)
    }

    private func selector(current: DeveloperTipBadge) -> some View {
        HStack(spacing: 10) {
            ForEach(summary.earned) { badge in
                let selected = current == badge
                Button {
                    selection = badge
                    flipped = false
                } label: {
                    VStack(spacing: 5) {
                        DeveloperTipBadgeMedallion(badge: badge, stage: summary[badge].stage, size: heroSize * 0.21)
                            .padding(4)
                            .overlay {
                                if selected { Circle().strokeBorder(Color.accentColor, lineWidth: 2) }
                            }
                        Text(LocalizedStringKey(badge.localizationKey))
                            .font(.caption)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("developerTip.badge.\(badge.rawValue)")
            }
        }
    }

    private func figuresRow(title: LocalizedStringKey, figures: TipFigures) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).fontWeight(.medium)
            Spacer(minLength: 0)
            Text(verbatim: figures.caption)
            Text(verbatim: figures.amounts.joined(separator: "\n"))
                .multilineTextAlignment(.trailing)
                .fontWeight(.semibold)
        }
        .font(.subheadline)
        .monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("developerTip.badge.figures")
    }
}

private struct MedalTurn: AnimatableModifier {
    var angle: Double

    nonisolated var animatableData: Double {
        get { angle }
        set { angle = newValue }
    }

    func body(content: Content) -> some View {
        content
            .opacity(abs(angle) < 90 ? 1 : 0)
            .rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
    }
}
