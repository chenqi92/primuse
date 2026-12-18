#if os(tvOS)
import SwiftUI
import PrimuseKit

extension EnvironmentValues {
    @Entry var tvHomeCanRotate = true
}

enum TVHomeRotation {
    static let limit = 6

    static func candidates(first: String, picks: [String]) -> [String] {
        var result = [first]
        for id in picks where !result.contains(id) {
            result.append(id)
            if result.count == limit { break }
        }
        return result
    }

    static func next(in ids: [String], current: String, by delta: Int) -> String? {
        guard ids.count > 1 else { return nil }
        let index = ids.firstIndex(of: current) ?? 0
        return ids[(index + delta % ids.count + ids.count) % ids.count]
    }

    static func canAdvance(count: Int, visible: Bool, automatic: Bool, focus: String?) -> Bool {
        count > 1 && visible && automatic && (focus == nil || focus?.hasPrefix(TVHomeStageFocus.rotatePrefix) == true)
    }
}

/// 主舞台自己那几颗按钮的焦点编号。从舞台上打开的页关掉时，首页把记住的编号写进外层焦点，舞台只接走这几个。
/// 流派卡片、自由画布的「添加」也以 `home.` 开头：接走它们会把焦点从那一排拽回来，在「最近播放」下面就移不下去。
enum TVHomeStageFocus {
    static let rotatePrefix = "home.rotate."
    private static let buttons: Set<String> = ["home.play", "home.feature", "home.shuffle", "home.more"]

    static func owns(_ id: String) -> Bool {
        buttons.contains(id) || id.hasPrefix(rotatePrefix)
    }
}

/// 双模式无边框全出血主舞台：
/// - `recommendations`（智能推荐优先）：无边框三联拼贴海报画境 + 衬线音乐策展排版 + 实时场景切换；
/// - `charts`（听歌榜优先）：无边框榜首巨幕海报 + 建筑感巨型名次雕塑字 + 右侧实时三甲领奖台连拼。
struct TVHomeSpotlight: View {
    let snapshot: TVHomeHeroSnapshot
    let style: TVHomeStyle
    let links: TVHomeLinks
    var chartsBoard: TVHomeChartsBoard? = nil
    var recommendedAlbumIDs: [String] = []
    var recommendedReasons: [String: String] = [:]
    var mixCompanions: [TVHomeMixItem] = []
    var scene: AIRecommendationScene? = nil
    var chooseScene: ((AIRecommendationScene) -> Void)? = nil
    var onPaletteChange: ((Color, Color) -> Void)? = nil
    /// 舞台上沿到屏幕上沿的距离（顶栏、侧栏标签让出的安全区）。光晕和海报往上多铺这么高，铺到顶栏底下；
    /// 文字和按钮照旧排在舞台里。外面的纵向滚动不裁边（`scrollClipDisabled`），不然铺上去的部分被裁掉。
    var topBleed: CGFloat = 0

    @Environment(TVStore.self) private var store
    @Environment(\.tvHomeCanRotate) private var enabled
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @AppStorage("primuse.tv.homeAutoRotate.v1") private var autoRotate = true

    @State private var selectedAlbum: Album?
    @State private var selectedChartSlideID: String?
    @State private var visible = false
    @State private var pendingMedley: [String]?
    @State private var anchor = Date.now
    @FocusState private var menuFocused: Bool
    @FocusState private var stageFocus: String?
    @Namespace private var spotlightScope

    private struct Dwell: Equatable {
        let mode: String
        let item: String
        let running: Bool
    }

    // MARK: - 推荐模式候选池

    private var recommendationIDs: [String] {
        guard let first = recommendedAlbumIDs.first(where: { store.library.visibleAlbum(id: $0) != nil })
                ?? snapshot.heroAlbum?.id else { return [] }
        var picks = recommendedAlbumIDs
        let localPicks = AlbumRecommendationService.shared.picks
        if localPicks.count > 1 {
            picks.append(contentsOf: localPicks.prefix(TVHomeRotation.limit).map(\.albumID))
        } else {
            picks.append(contentsOf: store.recommended.prefix(TVHomeRotation.limit).map(\.id))
        }
        if let heroID = snapshot.heroAlbum?.id {
            picks.append(heroID)
        }
        return TVHomeRotation.candidates(first: first, picks: picks)
    }

    private var chartSlides: [TVHomeChartSlide] {
        guard style == .charts, let chartsBoard else { return [] }
        return chartsBoard.slides(store: store, fallback: snapshot)
    }

    var body: some View {
        if style == .charts {
            chartsStageBody
        } else {
            recommendationsStageBody
        }
    }

