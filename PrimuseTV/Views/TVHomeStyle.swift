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
        Group {
            switch style {
            case .charts:
                chartsArtboard
            case .recommendations:
                recommendationsArtboard
            case .classic:
                classicArtboard
            }
        }
        .frame(width: 424, height: 236)
        .foregroundStyle(.white)
        .background(backdrop)
        .drawingGroup()
        .clipShape(.rect(cornerRadius: 14))
        .accessibilityHidden(true)
    }

    private var backdrop: LinearGradient {
        switch style {
        case .charts:
            LinearGradient(colors: [Color(hex: "#271b4a"), Color(hex: "#0d2536"), Color(hex: "#0a0b12")],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        case .recommendations:
            LinearGradient(colors: [Color(hex: "#592236"), Color(hex: "#1f1932"), Color(hex: "#0c0c14")],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        case .classic:
            LinearGradient(colors: [Color(hex: "#2e2421"), Color(hex: "#121116")],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    private var chartsArtboard: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    Spacer(minLength: 136)
                    TVHomeIllustration(tile: 0)
                        .frame(width: 288, height: 136)
                        .mask(LinearGradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .white.opacity(0.72), location: 0.34),
                            .init(color: .white, location: 0.68)
                        ], startPoint: .leading, endPoint: .trailing))
                }
                LinearGradient(colors: [.clear, .black.opacity(0.68)], startPoint: .top, endPoint: .bottom)
                HStack(alignment: .bottom, spacing: 10) {
                    Text(verbatim: "01")
                        .font(.system(size: 62, weight: .black, design: .rounded))
                        .italic()
                        .foregroundStyle(LinearGradient(
                            colors: [Color(hex: "#ffe08a"), .white.opacity(0.22)],
                            startPoint: .top, endPoint: .bottom
                        ))
                        .offset(y: 8)
                    VStack(alignment: .leading, spacing: 7) {
                        Capsule().fill(Color(hex: "#ffd479")).frame(width: 44, height: 4)
                        Capsule().frame(width: 118, height: 11)
                        HStack(spacing: 6) {
                            Image(systemName: "play.fill").font(.system(size: 10)).foregroundStyle(.black)
                                .frame(width: 34, height: 22).background(.white, in: Capsule())
                            Label(style.featureTitle, systemImage: style.featureIcon)
                                .font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
                                .padding(.horizontal, 9).frame(height: 22)
                                .background(.white.opacity(0.2), in: Capsule())
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }
            .frame(height: 136)

            HStack(spacing: 8) {
                ForEach(0..<3, id: \.self) { index in
                    ZStack(alignment: .bottomLeading) {
                        HStack(spacing: 2) {
                            TVHomeIllustration(tile: index).frame(maxWidth: .infinity)
                            VStack(spacing: 2) {
                                TVHomeIllustration(tile: (index + 1) % 4, sample: true)
                                TVHomeIllustration(tile: (index + 2) % 4, sample: true)
                            }
                            .frame(width: 40)
                        }
                        LinearGradient(
                            colors: [.black.opacity(0.18), [Color(hex: "#762d4e"), Color(hex: "#31255a"), Color(hex: "#104858")][index].opacity(0.92)],
                            startPoint: .topTrailing, endPoint: .bottomLeading
                        )
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: "0\(index + 1)").font(.system(size: 13, weight: .black)).italic()
                                .foregroundStyle(Color(hex: "#ffe08a"))
                            Capsule().frame(width: 54, height: 5)
                            Capsule().opacity(0.6).frame(width: 36, height: 4)
                        }
                        .padding(9)
                    }
                    .clipShape(.rect(cornerRadius: 8))
                }
            }
            .frame(height: 76)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
    }

    private var recommendationsArtboard: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .leading) {
                HStack(spacing: 3) {
                    Spacer(minLength: 146)
                    TVHomeIllustration(tile: 1, sample: true).frame(width: 148, height: 132)
                    VStack(spacing: 3) {
                        TVHomeIllustration(tile: 2, sample: true)
                        TVHomeIllustration(tile: 3, sample: true)
                    }
                    .frame(width: 124, height: 132)
                }
                .mask(LinearGradient(stops: [
                    .init(color: .clear, location: 0.28),
                    .init(color: .white.opacity(0.75), location: 0.52),
                    .init(color: .white, location: 0.76)
                ], startPoint: .leading, endPoint: .trailing))
                LinearGradient(colors: [.clear, .black.opacity(0.62)], startPoint: .top, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 5) {
                        Capsule().fill(Color(hex: "#ff6b8b")).frame(width: 28, height: 5)
                        Capsule().fill(.white.opacity(0.24)).frame(width: 34, height: 5)
                    }
                    Capsule().frame(width: 132, height: 13)
                    Capsule().opacity(0.5).frame(width: 88, height: 5)
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill").font(.system(size: 10)).foregroundStyle(.black)
                            .frame(width: 34, height: 22).background(.white, in: Capsule())
                        Label(style.featureTitle, systemImage: style.featureIcon)
                            .font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
                            .padding(.horizontal, 9).frame(height: 22)
                            .background(.white.opacity(0.2), in: Capsule())
                    }
                }
                .padding(.horizontal, 16)
            }
            .frame(height: 132)

            HStack(spacing: 8) {
                ZStack(alignment: .bottomLeading) {
                    TVHomeIllustration(tile: 0, sample: true)
                    LinearGradient(colors: [.clear, .black.opacity(0.84)], startPoint: .top, endPoint: .bottom)
                    VStack(alignment: .leading, spacing: 4) {
                        Capsule().fill(Color(hex: "#ff85a1")).frame(width: 32, height: 4)
                        Capsule().frame(width: 86, height: 7)
                    }
                    .padding(10)
                }
                .frame(width: 184)
                .clipShape(.rect(cornerRadius: 9))

                VStack(spacing: 6) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: 6) {
                            ForEach(0..<2, id: \.self) { col in
                                ZStack(alignment: .bottomLeading) {
                                    TVHomeIllustration(tile: (row * 2 + col + 1) % 4, sample: true)
                                    LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                                    Capsule().frame(width: 42, height: 4).padding(7)
                                }
                                .clipShape(.rect(cornerRadius: 7))
                            }
                        }
                    }
                }
            }
            .frame(height: 80)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
    }

    private var classicArtboard: some View {
        VStack(spacing: 10) {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Capsule().frame(width: 42, height: 4)
                    Rectangle().fill(.white.opacity(0.24)).frame(height: 1)
                    Capsule().opacity(0.5).frame(width: 32, height: 4)
                }
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 9) {
                        Capsule().fill(.orange).frame(width: 36, height: 4)
                        Capsule().frame(width: 124, height: 12)
                        Capsule().opacity(0.45).frame(width: 76, height: 5)
                        HStack(spacing: 6) {
                            Image(systemName: "play.fill").font(.system(size: 10)).foregroundStyle(.black)
                                .frame(width: 34, height: 22).background(.white, in: Capsule())
                            Label(style.featureTitle, systemImage: style.featureIcon)
                                .font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
                                .padding(.horizontal, 9).frame(height: 22)
                                .background(.white.opacity(0.2), in: Capsule())
                        }
                    }
                    Spacer(minLength: 0)
                    TVHomeIllustration(tile: 0, sample: true)
                        .frame(width: 104, height: 104)
                        .clipShape(.rect(cornerRadius: 6))
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .frame(height: 146)

            Rectangle().fill(.white.opacity(0.18)).frame(height: 1).padding(.horizontal, 20)

            HStack(spacing: 7) {
                ForEach(0..<6, id: \.self) { index in
                    TVHomeIllustration(tile: (index + 1) % 4, sample: true)
                        .clipShape(.rect(cornerRadius: 5))
                }
            }
            .frame(height: 54)
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
        }
    }
}

