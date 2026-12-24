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
        count > 1 && visible && automatic && (focus == nil || focus == TVHomeStageFocus.pages)
    }
}

/// 主舞台自己那几颗按钮的焦点编号。从舞台上打开的页关掉时，首页把记住的编号写进外层焦点，舞台只接走这几个。
/// 流派卡片、自由画布的「添加」也以 `home.` 开头：接走它们会把焦点从那一排拽回来，在「最近播放」下面就移不下去。
enum TVHomeStageFocus {
    static let pages = "home.rotate.pages"
    private static let buttons: Set<String> = ["home.play", "home.feature", "home.more"]

    static func owns(_ id: String) -> Bool {
        buttons.contains(id) || id == pages
    }
}

/// 双模式无边框全出血主舞台：
/// - `recommendations`（智能推荐优先）：单张封面、推荐理由和播放入口；
/// - `charts`（听歌榜优先）：封面海报、名次和播放统计。
struct TVHomeSpotlight: View {
    let snapshot: TVHomeHeroSnapshot
    let style: TVHomeStyle
    let links: TVHomeLinks
    var chartsBoard: TVHomeChartsBoard? = nil
    var recommendedAlbumIDs: [String] = []
    var recommendedReasons: [String: String] = [:]
    var scene: AIRecommendationScene? = nil
    var onPaletteChange: ((Color, Color) -> Void)? = nil
    /// 舞台之外往上、往下还有多少屏幕：背景一层（`TVHomeStageBackdrop`）铺满整屏高、钉在屏幕上，
    /// 文字和按钮照旧排在舞台里。外面的纵向滚动不裁边（`scrollClipDisabled`），不然伸出去的部分被裁掉。
    var room = TVHomeStageRoom()

    @Environment(TVStore.self) private var store
    @Environment(\.tvHomeCanRotate) private var enabled
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @AppStorage("primuse.tv.homeAutoRotate.v1") private var autoRotate = true

    @State private var selectedAlbum: Album?
    @State private var selectedChartSlideID: String?
    @State private var visible = false
    @State private var pendingMedley: [String]?
    @State private var tapRead = TVTapRead()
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

    // MARK: - 智能推荐优先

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
        let song = album.id == snapshot.hero.id ? snapshot.heroSong : nil
        let specs = recommendationSpecs(album: album, selection: resolvedSelection)