    // MARK: - 智能推荐优先：无边框三联拼贴画境主舞台

    private var recommendationsStageBody: some View {
        let candidates = recommendationIDs
        let resolvedSelection: Album? = {
            if let selectedAlbum, candidates.contains(selectedAlbum.id) { return selectedAlbum }
            if let firstID = candidates.first, firstID != snapshot.hero.id {
                return store.library.visibleAlbum(id: firstID)
            }
            return nil
        }()
        let album = resolvedSelection.map(store.albumMapper.map) ?? snapshot.hero
        let index = candidates.firstIndex(of: album.id) ?? 0
        let automatic = autoRotate && !reduceMotion && !voiceOver
        let run = TVHomeRotation.canAdvance(
            count: candidates.count,
            visible: visible && enabled && phase == .active && !menuFocused,
            automatic: automatic,
            focus: stageFocus
        )
        let dwell = Dwell(mode: "rec", item: album.id, running: run)
        let pick = AlbumRecommendationService.shared.picks.first { $0.albumID == album.id }
        let reason = recommendedReasons[album.id]
            ?? pick?.reason.text
            ?? (album.id == snapshot.hero.id ? snapshot.reason : nil)
        let companions = companionArtworks(excluding: album.id, candidates: candidates, after: index)
        let specs = recommendationSpecs(album: album, selection: resolvedSelection)

        return GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let height = max(1, geometry.size.height)
            let canvasHeight = height + topBleed
            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    stageAmbientGlow(primary: album.tint, secondary: album.tint2, width: width, height: canvasHeight)

                    recommendationPosterCollage(album: album, companions: companions, width: width, height: canvasHeight)
                        .id(album.id)
                        .transition(.opacity)

                    textContrastAura(width: width, height: height)
                        .padding(.top, topBleed)
                }
                .frame(width: width, height: canvasHeight)
                .mask { Self.stageBottomFade }
                .drawingGroup()
                .allowsHitTesting(false)
                .padding(.top, -topBleed)