// MARK: - 智能推荐优先：不对称 Bento 巨幅海报 + 2×2 组合拼贴 + 横向声波带

enum TVHomeMixItem: Identifiable {
    case album(TVAlbum, String)
    case song(TVSong, String)

    var id: String {
        switch self {
        case .song(let song, _): "mix.song." + song.id
        case .album(let album, _): "mix.album." + album.id
        }
    }

    var title: String {
        switch self {
        case .song(let song, _): song.title
        case .album(let album, _): album.displayTitle
        }
    }

    var artistName: String {
        switch self {
        case .song(let song, _): song.artist
        case .album(let album, _): album.artist
        }
    }

    var reasonText: String {
        switch self {
        case .song(_, let reason), .album(_, let reason): reason
        }
    }

    var subtitle: String {
        switch self {
        case .song(let song, let reason): reason.isEmpty ? song.artist : reason
        case .album(let album, let reason): reason.isEmpty ? album.artist : reason
        }
    }
}

struct TVHomeDiscoveryMix: View {
    let expanded: Bool
    let links: TVHomeLinks
    let items: [TVHomeMixItem]
    let scene: AIRecommendationScene?
    let chooseScene: (AIRecommendationScene) -> Void
    let summary: String?
    var cameo = false

    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: String?
    @State private var selectedAlbum: TVAlbum?

