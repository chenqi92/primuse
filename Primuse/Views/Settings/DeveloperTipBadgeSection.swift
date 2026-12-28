import PrimuseKit
import SwiftUI

struct DeveloperTipBadgeMedallion: View {
    let badge: DeveloperTipBadge
    let isUnlocked: Bool
    var size: CGFloat = 58

    private var symbolName: String {
        switch badge {
        case .firstNote: "music.note"
        case .resonance: "waveform"
        case .goldenVinyl: "opticaldisc.fill"
        case .masterStudio: "crown.fill"
        }
    }

    private var gradientColors: [Color] {
        switch badge {
        case .firstNote:
            [Color(red: 0.84, green: 0.54, blue: 0.34), Color(red: 0.56, green: 0.30, blue: 0.16)]
        case .resonance:
            [Color(red: 0.84, green: 0.88, blue: 0.94), Color(red: 0.50, green: 0.57, blue: 0.67)]
        case .goldenVinyl:
            [Color(red: 0.99, green: 0.85, blue: 0.38), Color(red: 0.80, green: 0.51, blue: 0.08)]
        case .masterStudio:
            [Color(red: 0.95, green: 0.67, blue: 0.82), Color(red: 0.65, green: 0.55, blue: 0.96), Color(red: 0.42, green: 0.33, blue: 0.82)]
        }
    }

    private var rimColor: Color {
        switch badge {
        case .firstNote: Color(red: 0.94, green: 0.72, blue: 0.55)
        case .resonance: Color.white.opacity(0.85)
        case .goldenVinyl: Color(red: 1.0, green: 0.94, blue: 0.68)
        case .masterStudio: Color(red: 0.98, green: 0.84, blue: 0.94)
        }
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                if isUnlocked {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: gradientColors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .shadow(color: gradientColors.last?.opacity(0.32) ?? .clear, radius: size * 0.14, y: size * 0.06)

                    Circle()
                        .strokeBorder(rimColor.opacity(0.75), lineWidth: max(1.5, size * 0.04))
                        .padding(size * 0.07)

                    Image(systemName: symbolName)
                        .font(.system(size: size * 0.40, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                } else {
                    Circle()
                        .fill(Color.secondary.opacity(0.10))
                    Circle()
                        .strokeBorder(Color.secondary.opacity(0.28), lineWidth: max(1, size * 0.03))
                    Image(systemName: symbolName)
                        .font(.system(size: size * 0.38, weight: .medium))
                        .foregroundStyle(.secondary.opacity(0.45))
                }
            }
            .frame(width: size, height: size)

            if isUnlocked {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: max(14, size * 0.28), weight: .semibold))
                    .foregroundStyle(.white, Color.accentColor)
                    .offset(x: 2, y: 2)
            }
        }
        .accessibilityHidden(true)
    }
}

struct DeveloperTipBadgeShowcase: View {
    let ledger: DeveloperTipBadgeLedger
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private var columns: [GridItem] {
        #if os(tvOS) || os(macOS)
        Array(repeating: GridItem(.flexible(), spacing: 14), count: 4)
        #else
        let count = horizontalSizeClass == .regular ? 4 : 2
        return Array(repeating: GridItem(.flexible(), spacing: 14), count: count)
        #endif
    }

    private var medallionSize: CGFloat {
        #if os(tvOS)
        88
        #else
        58
        #endif
    }

    var body: some View {
        LazyVGrid(columns: columns, spacing: 16) {
            ForEach(DeveloperTipBadge.allCases) { badge in
                let unlocked = ledger.isUnlocked(badge)
                VStack(spacing: 8) {
                    DeveloperTipBadgeMedallion(
                        badge: badge,
                        isUnlocked: unlocked,
                        size: medallionSize
                    )
                    Text(LocalizedStringKey(badge.localizationKey))
                        #if os(tvOS)
                        .font(.callout.weight(unlocked ? .semibold : .regular))
                        #else
                        .font(.caption.weight(unlocked ? .semibold : .regular))
                        #endif
                        .foregroundStyle(unlocked ? .primary : .secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("developerTip.badge.\(badge.rawValue)")
            }
        }
        .padding(.vertical, 6)
    }
}