                VStack(alignment: .leading, spacing: 13) {
                    HStack(spacing: 12) {
                        Capsule()
                            .fill(album.tint)
                            .frame(width: 32, height: 5)
                        Label(scene?.localizedName ?? snapshot.eyebrow, systemImage: "sparkles")
                            .tvFont(.caption, weight: .bold)
                            .foregroundStyle(TVColor.text.opacity(0.90))
                            .lineLimit(1)
                    }

                    Text(album.displayTitle)
                        .tvFont(size: 72, weight: .bold, design: .serif, relativeTo: .largeTitle)
                        .tracking(-0.8)
                        .lineLimit(2)
                        .minimumScaleFactor(0.66)

                    HStack(spacing: 14) {
                        if !album.artist.isEmpty {
                            Text(album.artist)
                                .tvFont(size: 30, weight: .medium, relativeTo: .title3)
                                .foregroundStyle(TVColor.textMuted)
                                .lineLimit(1)
                        }
                        if !specs.isEmpty {
                            HStack(spacing: 8) {
                                ForEach(specs, id: \.self) { token in
                                    stageMicroPill(token)
                                }
                            }
                        }
                    }

                    if let reason, !reason.isEmpty {
                        HStack(alignment: .top, spacing: 14) {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(album.tint)
                                .frame(width: 4, height: 42)
                            Text(reason)
                                .tvFont(size: 24, design: .serif, relativeTo: .caption)
                                .foregroundStyle(TVColor.text.opacity(0.90))
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 2)
                    }

                    recommendationActions(album: album, pick: pick)
                        .padding(.top, 10)

                    if candidates.count > 1 {
                        rotationBar(
                            count: candidates.count,
                            index: index,
                            running: run,
                            onStep: { moveRecommendation(by: $0, candidates: candidates, current: album.id) }
                        )
                        .padding(.top, 4)
                    }
                }
                .foregroundStyle(TVColor.text)
                .frame(width: min(880, width * 0.48), alignment: .leading)
                .padding(.leading, TVSpace.pageH)
                .padding(.top, 22)
            }
            .frame(width: width, height: height)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 504)
        .defaultFocus($stageFocus, candidates.count > 1 ? "home.rotate.previous" : "home.play")
        .focusScope(spotlightScope)
        .focusSection()
        .onChange(of: links.focus.wrappedValue) { _, external in
            guard let external, TVHomeStageFocus.owns(external) else { return }
            stageFocus = external
            links.focus.wrappedValue = nil
        }
        .modifier(spotlightLifecycle(dwell: dwell, albumTint: album.tint, albumTint2: album.tint2) {
            moveRecommendation(by: 1, candidates: recommendationIDs, current: album.id)
        })
        .onChange(of: snapshot.hero.id) { _, _ in selectedAlbum = nil }
        .modifier(TVMedleyConfirmation(pendingIDs: $pendingMedley, onStarted: links.player))
    }

    // MARK: - 听歌榜优先：无边框榜首巨幕海报 + 右侧三甲领奖台连拼主舞台

    private var chartsStageBody: some View {
        let slides = chartSlides
        let slideIDs = slides.map(\.id)
        let activeSlide = selectedChartSlideID.flatMap { id in slides.first(where: { $0.id == id }) }
            ?? slides.first
            ?? TVHomeChartSlide(
                id: "empty", category: .songs, rankID: nil, ordinal: 1,
                eyebrow: PMString("ext.tv.homeStyle.myCharts"),
                title: snapshot.hero.displayTitle, subtitle: snapshot.hero.artist,
                badgeText: nil, isHighlightBadge: false, playCount: 0, listenedMinutes: 0,
                songCount: snapshot.displayedSongCount, song: snapshot.heroSong,
                album: snapshot.heroAlbum ?? snapshot.hero, artist: nil,
                firstSongID: snapshot.heroSong?.id,
                tint: snapshot.hero.tint, tint2: snapshot.hero.tint2, podium: []
            )
        let index = slideIDs.firstIndex(of: activeSlide.id) ?? 0
        let automatic = autoRotate && !reduceMotion && !voiceOver
        let run = TVHomeRotation.canAdvance(
            count: slideIDs.count,
            visible: visible && enabled && phase == .active && !menuFocused,
            automatic: automatic,
            focus: stageFocus
        )
        let dwell = Dwell(mode: "charts", item: activeSlide.id, running: run)
        let hasPodium = activeSlide.podium.count >= 2
        let chartTokens = chartMetricTokens(for: activeSlide)

        return GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let height = max(1, geometry.size.height)
            let canvasHeight = height + topBleed
            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    stageAmbientGlow(primary: activeSlide.tint, secondary: activeSlide.tint2, width: width, height: canvasHeight)

                    chartChampionBackdrop(slide: activeSlide, width: width, height: canvasHeight)
                        .id(activeSlide.id)
                        .transition(.opacity)

                    textContrastAura(width: width, height: height)
                        .padding(.top, topBleed)

                    if hasPodium {
                        chartPodiumWing(slide: activeSlide)
                            .padding(.trailing, TVSpace.pageH)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                            .padding(.top, topBleed)
                    }
                }
                .frame(width: width, height: canvasHeight)
                .mask { Self.stageBottomFade }
                .drawingGroup()
                .allowsHitTesting(false)
                .padding(.top, -topBleed)

                // 左下主视觉区：建筑感巨型名次字 + 冠军主标题 + 统计微胶囊 + 操控栏
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center, spacing: 14) {
                        Label(activeSlide.eyebrow, systemImage: "chart.bar.fill")
                            .tvFont(.caption, weight: .bold)
                            .foregroundStyle(Color(hex: "#ffe394"))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(.black.opacity(0.44), in: Capsule())

                        if let badge = activeSlide.badgeText, !badge.isEmpty {
                            Text(verbatim: badge)
                                .tvFont(.meta, weight: .bold)
                                .foregroundStyle(activeSlide.isHighlightBadge ? .black : .white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(
                                    activeSlide.isHighlightBadge ? Color(hex: "#ffd97d") : .white.opacity(0.18),
                                    in: Capsule()
                                )
                        }
                    }

                    HStack(alignment: .lastTextBaseline, spacing: 20) {
                        Text(verbatim: String(format: "%02d", activeSlide.ordinal))
                            .font(.system(size: 136, weight: .black, design: .rounded))
                            .monospacedDigit()
                            .italic()
                            .tracking(-6)
                            .foregroundStyle(LinearGradient(
                                colors: activeSlide.ordinal == 1
                                    ? [Color(hex: "#ffe494"), Color(hex: "#d68b38").opacity(0.32)]
                                    : [TVColor.text.opacity(0.88), TVColor.text.opacity(0.18)],
                                startPoint: .top,
                                endPoint: .bottom
                            ))
                            .lineLimit(1)
                            .fixedSize()
                            .offset(y: 12)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 8) {
                            Text(activeSlide.title)
                                .tvFont(size: 68, weight: .heavy, relativeTo: .largeTitle)
                                .tracking(-1.0)
                                .lineLimit(2)
                                .minimumScaleFactor(0.62)
                            if !activeSlide.subtitle.isEmpty {
                                Text(activeSlide.subtitle)
                                    .tvFont(size: 30, weight: .medium, relativeTo: .title3)
                                    .foregroundStyle(TVColor.textMuted)
                                    .lineLimit(1)
                            }
                        }
                    }

                    if !chartTokens.isEmpty {
                        HStack(spacing: 10) {
                            ForEach(chartTokens, id: \.self) { token in
                                stageMicroPill(token)
                            }
                        }
                    }

                    chartActions(slide: activeSlide)
                        .padding(.top, 12)

                    if slideIDs.count > 1 {
                        rotationBar(
                            count: slideIDs.count,
                            index: index,
                            running: run,
                            onStep: { moveChart(by: $0, slideIDs: slideIDs, current: activeSlide.id) }
                        )
                        .padding(.top, 6)
                    }
                }
                .foregroundStyle(TVColor.text)
                .frame(width: hasPodium ? min(960, width * 0.54) : min(1060, width * 0.60), alignment: .leading)
                .padding(.leading, TVSpace.pageH)
                .padding(.bottom, 16)
            }
            .frame(width: width, height: height)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 528)
        .defaultFocus($stageFocus, slideIDs.count > 1 ? "home.rotate.previous" : "home.play")
        .focusScope(spotlightScope)
        .focusSection()
        .onChange(of: links.focus.wrappedValue) { _, external in
            guard let external, TVHomeStageFocus.owns(external) else { return }
            stageFocus = external
            links.focus.wrappedValue = nil
        }
        .modifier(spotlightLifecycle(dwell: dwell, albumTint: activeSlide.tint, albumTint2: activeSlide.tint2) {
            moveChart(by: 1, slideIDs: chartSlides.map(\.id), current: activeSlide.id)
        })
        .onChange(of: chartsBoard?.period) { _, _ in selectedChartSlideID = nil }
        .modifier(TVMedleyConfirmation(pendingIDs: $pendingMedley, onStarted: links.player))
    }

    // MARK: - 无边框海报画布与遮罩融边

    private enum CompanionCover: Identifiable {
        case album(TVAlbum)
        case song(TVSong)

        var id: String {
            switch self {
            case .album(let a): "a." + a.id
            case .song(let s): "s." + s.id
            }
        }
    }

    private func companionArtworks(excluding activeAlbumID: String, candidates: [String], after index: Int) -> [CompanionCover] {
        var output: [CompanionCover] = []
        var used = Set([activeAlbumID])
        if candidates.count > 1 {
            for step in 1..<candidates.count {
                let nextID = candidates[(index + step) % candidates.count]
                guard used.insert(nextID).inserted, let album = store.album(nextID) else { continue }
                output.append(.album(album))
                if output.count == 2 { return output }
            }
        }
        for item in mixCompanions {
            switch item {
            case .album(let album, _) where used.insert(album.id).inserted:
                output.append(.album(album))
            case .song(let song, _) where used.insert(song.albumID.isEmpty ? song.id : song.albumID).inserted:
                output.append(.song(song))
            default:
                break
            }
            if output.count == 2 { break }
        }
        return output
    }

    private func stageAmbientGlow(primary: Color, secondary: Color, width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            RadialGradient(
                colors: [primary.opacity(colorScheme == .dark ? 0.46 : 0.24), .clear],
                center: UnitPoint(x: 0.70, y: 0.42),
                startRadius: 10,
                endRadius: width * 0.56
            )
            RadialGradient(
                colors: [secondary.opacity(colorScheme == .dark ? 0.36 : 0.18), .clear],
                center: UnitPoint(x: 0.36, y: 0.24),
                startRadius: 10,
                endRadius: width * 0.44
            )
        }
        .frame(width: width, height: height)
        .allowsHitTesting(false)
    }

    /// 智能推荐主舞台：大幅无边框主封面 + 右翼双层推荐封面无缝贴边出血拼接，四周 Alpha 羽化融入背景无硬框
    private func recommendationPosterCollage(
        album: TVAlbum,
        companions: [CompanionCover],
        width: CGFloat,
        height: CGFloat
    ) -> some View {
        let canvasW = width * 0.66
        let gap: CGFloat = 6
        let subSide: CGFloat = (height - gap) / 2
        let mainSide: CGFloat = height

        return ZStack(alignment: .trailing) {
            Group {
                if let song = snapshot.heroSong, album.id == snapshot.hero.id {
                    TVBorderlessArtwork(song: song, width: canvasW, height: height, showsPlaceholder: false, maxSampleSide: 280)
                } else {
                    TVBorderlessArtwork(album: album, width: canvasW, height: height, showsPlaceholder: false, maxSampleSide: 280)
                }
            }
            .opacity(colorScheme == .dark ? 0.30 : 0.18)

            HStack(alignment: .center, spacing: gap) {
                Group {
                    if let song = snapshot.heroSong, album.id == snapshot.hero.id {
                        TVBorderlessArtwork(song: song, width: mainSide, height: mainSide)
                    } else {
                        TVBorderlessArtwork(album: album, width: mainSide, height: mainSide)
                    }
                }

                if !companions.isEmpty {
                    VStack(spacing: gap) {
                        ForEach(companions) { companion in
                            Group {
                                switch companion {
                                case .album(let compAlbum):
                                    TVBorderlessArtwork(album: compAlbum, width: subSide + 54, height: subSide)
                                case .song(let compSong):
                                    TVBorderlessArtwork(song: compSong, width: subSide + 54, height: subSide)
                                }
                            }
                            .opacity(0.92)
                        }
                        if companions.count == 1 {
                            TVBorderlessArtwork(album: album, width: subSide + 54, height: subSide)
                                .opacity(0.50)
                        }
                    }
                }
            }
        }
        .frame(width: canvasW, height: height)
        .mask {
            spotlightFeatherMask(horizontalStops: [
                .init(color: .clear, location: 0.0),
                .init(color: .white.opacity(0.32), location: 0.18),
                .init(color: .white.opacity(0.88), location: 0.36),
                .init(color: .white, location: 0.52),
                .init(color: .white, location: 1.0)
            ])
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// 听歌榜主舞台：全出血无边框冠军巨幅海报（艺人榜自动叠加巨幅圆形肖像徽章）
    private func chartChampionBackdrop(slide: TVHomeChartSlide, width: CGFloat, height: CGFloat) -> some View {
        let canvasW = width * 0.68
        return ZStack {
            TVBorderlessArtwork(album: slide.album, song: slide.song, width: canvasW, height: height, showsPlaceholder: false)
                .opacity(slide.artist != nil ? 0.52 : 0.94)

            if let artist = slide.artist {
                // 肖像按舞台本身的高度定大小、居中在舞台里，不跟着往上铺到顶栏底下。
                TVArtistArtworkView(artist: artist, size: min(370, (height - topBleed) * 0.66))
                    .shadow(color: .black.opacity(0.62), radius: 36, y: 16)
                    .offset(x: slide.podium.count >= 2 ? -110 : 20, y: topBleed / 2)
            }
        }
        .frame(width: canvasW, height: height)
        .mask {
            spotlightFeatherMask(horizontalStops: [
                .init(color: .clear, location: 0.0),
                .init(color: .white.opacity(0.38), location: 0.24),
                .init(color: .white.opacity(0.92), location: 0.50),
                .init(color: .white, location: 1.0)
            ])
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private static let verticalFeatherStops: [Gradient.Stop] = [
        .init(color: .clear, location: 0.0),
        .init(color: .white.opacity(0.72), location: 0.09),
        .init(color: .white, location: 0.20),
        .init(color: .white, location: 0.72),
        .init(color: .white.opacity(0.36), location: 0.89),
        .init(color: .clear, location: 1.0)
    ]

    /// 光晕和托字的暗晕比舞台大，在舞台下沿淡出，不在舞台底边切出一道硬线。
    private static let stageBottomFade = LinearGradient(
        stops: [.init(color: .black, location: 0.88), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)

    /// 铺到屏幕上沿时海报一直画到顶上，只略压淡一点托住顶栏的字，不再在舞台上沿淡没成一条空白。
    private static let bleedingFeatherStops: [Gradient.Stop] = [
        .init(color: .white.opacity(0.62), location: 0.0),
        .init(color: .white, location: 0.12),
        .init(color: .white, location: 0.74),
        .init(color: .white.opacity(0.36), location: 0.90),
        .init(color: .clear, location: 1.0)
    ]

    /// 将水平渐隐与垂直羽化合并到单层 Canvas 遮罩，消除嵌套 `.mask` 产生的第二套 4K 离屏纹理。
    private func spotlightFeatherMask(horizontalStops: [Gradient.Stop]) -> some View {
        let verticalStops = topBleed > 0 ? Self.bleedingFeatherStops : Self.verticalFeatherStops
        return Canvas(rendersAsynchronously: false) { context, size in
            let rect = CGRect(origin: .zero, size: size)
            context.fill(
                Path(rect),
                with: .linearGradient(
                    Gradient(stops: horizontalStops),
                    startPoint: .zero,
                    endPoint: CGPoint(x: size.width, y: 0)
                )
            )
            context.blendMode = .destinationIn
            context.fill(
                Path(rect),
                with: .linearGradient(
                    Gradient(stops: verticalStops),
                    startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )
        }
    }

    /// 仅在左侧排版核心区垫一团径向柔暗光晕托住文字对比度，绝不画满幅纯黑矩形框，从而彻底消除边框线。
    private func textContrastAura(width: CGFloat, height: CGFloat) -> some View {
        RadialGradient(
            colors: [
                TVColor.bg.opacity(colorScheme == .dark ? 0.68 : 0.82),
                TVColor.bg.opacity(colorScheme == .dark ? 0.34 : 0.46),
                .clear
            ],
            center: UnitPoint(x: 0.22, y: 0.52),
            startRadius: 20,
            endRadius: width * 0.46
        )
        .frame(width: width, height: height)
        .allowsHitTesting(false)
    }

    /// 听歌榜主舞台右侧三甲实时连拼翼
    private func chartPodiumWing(slide: TVHomeChartSlide) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(slide.category.chartTitle)
                .tvFont(.meta, weight: .bold)
                .tracking(1.2)
                .foregroundStyle(.white.opacity(0.72))
                .padding(.horizontal, 6)

            ForEach(slide.podium) { entry in
                let isCurrent = entry.ordinal == slide.ordinal
                HStack(spacing: 14) {
                    Text(verbatim: "0\(entry.ordinal)")
                        .tvFont(size: 24, weight: .black, design: .rounded, relativeTo: .caption)
                        .monospacedDigit()
                        .italic()
                        .foregroundStyle(entry.ordinal == 1 ? Color(hex: "#ffe08a") : .white.opacity(0.84))
                        .frame(width: 34, alignment: .leading)

                    if let artist = entry.artist {
                        TVArtistArtworkView(artist: artist, size: 64)
                    } else {
                        TVBorderlessArtwork(album: entry.album, song: entry.song, width: 64, height: 64, cornerRadius: 10)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: entry.title)
                            .tvFont(.caption, weight: .bold)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(String(format: TVDiscoveryText.string("play_count"), entry.playCount))
                            .tvFont(.meta, weight: .medium)
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.74))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(
                    isCurrent ? .white.opacity(0.20) : .black.opacity(0.42),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
            }
        }
        .padding(18)
        .frame(width: 392)
        .background(.black.opacity(colorScheme == .dark ? 0.46 : 0.68), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    // MARK: - 信息胶囊与动作栏

    private func stageMicroPill(_ text: String) -> some View {
        Text(verbatim: text)
            .tvFont(.meta, weight: .semibold)
            .monospacedDigit()
            .foregroundStyle(TVColor.text.opacity(0.88))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(TVColor.surfaceStrong, in: Capsule())
            .fixedSize()
    }

    private func recommendationSpecs(album: TVAlbum, selection: Album?) -> [String] {
        var tokens: [String] = []
        if album.year > 0 { tokens.append(String(album.year)) }
        let count = selection?.songCount
            ?? (album.id == snapshot.hero.id ? snapshot.displayedSongCount : (store.library.visibleAlbum(id: album.id)?.songCount ?? 0))
        if count > 0 { tokens.append(PMString("ext.tv.songsCount", count)) }
        return tokens
    }

    private func chartMetricTokens(for slide: TVHomeChartSlide) -> [String] {
        var tokens: [String] = []
        if slide.playCount > 0 {
            tokens.append(String(format: TVDiscoveryText.string("play_count"), slide.playCount))
        }
        if slide.listenedMinutes > 0 {
            tokens.append(PMString("ext.tv.minCount", slide.listenedMinutes))
        }
        if slide.songCount > 1 || (slide.playCount == 0 && slide.songCount > 0) {
            tokens.append(PMString("ext.tv.songsCount", slide.songCount))
        }
        return tokens
    }

    private func recommendationActions(album: TVAlbum, pick: AlbumRecommendation?) -> some View {
        let albumID = album.id
        let hasHeroAlbum = snapshot.heroAlbum != nil
        return TVButtonFlow(spacing: 12, lineSpacing: 12) {
            TVPillButton(
                title: hasHeroAlbum ? String(localized: "album_pick_play") : PMString("ext.tv.home.playAll"),
                systemImage: "play.fill",
                style: .solid,
                focusBinding: $stageFocus,
                focusID: "home.play"
            ) {
                if hasHeroAlbum {
                    if store.playResolvedQueue(songIDs: store.albumPlaybackSongIDs(albumID), shuffled: false) {
                        links.player()
                    }
                } else if store.playAll(shuffle: false) {
                    links.player()
                }
            }
            .accessibilityIdentifier("tv.home.play")
            .tvSpeculativeWarmStart(key: albumID, active: stageFocus == "home.play") { s in
                hasHeroAlbum ? s.albumPlaybackSongIDs(albumID).first : nil
            }

            if let scene, let chooseScene {
                TVHomeMenu(title: scene.localizedName, icon: "sparkles") {
                    ForEach(AIRecommendationScene.allCases, id: \.self) { option in
                        Button(option.localizedName) { chooseScene(option) }
                    }
                }
            }

            TVPillButton(
                title: style.featureTitle,
                systemImage: style.featureIcon,
                focusBinding: $stageFocus,
                focusID: "home.feature"
            ) {
                links.open(.ranking(.week, .songs), "home.feature")
            }
            .accessibilityIdentifier("tv.home.feature")

            TVPillButton(
                title: PMString("ext.tv.home.shuffle"),
                systemImage: "shuffle",
                focusBinding: $stageFocus,
                focusID: "home.shuffle"
            ) {
                if store.playAll(shuffle: true) { links.player() }
            }

            moreMenu(pick: pick, chartSlide: nil)
        }
    }

    private func chartActions(slide: TVHomeChartSlide) -> some View {
        TVButtonFlow(spacing: 12, lineSpacing: 12) {
            TVPillButton(
                title: slide.playCount > 0 ? PMString("ext.tv.home.playAll") : String(localized: "album_pick_play"),
                systemImage: "play.fill",
                style: .solid,
                focusBinding: $stageFocus,
                focusID: "home.play"
            ) {
                let queue = chartPlayQueue(for: slide)
                if !queue.isEmpty {
                    if store.playResolvedQueue(songIDs: queue, shuffled: false) { links.player() }
                } else if store.playAll(shuffle: false) {
                    links.player()
                }
            }
            .accessibilityIdentifier("tv.home.play")
            .tvSpeculativeWarmStart(songID: slide.firstSongID, active: stageFocus == "home.play")

            if let chartsBoard {
                TVHomeMenu(title: TVHomeChartsBoard.rangeTitle(chartsBoard.period), icon: "calendar") {
                    ForEach(HomeListeningPeriod.allCases, id: \.self) { value in
                        Button(TVHomeChartsBoard.rangeTitle(value)) {
                            chartsBoard.selectPeriod(value)
                        }
                    }
                }
            }

            TVPillButton(
                title: style.featureTitle,
                systemImage: style.featureIcon,
                focusBinding: $stageFocus,
                focusID: "home.feature"
            ) {
                links.open(.recommendations, "home.feature")
            }
            .accessibilityIdentifier("tv.home.feature")

            moreMenu(pick: nil, chartSlide: slide)
        }
    }

    private func chartPlayQueue(for slide: TVHomeChartSlide) -> [String] {
        if let chartsBoard, slide.rankID != nil {
            let ranked = chartsBoard.playableSongIDs(for: slide.category, startingAt: slide.rankID, in: store)
            if !ranked.isEmpty { return ranked }
        }
        if let album = slide.album, snapshot.heroAlbum != nil {
            return store.albumPlaybackSongIDs(album.id)
        }
        if let song = slide.song {
            return [song.id]
        }
        return []
    }

    private func moreMenu(pick: AlbumRecommendation?, chartSlide: TVHomeChartSlide?) -> some View {
        Menu {
            TVDeferredMenuContent {
                if let chartSlide, let chartsBoard {
                    Button(chartSlide.category.chartTitle, systemImage: "list.number") {
                        links.open(.ranking(chartsBoard.period, chartSlide.category), "home.more")
                    }
                }
                Button(PMString("ext.tv.home.shuffle"), systemImage: "shuffle") {
                    if store.playAll(shuffle: true) { links.player() }
                }
                Button("medley_play_selection", systemImage: "waveform.path.ecg") {
                    pendingMedley = store.songIDs
                }
                .disabled(!store.canPlayLibraryMedley)
                Button(TVDiscoveryText.string("home_freeform_customize"), systemImage: "slider.horizontal.3") {
                    links.open(.settings, "home.more")
                }
                if let pick {
                    Button("album_pick_dismiss", systemImage: "hand.thumbsdown") {
                        selectedAlbum = nil
                        AlbumRecommendationService.shared.dismiss(albumID: pick.albumID)
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 24, weight: .bold))
                .foregroundStyle(menuFocused ? TVColor.onFocusFill : TVColor.text)
                .frame(width: 68, height: 68)
                .background(menuFocused ? TVColor.focusFill : TVColor.surfaceStrong, in: Circle())
        }
        .buttonStyle(TVBareButtonStyle())
        .focused($menuFocused)
        .focused($stageFocus, equals: "home.more")
        .focusEffectDisabled()
        .accessibilityLabel(Text("more"))
    }

    // MARK: - 轮播进度条与控制键

    private func rotationBar(
        count: Int,
        index: Int,
        running: Bool,
        onStep: @escaping (Int) -> Void
    ) -> some View {
        HStack(spacing: 14) {
            control("previous", icon: "chevron.backward", label: PMString("ext.tv.homeStyle.previous")) {
                onStep(-1)
            }
            if !reduceMotion && !voiceOver {
                control(
                    "pause",
                    icon: autoRotate ? "pause.fill" : "play.fill",
                    label: autoRotate ? PMString("ext.tv.homeStyle.pause") : PMString("ext.tv.homeStyle.resume")
                ) {
                    autoRotate.toggle()
                }
            }
            control("next", icon: "chevron.forward", label: String(localized: "album_pick_another")) {
                onStep(1)
            }
            TVSpotlightRotationDots(count: count, index: index, running: running, anchor: anchor)
                .accessibilityHidden(true)
        }
    }

    private func control(_ id: String, icon: String, label: String, action: @escaping () -> Void) -> some View {
        TVFocusButton(
            capsule: true,
            scale: 1.08,
            lift: 1,
            action: action,
            focusBinding: $stageFocus,
            focusID: "home.rotate." + id
        ) { focused in
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
                .frame(width: 54, height: 54)
                .background(focused ? TVColor.focusFill : TVColor.surfaceStrong, in: Circle())
        }
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier("tv.home.rotate." + id)
    }

    private func spotlightLifecycle(
        dwell: Dwell,
        albumTint: Color,
        albumTint2: Color,
        advance: @escaping () -> Void
    ) -> some ViewModifier {
        TVSpotlightLifecycleModifier(
            dwell: dwell,
            isRunning: dwell.running,
            tint: albumTint,
            tint2: albumTint2,
            visible: $visible,
            anchor: $anchor,
            onPaletteChange: onPaletteChange,
            advance: advance
        )
    }

    private func moveRecommendation(by delta: Int, candidates: [String], current: String) {
        var cursor = current
        for _ in candidates {
            guard let target = TVHomeRotation.next(in: candidates, current: cursor, by: delta), target != current else { return }
            cursor = target
            guard let item = store.library.visibleAlbum(id: target) else { continue }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.55)) {
                selectedAlbum = item
            }
            return
        }
    }

    private func moveChart(by delta: Int, slideIDs: [String], current: String) {
        guard let target = TVHomeRotation.next(in: slideIDs, current: current, by: delta), target != current else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.55)) {
            selectedChartSlideID = target
        }
    }
}

private struct TVSpotlightLifecycleModifier<DwellKey: Equatable>: ViewModifier {
    let dwell: DwellKey
    let isRunning: Bool
    let tint: Color
    let tint2: Color
    @Binding var visible: Bool
    @Binding var anchor: Date
    let onPaletteChange: ((Color, Color) -> Void)?
    let advance: () -> Void

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Bool.self) { proxy in
                let frame = proxy.frame(in: .scrollView)
                return frame.minY > -frame.height * 0.45 && frame.minY < frame.height
            } action: { visible = $0 }
            .onAppear { onPaletteChange?(tint, tint2) }
            .onChange(of: dwell) { _, _ in onPaletteChange?(tint, tint2) }
            .task(id: dwell) {
                guard isRunning else { return }
                anchor = .now
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(9)) } catch { return }
                    guard !Task.isCancelled else { return }
                    if !TVNavigationStylePromptGate.windowHasPresentation && !TVPlayerPresentationCenter.shared.isPresented {
                        advance()
                    }
                    anchor = .now
                }
            }
    }
}

private struct TVSpotlightRotationDots: View {
    let count: Int
    let index: Int
    let running: Bool
    let anchor: Date

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25, paused: !running)) { context in
            let fraction = running ? min(1, max(0.04, context.date.timeIntervalSince(anchor) / 9)) : 1
            HStack(spacing: 9) {
                ForEach(0..<count, id: \.self) { i in
                    Capsule().fill(TVColor.text.opacity(0.34))
                        .frame(width: i == index ? 62 : 10, height: 9)
                        .overlay(alignment: .leading) {
                            if i == index {
                                Capsule().fill(TVColor.text).frame(width: 62 * fraction)
                            }
                        }
                }
            }
        }
    }
}
#endif
