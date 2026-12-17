#if os(tvOS)
import SwiftUI
import PrimuseKit

enum TVHomeStyle: String, CaseIterable, Identifiable {
    case charts, recommendations, classic

    static let storageKey = "primuse.tv.homeStyle.v1"
    static let promptedKey = "primuse.tv.homeStylePrompted.v1"
    var id: String { rawValue }

    static func resolved(_ value: String?) -> Self {
        value.flatMap(Self.init(rawValue:)) ?? .classic
    }

    func sections(_ configured: [TVHomeSection]) -> [TVHomeSection] {
        guard self != .classic else { return configured }
        return configured.filter { $0 != .albumPick && !(self == .recommendations && $0 == .recommendations) }
    }

    var title: String {
        switch self {
        case .charts: PMString("ext.tv.homeStyle.charts")
        case .recommendations: PMString("ext.tv.homeStyle.recommendations")
        case .classic: PMString("ext.tv.homeStyle.classic")
        }
    }

    var featureTitle: String {
        switch self {
        case .charts: PMString("library_recommendations_title")
        case .recommendations: TVDiscoveryText.string("ranking")
        case .classic: String(localized: "album_pick_another")
        }
    }

    var featureIcon: String {
        switch self {
        case .charts: "sparkles"
        case .recommendations: "chart.bar.fill"
        case .classic: "arrow.triangle.2.circlepath"
        }
    }

    var summary: String {
        switch self {
        case .charts: PMString("ext.tv.homeStyle.charts.detail")
        case .recommendations: PMString("ext.tv.homeStyle.recommendations.detail")
        case .classic: PMString("ext.tv.homeStyle.classic.detail")
        }
    }

    static func record(_ choice: Self?, launch: Bool, defaults: UserDefaults) {
        if let choice { defaults.set(choice.rawValue, forKey: storageKey) }
        if launch || choice != nil { defaults.set(true, forKey: promptedKey) }
    }
}

/// 一次启动只展示一个样式选择器。首页和导航分别记住用户的回答。
enum TVLaunchStylePrompt: String, Identifiable {
    case home, navigation
    var id: String { rawValue }

    static func pending(defaults: UserDefaults, navigation: Bool?) -> Self? {
        guard let navigation else { return nil }
        if !defaults.bool(forKey: TVHomeStyle.promptedKey),
           defaults.string(forKey: TVHomeStyle.storageKey) == nil { return .home }
        if navigation && !defaults.bool(forKey: TVNavigationStyle.promptedKey) { return .navigation }
        return nil
    }
}

/// 四张插画共享一份纹理。选样时用示意封面,真正的首页从本机曲库取图。
struct TVHomeIllustration: View {
    var tile: Int
    var sample = false