        return GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let height = max(1, geometry.size.height)
            ZStack(alignment: .leading) {
                TVHomeStageBackdrop(
                    album: song == nil ? album : nil, song: song,
                    artID: album.id, tint: album.tint, tint2: album.tint2,
                    width: width, stageHeight: height, room: room
                )

                VStack(alignment: .leading, spacing: 13) {
                    Label(scene?.localizedName ?? snapshot.eyebrow, systemImage: "sparkles")
                        .tvFont(.caption, weight: .semibold)
                        .foregroundStyle(TVColor.text.opacity(0.85))
                        .lineLimit(1)

                    Text(album.displayTitle)
                        .tvFont(size: 72, weight: .bold, design: .serif, relativeTo: .largeTitle)
                        .tracking(-0.8)
                        .lineLimit(2)
                        .minimumScaleFactor(0.66)

                    if !specs.isEmpty {
                        Text(verbatim: specs.joined(separator: "  ·  "))
                            .tvFont(size: 30, weight: .medium, relativeTo: .title3)
                            .foregroundStyle(TVColor.textMuted)
                            .lineLimit(1)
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
                            onStep: { moveRecommendation(by: $0, candidates: candidates, current: album.id) }
                        )
                        .padding(.top, 4)
                    }
                }
                .foregroundStyle(TVColor.text)
                .frame(width: min(880, width * 0.48), alignment: .leading)
                .padding(.leading, TVSpace.pageH)
                .padding(.bottom, 16)
            }
            .frame(width: width, height: height)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 528)
        .defaultFocus($stageFocus, candidates.count > 1 ? TVHomeStageFocus.pages : "home.play")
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
        .modifier(TVMedleyConfirmation(pendingIDs: $pendingMedley, tapRead: tapRead, onStarted: links.player))
    }

    // MARK: - 听歌榜优先：封面与排行

    private func rankInk(_ ordinal: Int) -> LinearGradient {
        let colors: [Color]
        if ordinal == 1 {
            colors = colorScheme == .dark
                ? [Color(hex: "#FFE7A6"), Color(hex: "#DDA867")]
                : [Color(hex: "#995E19"), Color(hex: "#72421C")]
        } else {
            colors = [TVColor.text, TVColor.text.opacity(0.62)]
        }
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }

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
                tint: snapshot.hero.tint, tint2: snapshot.hero.tint2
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
        let chartTokens = activeSlide.metricTokens

        return GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let height = max(1, geometry.size.height)
            ZStack(alignment: .leading) {
                TVHomeStageBackdrop(
                    album: activeSlide.album, song: activeSlide.song, artist: activeSlide.artist,
                    artID: activeSlide.id, tint: activeSlide.tint, tint2: activeSlide.tint2,
                    width: width, stageHeight: height, room: room
                )

                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center, spacing: 14) {
                        Label(activeSlide.eyebrow, systemImage: "chart.bar.fill")
                            .tvFont(.caption, weight: .bold)
                            .foregroundStyle(Color(hex: colorScheme == .dark ? "#FFE394" : "#744914"))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(TVColor.bg.opacity(0.44), in: Capsule())

                        if let badge = activeSlide.badgeText, !badge.isEmpty {
                            Text(verbatim: badge)
                                .tvFont(.meta, weight: .bold)
                                .foregroundStyle(activeSlide.isHighlightBadge ? .black : TVColor.text)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(
                                    activeSlide.isHighlightBadge ? Color(hex: "#ffd97d") : TVColor.surfaceStrong,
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
                            .foregroundStyle(rankInk(activeSlide.ordinal))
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
                            onStep: { moveChart(by: $0, slideIDs: slideIDs, current: activeSlide.id) }
                        )
                        .padding(.top, 6)
                    }
                }
                .foregroundStyle(TVColor.text)
                .frame(width: min(960, width * 0.54), alignment: .leading)
                .padding(.leading, TVSpace.pageH)
                .padding(.bottom, 16)
            }
            .frame(width: width, height: height)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 528)
        .defaultFocus($stageFocus, slideIDs.count > 1 ? TVHomeStageFocus.pages : "home.play")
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
        .modifier(TVMedleyConfirmation(pendingIDs: $pendingMedley, tapRead: tapRead, onStarted: links.player))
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
        var tokens = album.artist.isEmpty ? [] : [album.artist]
        if let date = album.releaseDateText { tokens.append(date) }
        let count = selection?.songCount
            ?? (album.id == snapshot.hero.id ? snapshot.displayedSongCount : (store.library.visibleAlbum(id: album.id)?.songCount ?? 0))
        if count > 0 { tokens.append(PMString("ext.tv.songsCount", count)) }
        return tokens
    }

    private func recommendationActions(album: TVAlbum, pick: AlbumRecommendation?) -> some View {
        let albumID = album.id
        let hasHeroAlbum = snapshot.heroAlbum != nil
        return TVButtonFlow(spacing: 12, lineSpacing: 12) {
            TVPillButton(
                title: hasHeroAlbum ? String(localized: "album_pick_play") : PMString("ext.tv.home.playAll"),
                systemImage: "play.fill",
                focusBinding: $stageFocus,
                focusID: "home.play"
            ) {
                if hasHeroAlbum {
                    if store.playResolvedQueue(songIDs: store.albumPlaybackSongIDs(albumID), shuffled: false) {
                        links.player()
                    }
                } else {
                    tapRead.playAll(in: store, shuffled: false, started: links.player)
                }
            }
            .accessibilityIdentifier("tv.home.play")
            .tvSpeculativeWarmStart(key: albumID, active: stageFocus == "home.play") { s in
                hasHeroAlbum ? s.albumPlaybackSongIDs(albumID).first : nil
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

            moreMenu(pick: pick, chartSlide: nil)
        }
    }

    private func chartActions(slide: TVHomeChartSlide) -> some View {
        TVButtonFlow(spacing: 12, lineSpacing: 12) {
            TVPillButton(
                title: slide.playCount > 0 ? PMString("ext.tv.home.playAll") : String(localized: "album_pick_play"),
                systemImage: "play.fill",
                focusBinding: $stageFocus,
                focusID: "home.play"
            ) {
                let queue = chartPlayQueue(for: slide)
                if !queue.isEmpty {
                    if store.playResolvedQueue(songIDs: queue, shuffled: false) { links.player() }
                } else {
                    tapRead.playAll(in: store, shuffled: false, started: links.player)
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
        TVHomeMoreMenu(focus: $menuFocused, pendingMedley: $pendingMedley, tapRead: tapRead, player: links.player) {
            if let chartSlide, let chartsBoard {
                Button(chartSlide.category.chartTitle, systemImage: "list.number") {
                    links.open(.ranking(chartsBoard.period, chartSlide.category), "home.more")
                }
            }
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
        .focused($stageFocus, equals: "home.more")
    }

    // MARK: - 轮播

    private func rotationBar(count: Int, index: Int, onStep: @escaping (Int) -> Void) -> some View {
        let manualOnly = reduceMotion || voiceOver
        let label = manualOnly ? String(localized: "album_pick_another")
            : PMString(autoRotate ? "ext.tv.homeStyle.pause" : "ext.tv.homeStyle.resume")
        return TVFocusButton(
            capsule: true, scale: 1.04, lift: 0,
            action: {
                if manualOnly { onStep(1) } else { autoRotate.toggle() }
            },
            focusBinding: $stageFocus, focusID: TVHomeStageFocus.pages
        ) { focused in
            HStack(spacing: 12) {
                ForEach(0..<count, id: \.self) { page in
                    let current = page == index
                    Circle()
                        .fill(TVColor.text.opacity(current ? 1 : 0.38))
                        .frame(width: 10, height: 10)
                        .scaleEffect(current ? 1.35 : 1)
                        .overlay {
                            if current && !manualOnly && !autoRotate {
                                Circle().stroke(TVColor.text, lineWidth: 1.5).padding(-5)
                            }
                        }
                }
            }
            .padding(.horizontal, 21)
            .frame(minWidth: 96, minHeight: 48)
            .background(focused ? TVColor.surface : .clear, in: Capsule())
        }
        .onMoveCommand { direction in
            switch direction {
            case .left: onStep(layoutDirection == .rightToLeft ? 1 : -1)
            case .right: onStep(layoutDirection == .rightToLeft ? -1 : 1)
            default: break
            }
        }
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(verbatim: "\(index + 1) / \(count)"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onStep(1)
            case .decrement: onStep(-1)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("tv.home.rotate.pages")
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
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(9)) } catch { return }
                    guard !Task.isCancelled else { return }
                    if !TVNavigationStylePromptGate.windowHasPresentation && !TVPlayerPresentationCenter.shared.isPresented {
                        advance()
                    }
                }
            }
    }
}

struct TVHomeMoreMenu<Content: View>: View {
    @Environment(TVStore.self) private var store
    let focus: FocusState<Bool>.Binding
    @Binding var pendingMedley: [String]?
    /// 归放这个菜单的那一页管:离开那一页就作废。
    let tapRead: TVTapRead
    let player: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu {
            TVDeferredMenuContent {
                Button(PMString("ext.tv.home.shuffle"), systemImage: "shuffle") {
                    tapRead.playAll(in: store, shuffled: true, started: player)
                }
                Button("medley_play_selection", systemImage: "waveform.path.ecg") {
                    tapRead.start { await store.library.visibleMusicIDsOffTheMain() } then: { pendingMedley = $0 }
                }
                .disabled(!store.canPlayLibraryMedley)
                content()
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 24, weight: .bold))
                .foregroundStyle(focus.wrappedValue ? TVColor.onFocusFill : TVColor.text)
                .frame(width: 68, height: 68)
                .background(focus.wrappedValue ? TVColor.focusFill : TVColor.surfaceStrong, in: Circle())
        }
        .buttonStyle(TVBareButtonStyle())
        .focused(focus)
        .focusEffectDisabled()
        .accessibilityLabel(Text("more"))
    }
}
#endif
