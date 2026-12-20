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
                ForEach(TVHomeChartsBoard.categories, id: \.self) { category in
                    VStack(alignment: .leading, spacing: 6) {
                        Capsule().frame(width: 38, height: 6).padding(.bottom, 2)
                        ForEach(0..<3, id: \.self) { index in
                            HStack(spacing: 5) {
                                Circle().fill(index == 0 ? Color(hex: "#F3D89B") : .white.opacity(0.6))
                                    .frame(width: 4, height: 4)
                                Capsule().opacity(0.58).frame(width: index == 1 ? 33 : 43, height: 4)
                            }
                        }
                    }
                    .padding(.leading, 11)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .background(alignment: .trailing) {
                        TVChartTexture(category: category)
                            .environment(\.colorScheme, .dark)
                            .frame(width: 60)
                            .opacity(0.68)
                    }
                    .background(.white.opacity(0.11))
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
                TVHomeIllustration(tile: 1, sample: true)
                    .frame(width: 280, height: 132)
                    .frame(maxWidth: .infinity, alignment: .trailing)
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
                ForEach([0, 2, 3], id: \.self) { tile in
                    HStack(spacing: 7) {
                        TVHomeIllustration(tile: tile, sample: true)
                            .frame(width: 40, height: 40)
                            .clipShape(.rect(cornerRadius: 5))
                        VStack(alignment: .leading, spacing: 6) {
                            Capsule().frame(width: 48, height: 6)
                            Capsule().opacity(0.45).frame(width: 34, height: 4)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 58)
                    .background(.white.opacity(0.12), in: .rect(cornerRadius: 9))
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
                ForEach(0..<4, id: \.self) { index in
                    HStack(spacing: 5) {
                        TVHomeIllustration(tile: index, sample: true)
                            .frame(width: 28, height: 28)
                            .clipShape(.rect(cornerRadius: 5))
                        VStack(alignment: .leading, spacing: 5) {
                            Capsule().frame(width: 32, height: 4)
                            Capsule().opacity(0.45).frame(width: 22, height: 3)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(.white.opacity(0.1), in: .rect(cornerRadius: 7))
                }
            }
            .frame(height: 54)
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
        }
    }
}

// MARK: - 首页推荐

struct TVHomeRecommendationCard<Artwork: View>: View {
    let title: String
    let artist: String
    var reason = ""
    var compact = false
    let action: () -> Void
    let focus: FocusState<String?>.Binding?
    let id: String?
    @ViewBuilder var artwork: () -> Artwork

    var body: some View {
        let radius: CGFloat = compact ? 22 : 26
        TVFocusButton(radius: radius, scale: 1.025, lift: 0, action: action, focusBinding: focus, focusID: id) { focused in
            HStack(spacing: compact ? 20 : 24) {
                artwork()
                VStack(alignment: .leading, spacing: 9) {
                    Text(verbatim: title)
                        .tvFont(.cardTitle, weight: .bold)
                        .lineLimit(reason.isEmpty ? 2 : 1)
                        .foregroundStyle(TVColor.text)
                    if !artist.isEmpty {
                        Text(verbatim: artist)
                            .tvFont(.caption)
                            .foregroundStyle(TVColor.textMuted)
                            .lineLimit(1)
                    }
                    if !reason.isEmpty {
                        Text(verbatim: reason)
                            .tvFont(.meta)
                            .foregroundStyle(focused ? TVColor.text : TVColor.textMuted)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, compact ? 22 : 26)
            .padding(.vertical, compact ? 22 : 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { TVHomeCardSurface(shape: RoundedRectangle(cornerRadius: radius, style: .continuous)) }
        }
    }
}

enum TVHomeMixItem: Identifiable {
    case album(TVAlbum, String)
    case song(TVSong, String)

    var id: String {
        switch self {
        case .song(let song, _): "mix.song." + song.id
        case .album(let album, _): "mix.album." + album.id
        }
    }

    func matchesCover(_ id: String?) -> Bool {
        switch self {
        case .album(let album, _): album.id == id
        case .song(let song, _): song.albumID == id || "song:" + song.id == id
        }
    }

    static func preview(_ items: [Self], firstCoverID: String?) -> [Self] {
        let preview = Array(items.lazy.filter { !$0.matchesCover(firstCoverID) }.prefix(3))
        return preview.isEmpty ? Array(items.prefix(3)) : preview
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
    var classic = false
    var firstCoverID: String?

    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: String?
    @State private var selectedAlbum: TVAlbum?

    var body: some View {
        if expanded {
            expandedGallery
        } else if cameo {
            cameoStrip
        } else if classic {
            classicShelf
        } else {
            recommendationShelf
        }
    }

    private var classicShelf: some View {
        // 保留整排的所有入口，把首屏上已有的封面移到末尾。
        let ordered = items.filter { !$0.matchesCover(firstCoverID) } + items.filter { $0.matchesCover(firstCoverID) }
        return VStack(alignment: .leading, spacing: 20) {
            Rectangle().fill(TVColor.text.opacity(0.18)).frame(height: 1)
            heading
                .frame(minHeight: 68)
            // tvOS 在滚动区两侧为焦点留出安全区。让滚动区占满屏宽，只给内容加页边距，
            // 否则聚焦首屏第四张就会把整排推走一个页边距。
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: TVSpace.row) {
                    ForEach(ordered) { item in
                        classicCard(item)
                            .containerRelativeFrame(.horizontal) { width, _ in
                                max(1, (width - 2 * TVSpace.pageH - 3 * TVSpace.row) / 4)
                            }
                    }
                }
                .padding(.horizontal, TVSpace.pageH)
            }
            .scrollClipDisabled()
            .padding(.horizontal, -TVSpace.pageH)
            .clipShape(Rectangle().inset(by: -20))
            .focusSection()
            .padding(.bottom, 30)
        }
        #if DEBUG
        .task(id: ordered.first?.id) {
            guard TVDebugLaunch.screen == "homeAI", let first = ordered.first else { return }
            try? await Task.sleep(for: .milliseconds(1500))
            if !Task.isCancelled { links.focus.wrappedValue = first.id }
        }
        #endif
    }

    @ViewBuilder private func classicCard(_ item: TVHomeMixItem) -> some View {
        switch item {
        case .album(let album, _):
            TVAlbumCard(album: album, width: 116, subtitleOverride: item.subtitle, action: links.player,
                        onOpen: { links.album(album, item.id) }, focusBinding: links.focus, focusID: item.id,
                        captionStyle: .homePreview)
        case .song(let song, _):
            TVHomeRecommendationCard(title: item.title, artist: item.artistName, reason: item.reasonText,
                                     compact: true, action: { store.play(song); links.player() },
                                     focus: links.focus, id: item.id) {
                TVBorderlessArtwork(song: song, width: 116, height: 116, cornerRadius: TVRadius.cover)
            }
            .tvFocusedSpeculativeWarmStart(dwellMilliseconds: TVSpeculativeWarmStartCoordinator.cardDwellMilliseconds) { _ in song.id }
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
                    ForEach(items) { posterTile($0) }
                }
            }
            .padding(.horizontal, 70).padding(.vertical, 58)
        }
        .background(TVAmbientBackdrop(tint: TVColor.brandSecondary, tint2: TVColor.brand, strength: 0.65))
        .onExitCommand { dismiss() }
        .modifier(TVAlbumDetailPresenter(album: $selectedAlbum, openPlayer: links.player))
    }

    /// 仅首屏预览避开首张主图。轮播时保持卡片顺序和焦点，完整列表和播放队列沿用原顺序。
    private var recommendationShelf: some View {
        let preview = TVHomeMixItem.preview(items, firstCoverID: firstCoverID)
        return VStack(alignment: .leading, spacing: 22) {
            heading
            if preview.isEmpty {
                if let summary, !summary.isEmpty {
                    Text(summary).tvFont(.caption).foregroundStyle(TVColor.textMuted).lineLimit(2)
                }
            } else {
                HStack(spacing: 26) {
                    ForEach(preview) { recommendationCard($0) }
                    ForEach(preview.count..<3, id: \.self) { _ in Color.clear }
                }
                .focusSection()
                .padding(.bottom, 12)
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
            if !expanded && (!classic || scene != nil) {
                TVPillButton(title: String(localized: "see_all"), systemImage: "chevron.forward",
                             focusBinding: links.focus, focusID: cameo ? "mix.cameo.all" : "mix.all") {
                    links.open(.recommendations, cameo ? "mix.cameo.all" : "mix.all")
                }
            } else if expanded && !items.isEmpty {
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

    private func posterTile(_ item: TVHomeMixItem) -> some View {
        TVFocusButton(
            radius: 22,
            scale: 1.038,
            lift: 4,
            action: { activate(item) },
            focusBinding: $focused,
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
                                .init(color: .black.opacity(0.42), location: 0.54),
                                .init(color: .black.opacity(0.92), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .drawingGroup()

                    VStack(alignment: .leading, spacing: 6) {
                        if !item.reasonText.isEmpty {
                            Label(item.reasonText, systemImage: "sparkles")
                                .tvFont(.meta, weight: .semibold)
                                .foregroundStyle(Color(hex: "#ffd9e2"))
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(.white.opacity(0.14), in: Capsule())
                        }
                        Text(verbatim: item.title)
                            .tvFont(size: 27, weight: .bold, relativeTo: .headline)
                            .lineLimit(1)
                        Text(verbatim: item.artistName)
                            .tvFont(.caption)
                            .foregroundStyle(.white.opacity(isFocused ? 0.95 : 0.80))
                            .lineLimit(1)
                    }
                    .padding(20)
                }
                .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 320)
            .clipShape(.rect(cornerRadius: 22))
        }
    }

    private func recommendationCard(_ item: TVHomeMixItem) -> some View {
        let side: CGFloat = 156
        return TVHomeRecommendationCard(
            title: item.title, artist: item.artistName, reason: item.reasonText,
            action: { activate(item) }, focus: links.focus, id: item.id
        ) {
            switch item {
            case .album(let album, _):
                TVBorderlessArtwork(album: album, width: side, height: side, cornerRadius: 14)
            case .song(let song, _):
                TVBorderlessArtwork(song: song, width: side, height: side, cornerRadius: 14)
            }
        }
        .accessibilityIdentifier("tv.home." + item.id)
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