    var body: some View {
        GeometryReader { proxy in
            let side = max(proxy.size.width, proxy.size.height)
            Image(sample ? "TVHomeSample" : "TVHomeCharts")
                .resizable()
                .frame(width: 2 * side + 8, height: 2 * side + 8)
                .offset(x: -2 - CGFloat(tile % 2) * (side + 4) + (proxy.size.width - side) / 2,
                        y: -2 - CGFloat(tile / 2) * (side + 4) + (proxy.size.height - side) / 2)
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

struct TVHomeStylePicker: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(TVHomeStyle.storageKey) private var stored: String?
    @FocusState private var focusedStyle: String?
    var launch = false
    var onClose: (() -> Void)?
    var defaults: UserDefaults = .standard

    private var current: TVHomeStyle { .resolved(stored) }

    private func finish(_ choice: TVHomeStyle?) {
        TVHomeStyle.record(choice, launch: launch, defaults: defaults)
        if let onClose { onClose() } else { dismiss() }
    }

    var body: some View {
        ZStack {
            TVAmbientBackdrop(tint: TVColor.brand, tint2: TVColor.brandSecondary, strength: 0.45)
            TVColor.bg.opacity(0.52).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .firstTextBaseline, spacing: 24) {
                    Text(PMString("ext.tv.homeStyle.title"))
                        .tvFont(.pageTitle)
                    if launch {
                        Spacer(minLength: 0)
                        Text([PMString("ext.tv.settings.eyebrow"), PMString("ext.tv.settings.general"),
                              PMString("ext.tv.homeStyle.title")].joined(separator: "  ›  "))
                            .tvFont(.caption).foregroundStyle(TVColor.textMuted)
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
                Text(PMString("ext.tv.homeStyle.musicScope"))
                    .tvFont(.body).foregroundStyle(TVColor.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: 36) {
                    ForEach(TVHomeStyle.allCases) { style in
                        choice(style)
                    }
                }
                .padding(.vertical, 20)
                .focusSection()
            }
            .frame(maxWidth: 1_476, alignment: .leading)
            .padding(48)
            .foregroundStyle(TVColor.text)
            .tvPanel(radius: 32)
            .defaultFocus($focusedStyle, launch && stored == nil ? TVHomeStyle.charts.rawValue : current.rawValue, priority: .userInitiated)
        }
        .onExitCommand { finish(nil) }
        .accessibilityIdentifier("tv.homeStylePicker")
    }

    private func choice(_ style: TVHomeStyle) -> some View {
        let selected = (!launch || stored != nil) && style == current
        return TVFocusButton(radius: 26, scale: 1.045, lift: 4, action: { finish(style) },
                             focusBinding: $focusedStyle, focusID: style.rawValue) { focused in
            let ink = focused ? TVColor.onFocusFill : TVColor.text
            VStack(alignment: .leading, spacing: 14) {
                TVHomeStylePreview(style: style)
                HStack(spacing: 12) {
                    Text(style.title).tvFont(.cardTitle, weight: .bold).lineLimit(1).minimumScaleFactor(0.75)
                    if selected { Image(systemName: "checkmark.circle.fill") }
                }
                Text(style.summary).tvFont(.caption)
                    .foregroundStyle(ink.opacity(0.78))
                    .lineLimit(3, reservesSpace: true).minimumScaleFactor(0.8)
            }
            .frame(width: 424, alignment: .leading)
            .foregroundStyle(ink)
            .padding(22)
            .background(focused ? TVColor.focusFill : TVColor.surface, in: .rect(cornerRadius: 24))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(style.title))
        .accessibilityHint(Text(style.summary))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier("tv.homeStyle." + style.rawValue)
    }
}

private struct TVHomeStylePreview: View {
    let style: TVHomeStyle

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 12) {
                if style != .classic {
                    TVHomeIllustration(tile: 0, sample: true)
                        .frame(width: 210, height: 145)
                        .mask(LinearGradient(colors: [.white, .white, .clear], startPoint: .leading, endPoint: .trailing))
                }
                VStack(alignment: .leading, spacing: 11) {
                    Capsule().fill(.pink).frame(width: 43, height: 5)
                    Capsule().frame(width: 122, height: 13)
                    Capsule().opacity(0.45).frame(width: 68, height: 6)
                    HStack(spacing: 7) {
                        Image(systemName: "play.fill").font(.system(size: 11)).foregroundStyle(.black)
                            .frame(width: 38, height: 26).background(.white, in: Capsule())
                        Label(style.featureTitle, systemImage: style.featureIcon)
                            .font(.system(size: 13, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
                            .padding(.horizontal, 10).frame(height: 26).background(.white.opacity(0.2), in: Capsule())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if style == .classic {
                    TVHomeIllustration(tile: 0, sample: true).frame(width: 126, height: 126)
                        .clipShape(.rect(cornerRadius: 6))
                }
            }
            .frame(height: 145)
            .padding(.horizontal, style == .classic ? 24 : 0)
            HStack(spacing: 7) {
                ForEach(0..<(style == .classic ? 6 : style == .charts ? 3 : 4), id: \.self) { index in
                    if style == .charts {
                        HStack(spacing: 0) {
                            VStack(alignment: .leading, spacing: 7) {
                                ForEach(0..<3, id: \.self) { row in
                                    Capsule().frame(width: row == 0 ? 41 : 33, height: 4)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            TVHomeIllustration(tile: index).frame(width: 60)
                        }
                        .background([Color.teal, .purple, .orange][index].opacity(0.5))
                        .clipShape(.rect(cornerRadius: 6))
                    } else {
                        TVHomeIllustration(tile: (index + 1) % 4, sample: true)
                            .clipShape(.rect(cornerRadius: 6))
                    }
                }
            }
            .frame(height: 58)
            .padding(.horizontal, 14)
        }
        .frame(width: 424, height: 236)
        .foregroundStyle(.white)
        .background(LinearGradient(colors: [Color(hex: "#552333"), Color(hex: "#12111b")],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipShape(.rect(cornerRadius: 12))
        .accessibilityHidden(true)
    }
}
#endif