    var body: some View {
        if expanded {
            expandedGallery
        } else if cameo {
            cameoStrip
        } else {
            bentoCollage
        }
    }

    private var expandedGallery: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 30) {
                heading
                if let summary, !summary.isEmpty {
                    Text(summary).tvFont(.body).foregroundStyle(TVColor.textMuted).lineLimit(3)
                }
                if items.isEmpty {
                    ProgressView(PMString("ext.tv.scan.loading"))
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 26), count: 4), spacing: 28) {
                    ForEach(items) { posterTile($0, height: 320, prominent: false) }
                }
            }
            .padding(.horizontal, 70).padding(.vertical, 58)
        }
        .background(TVAmbientBackdrop(tint: TVColor.brandSecondary, tint2: TVColor.brand, strength: 0.65))
        .onExitCommand { dismiss() }
        .modifier(TVAlbumDetailPresenter(album: $selectedAlbum, openPlayer: links.player))
    }

    /// 智能推荐优先核心区：左侧无边框巨幅主推海报 + 右侧 2×2 严密组合拼贴 + 底部横向声轨漫游带
    private var bentoCollage: some View {
        let lead = items.first
        let quad = Array(items.dropFirst().prefix(4))
        let ribbon = Array(items.dropFirst(5).prefix(8))

        return VStack(alignment: .leading, spacing: 22) {
            heading
            if let summary, !summary.isEmpty {
                Text(summary)
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                    .lineLimit(2)
            }

            if let lead {
                if quad.isEmpty {
                    posterTile(lead, height: 420, prominent: true)
                        .focusSection()
                } else {
                    let stageHeight: CGFloat = 412
                    let gap: CGFloat = 20
                    let cellHeight = (stageHeight - gap) / 2
                    HStack(alignment: .top, spacing: gap) {
                        posterTile(lead, height: stageHeight, prominent: true)
                            .frame(maxWidth: .infinity)

                        VStack(spacing: gap) {
                            ForEach(0..<2, id: \.self) { row in
                                HStack(spacing: gap) {
                                    ForEach(0..<2, id: \.self) { col in
                                        let index = row * 2 + col
                                        if index < quad.count {
                                            posterTile(quad[index], height: cellHeight, prominent: false)
                                        } else {
                                            Color.clear.frame(maxWidth: .infinity).frame(height: cellHeight)
                                        }
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .focusSection()
                }
            }

            if !ribbon.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 22) {
                        ForEach(ribbon) { duetRibbonCard($0) }
                    }
                    .padding(.vertical, 14)
                    .padding(.horizontal, 8)
                }
                .scrollClipDisabled()
                .focusSection()
            }
        }
    }

    /// 听歌榜模式下的智能推荐精选客串横幅：宽幅右出血海报卡，区别于常规方形专辑排
    private var cameoStrip: some View {
        VStack(alignment: .leading, spacing: 18) {
            heading
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 24) {
                    ForEach(items.prefix(8)) { item in
                        cameoCard(item)
                    }
                }
                .padding(.vertical, 18)
                .padding(.horizontal, 12)
            }
            .scrollClipDisabled()
            .focusSection()
        }
    }

    private var heading: some View {
        HStack(spacing: 20) {
            Text(scene == nil ? PMString("ext.tv.home.madeForYou") : PMString("library_recommendations_title"))
                .tvFont(expanded ? .pageTitle : .sectionTitle).lineLimit(1).minimumScaleFactor(0.75)
            if let scene {
                TVHomeMenu(title: scene.localizedName, icon: "sparkles") {
                    ForEach(AIRecommendationScene.allCases, id: \.self) { option in
                        Button(option.localizedName) { chooseScene(option) }
                    }
                }
            }
            Spacer()
            if !expanded {
                TVPillButton(title: String(localized: "see_all"), systemImage: "chevron.forward",
                             focusBinding: links.focus, focusID: cameo ? "mix.cameo.all" : "mix.all") {
                    links.open(.recommendations, cameo ? "mix.cameo.all" : "mix.all")
                }
            } else if !items.isEmpty {
                TVPillButton(title: PMString("ext.tv.home.playAll"), systemImage: "play.fill", style: .solid) {
                    let ids = items.flatMap { item -> [String] in
                        switch item {
                        case .song(let song, _): [song.id]
                        case .album(let album, _): store.albumPlaybackSongIDs(album.id)
                        }
                    }
                    var seen = Set<String>()
                    if store.playResolvedQueue(songIDs: ids.filter { seen.insert($0).inserted }, shuffled: false) {
                        links.player()
                    }
                }
            }
        }
        .foregroundStyle(TVColor.text)
    }

    private func activate(_ item: TVHomeMixItem) {
        switch item {
        case .album(let album, _):
            if expanded { selectedAlbum = album } else { links.album(album, item.id) }
        case .song(let song, _):
            let ids = items.compactMap { if case .song(let entry, _) = $0 { return entry.id }; return nil }
            if store.playResolvedQueue(songIDs: ids, shuffled: false, startingAt: song.id) { links.player() }
        }
    }

    private func itemTint(_ item: TVHomeMixItem) -> Color {
        switch item {
        case .album(let album, _): album.tint
        case .song(let song, _): store.albumOf(song)?.tint ?? TVColor.brand
        }
    }

    private func posterTile(_ item: TVHomeMixItem, height: CGFloat, prominent: Bool) -> some View {
        let radius: CGFloat = prominent ? 28 : 22
        return TVFocusButton(
            radius: radius,
            scale: prominent ? 1.028 : 1.038,
            lift: 4,
            action: { activate(item) },
            focusBinding: expanded ? $focused : links.focus,
            focusID: item.id
        ) { isFocused in
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                ZStack(alignment: .bottomLeading) {
                    ZStack {
                        switch item {
                        case .album(let album, _):
                            TVBorderlessArtwork(album: album, width: w, height: h)
                        case .song(let song, _):
                            TVBorderlessArtwork(song: song, width: w, height: h)
                        }

                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.12),
                                .init(color: .black.opacity(prominent ? 0.34 : 0.42), location: 0.54),
                                .init(color: .black.opacity(0.92), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .drawingGroup()

                    VStack(alignment: .leading, spacing: prominent ? 10 : 6) {
                        if !item.reasonText.isEmpty {
                            Label(item.reasonText, systemImage: "sparkles")
                                .tvFont(.meta, weight: .semibold)
                                .foregroundStyle(Color(hex: "#ffd9e2"))
                                .lineLimit(prominent ? 2 : 1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(.white.opacity(0.14), in: Capsule())
                        }
                        Text(verbatim: item.title)
                            .tvFont(
                                size: prominent ? 40 : 27,
                                weight: .bold,
                                design: prominent ? .serif : .default,
                                relativeTo: prominent ? .title2 : .headline
                            )
                            .lineLimit(prominent ? 2 : 1)
                        Text(verbatim: item.artistName)
                            .tvFont(prominent ? .body : .caption)
                            .foregroundStyle(.white.opacity(isFocused ? 0.95 : 0.80))
                            .lineLimit(1)
                    }
                    .padding(prominent ? 32 : 20)
                }
                .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .clipShape(.rect(cornerRadius: radius))
        }
    }

    private func duetRibbonCard(_ item: TVHomeMixItem) -> some View {
        let id = "ribbon." + item.id
        return TVFocusButton(
            radius: 20,
            scale: 1.03,
            lift: 2,
            action: { activate(item) },
            focusBinding: links.focus,
            focusID: id
        ) { isFocused in
            HStack(spacing: 18) {
                Group {
                    switch item {
                    case .album(let album, _):
                        TVBorderlessArtwork(album: album, width: 124, height: 124)
                    case .song(let song, _):
                        TVBorderlessArtwork(song: song, width: 124, height: 124)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: item.title)
                        .tvFont(.cardTitle, weight: .bold)
                        .foregroundStyle(isFocused ? TVColor.onFocusFill : TVColor.text)
                        .lineLimit(1)
                    Text(verbatim: item.artistName)
                        .tvFont(.caption)
                        .foregroundStyle(isFocused ? TVColor.onFocusFill.opacity(0.75) : TVColor.textMuted)
                        .lineLimit(1)
                    if !item.reasonText.isEmpty {
                        Label(item.reasonText, systemImage: "sparkles")
                            .tvFont(.meta, weight: .semibold)
                            .foregroundStyle(isFocused ? TVColor.onFocusFill.opacity(0.88) : TVColor.brand)
                            .lineLimit(1)
                    }
                }
                .padding(.trailing, 22)
                Spacer(minLength: 0)
            }
            .frame(width: 440, height: 124)
            .background(isFocused ? TVColor.focusFill : TVColor.cardElev)
            .clipShape(.rect(cornerRadius: 20))
        }
    }

    private func cameoCard(_ item: TVHomeMixItem) -> some View {
        let id = "cameo." + item.id
        let tint = itemTint(item)
        return TVFocusButton(
            radius: 22,
            scale: 1.035,
            lift: 4,
            action: { activate(item) },
            focusBinding: links.focus,
            focusID: id
        ) { _ in
            ZStack(alignment: .leading) {
                LinearGradient(
                    colors: [tint.opacity(0.85), Color(hex: "#11121a")],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Group {
                    switch item {
                    case .album(let album, _):
                        TVBorderlessArtwork(album: album, width: 256, height: 214)
                    case .song(let song, _):
                        TVBorderlessArtwork(song: song, width: 256, height: 214)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .mask(LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .white.opacity(0.68), location: 0.42),
                    .init(color: .white, location: 0.76)
                ], startPoint: .leading, endPoint: .trailing))

                LinearGradient(colors: [.black.opacity(0.46), .clear], startPoint: .leading, endPoint: .trailing)

                VStack(alignment: .leading, spacing: 8) {
                    if !item.reasonText.isEmpty {
                        Label(item.reasonText, systemImage: "sparkles")
                            .tvFont(.meta, weight: .semibold)
                            .foregroundStyle(Color(hex: "#ffe0e9"))
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    Text(verbatim: item.title)
                        .tvFont(.cardTitle, weight: .bold)
                        .lineLimit(1)
                    Text(verbatim: item.artistName)
                        .tvFont(.caption)
                        .foregroundStyle(.white.opacity(0.82))
                        .lineLimit(1)
                }
                .padding(24)
                .frame(width: 286, alignment: .leading)
            }
            .foregroundStyle(.white)
            .frame(width: 446, height: 214)
            .drawingGroup()
            .clipShape(.rect(cornerRadius: 22))
        }
    }
}
#endif
