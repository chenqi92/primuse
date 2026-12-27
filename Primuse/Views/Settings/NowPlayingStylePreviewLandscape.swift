#if os(iOS)
import PrimuseKit
import SwiftUI

// 「播放页样式与按钮」预览的手机横屏骨架:iPhone Duo 外屏横握、内屏收起右栏(或没有分栏的构建)、iPad 的窄横屏窗口。
// 尺寸全按播放页那份 Kit 策略(`NowPlayingCompactLandscapeLayoutPolicy`)算,版面照 `NowPlayingView.compactLandscapePlayerLayout`:
// 顶上一排圆钮(竖栏里排着那一列时没有这一排),左封面、右歌名与控件;看歌词时左边控件、右边歌词。

/// 手机横屏骨架的预览。音乐的封面、歌词两面能点着换按钮(顶上那排、传输键两端);有声内容与电台只画样子。
struct LandscapeSkeletonPreviewScreen: View {
    let context: NowPlayingPreviewContext
    let surface: NowPlayingPreviewSurface
    let layout: NowPlayingPreviewCanvasPolicy.Layout

    @Environment(AudioPlayerService.self) private var player
    @Environment(ThemeService.self) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @AppStorage(PlayerAppearancePreferences.showsVolumeBarKey)
    private var showsVolumeBar = PlayerAppearancePreferences.showsVolumeBarByDefault
    @AppStorage(PlayerAppearancePreferences.controlTintKey)
    private var controlTintRawValue = NowPlayingControlTint.theme.rawValue
    @AppStorage(PlayerAppearancePreferences.artworkStyleKey)
    private var configuredArtworkStyle = NowPlayingArtworkStyle.card.rawValue
    @Environment(\.duoMusicStyle) private var duoStyle
    private var artworkStyleRawValue: String { duoStyle.artwork(configuredArtworkStyle) }
    @AppStorage(PlayerAppearancePreferences.podcastArtworkStyleKey)
    private var podcastArtworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue
    @AppStorage(PlayerAppearancePreferences.radioArtworkStyleKey)
    private var radioArtworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue
    @AppStorage(NowPlayingArtworkCardSize.musicKey) private var cardScale = NowPlayingArtworkCardSize.defaultScale
    @AppStorage(NowPlayingLyricsPageControls.storageKey) private var lyricsStorage = ""

    private var appearance: NowPlayingAppearance {
        NowPlayingAppearance(colorScheme: colorScheme, contrast: colorSchemeContrast)
    }

    private var showsLyrics: Bool { surface == .lyrics }
    private var minimalWideLyrics: Bool {
        showsLyrics && layout.isExpandedCanvas && NowPlayingLyricsPageControls.decode(lyricsStorage).minimal
    }

    /// 「封面样式」选了铺满时横屏的封面(台标)也铺满(同 `usesFullBleedArtwork` / `liveRadioLandscapeUsesFullBleedLogo`)。
    private var usesFullBleedArtwork: Bool {
        guard !showsLyrics || minimalWideLyrics else { return false }
        let raw = switch surface {
        case .podcast: podcastArtworkStyleRawValue
        case .audiobook: NowPlayingArtworkStyle.card.rawValue
        case .radio: radioArtworkStyleRawValue
        default: artworkStyleRawValue
        }
        return PlayerAppearancePreferences.artworkStyle(rawValue: raw).bleeds
    }

    var body: some View {
        let canvas = context.canvas
        let usesToolColumn = layout.toolColumn != nil
        let metrics = NowPlayingCompactLandscapeLayoutPolicy.metrics(
            viewportWidth: Double(canvas.size.width),
            viewportHeight: Double(canvas.size.height),
            safeAreaTop: Double(canvas.topSafeArea),
            safeAreaBottom: Double(canvas.bottomSafeArea),
            safeAreaLeading: layout.contentLeading,
            safeAreaTrailing: layout.contentTrailing,
            prefersVolumeBar: showsVolumeBar,
            isExpandedCanvas: layout.isExpandedCanvas,
            artworkCardScale: PlayerAppearancePreferences.artworkCardScale(cardScale, style: artworkStyleRawValue)
        )
        let lyricsMetrics = NowPlayingCompactLandscapeLayoutPolicy.lyricsMetrics(
            viewportWidth: Double(canvas.size.width),
            viewportHeight: Double(canvas.size.height),
            safeAreaTop: Double(canvas.topSafeArea),
            safeAreaBottom: Double(canvas.bottomSafeArea),
            safeAreaLeading: layout.contentLeading,
            safeAreaTrailing: layout.contentTrailing,
            prefersVolumeBar: showsVolumeBar,
            isExpandedCanvas: layout.isExpandedCanvas,
            reservesChromeRow: !usesToolColumn,
            retainedArtworkWidth: minimalWideLyrics ? metrics.artworkColumnWidth : nil
        )
        let chromeBand = usesToolColumn ? 0 : CGFloat(metrics.chromeRowHeight + metrics.chromeBottomSpacing)
        let accent = nowPlayingPreviewAccent(appearance: appearance, theme: theme, controlTintRawValue: controlTintRawValue)

        ZStack(alignment: .topLeading) {
            PreviewPlayerBackdrop(song: surface.isMusic ? player.currentSong : nil)
                .overlay { DuoMusicWash(style: duoStyle) }

            if usesFullBleedArtwork {
                PreviewFullBleedArtwork(
                    width: CGFloat(NowPlayingCompactLandscapeLayoutPolicy.fullBleedArtworkWidth(metrics: metrics)),
                    height: canvas.size.height,
                    topSafeArea: canvas.topSafeArea,
                    appearance: appearance,
                    allowsTopSoftening: surface != .radio
                ) {
                    LandscapePreviewArtwork(surface: surface, cornerRadius: 0)
                }
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: CGFloat(1 - NowPlayingCompactLandscapeLayoutPolicy.fullBleedTrailingFadeFraction)),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }
            }

            VStack(spacing: 0) {
                Color.clear.frame(height: chromeBand)
                columns(metrics: metrics, lyricsMetrics: lyricsMetrics, accent: accent)
            }
            .padding(.leading, CGFloat(metrics.leadingInset))
            .padding(.trailing, CGFloat(metrics.trailingInset))
            .padding(.top, CGFloat(metrics.topInset))
            .padding(.bottom, CGFloat(metrics.bottomInset))

            if !usesToolColumn {
                LandscapePreviewChromeRow(
                    context: context, surface: surface, minimalWideLyrics: minimalWideLyrics,
                    width: canvas.size.width - CGFloat(metrics.leadingInset + metrics.trailingInset)
                )
                    .padding(.leading, CGFloat(metrics.leadingInset))
                    .padding(.trailing, CGFloat(metrics.trailingInset))
                    .padding(.top, CGFloat(metrics.topInset))
            }
        }
        .frame(width: canvas.size.width, height: canvas.size.height)
    }

    @ViewBuilder
    private func artworkColumn(metrics: NowPlayingCompactLandscapeLayoutPolicy.Metrics) -> some View {
        ZStack {
            if !usesFullBleedArtwork {
                if surface.isMusic && duoStyle != .vinyl
                    && PlayerAppearancePreferences.artworkStyle(rawValue: artworkStyleRawValue) == .turntable {
                    NowPlayingTurntablePreviewCard(
                        side: CGFloat(metrics.artworkSize),
                        seed: NowPlayingTurntableDeckView.pressingSeed(for: player.currentSong),
                        song: player.currentSong,
                        coverRevision: player.coverRevision,
                        accentColor: theme.artworkAccentColor,
                        secondaryColor: theme.artworkSecondaryAccent,
                        isLight: appearance.isLight,
                        isPlaying: player.isPlaying
                    ) { labelSide in
                        LandscapePreviewArtwork(surface: surface, cornerRadius: 0)
                            .frame(width: labelSide, height: labelSide)
                    }
                } else {
                    let side = CGFloat(duoStyle.jacketSide(in: metrics.artworkSize))
                    LandscapePreviewArtwork(surface: surface, cornerRadius: duoStyle == .vinyl ? 6 : 18)
                        .frame(width: side, height: side)
                        .modifier(DuoRecordSleeve(style: duoStyle, width: CGFloat(metrics.artworkSize)))
                        .shadow(color: .black.opacity(0.28), radius: 20, y: 10)
                }
            }
        }
        .frame(width: CGFloat(metrics.artworkColumnWidth))
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private func columns(
        metrics: NowPlayingCompactLandscapeLayoutPolicy.Metrics,
        lyricsMetrics: NowPlayingCompactLandscapeLayoutPolicy.LyricsMetrics,
        accent: Color
    ) -> some View {
        if minimalWideLyrics {
            HStack(alignment: .center, spacing: CGFloat(metrics.columnSpacing)) {
                artworkColumn(metrics: metrics)
                PreviewLyricLines(
                    tint: appearance.primary,
                    pastOpacity: appearance.pastLyricOpacity,
                    futureOpacity: appearance.futureLyricOpacity,
                    anchor: 0.3,
                    baseSize: 22
                )
                .frame(width: CGFloat(lyricsMetrics.lyricsPaneWidth))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if showsLyrics {
            HStack(alignment: .center, spacing: CGFloat(metrics.columnSpacing)) {
                LandscapePreviewDetailColumn(
                    context: context,
                    surface: surface,
                    titleLineLimit: lyricsMetrics.titleLineLimit,
                    showsEdges: lyricsMetrics.showsEdgeToggles,
                    showsVolume: lyricsMetrics.showsVolumeBar,
                    lyricsThumbnail: CGFloat(lyricsMetrics.thumbnailSize),
                    accent: accent
                )
                .frame(width: CGFloat(lyricsMetrics.detailColumnWidth))
                PreviewLyricLines(
                    tint: appearance.primary,
                    pastOpacity: appearance.pastLyricOpacity,
                    futureOpacity: appearance.futureLyricOpacity,
                    anchor: 0.3,
                    baseSize: 22
                )
                .frame(width: CGFloat(lyricsMetrics.lyricsPaneWidth))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(alignment: .center, spacing: CGFloat(metrics.columnSpacing)) {
                artworkColumn(metrics: metrics)
                LandscapePreviewDetailColumn(
                    context: context,
                    surface: surface,
                    titleLineLimit: metrics.titleLineLimit,
                    showsEdges: metrics.showsEdgeToggles,
                    showsVolume: metrics.showsVolumeBar,
                    lyricsThumbnail: nil,
                    accent: accent,
                    expandedHeight: layout.isExpandedCanvas && surface.isMusic ? CGFloat(metrics.artworkSize) : 0
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

extension NowPlayingPreviewSurface {
    /// 音乐的那几种界面(用正在放的歌、播放页按钮那份配置)。
    var isMusic: Bool {
        switch self {
        case .cover, .lyrics, .immersiveLyrics, .effect: true
        case .audiobook, .podcast, .radio: false
        }
    }
}

/// 横屏骨架里的封面:音乐用正在放的这首,有声内容与电台用示例。
private struct LandscapePreviewArtwork: View {
    let surface: NowPlayingPreviewSurface
    let cornerRadius: CGFloat

    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        switch surface {
        case .audiobook:
            PreviewSpokenCover(symbol: "book", cornerRadius: cornerRadius)
        case .podcast:
            PreviewSpokenCover(symbol: "mic", cornerRadius: cornerRadius)
        case .radio:
            RadioStationPlaceholderArtwork()
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        default:
            GeometryReader { geometry in
                let song = player.isLiveRadio ? nil : player.currentSong
                let side = max(geometry.size.width, geometry.size.height)
                CachedArtworkView(
                    coverRef: song?.coverArtFileName,
                    songID: song?.id,
                    size: side,
                    cornerRadius: cornerRadius,
                    sourceID: song?.sourceID,
                    filePath: song?.filePath,
                    fileFormat: song?.fileFormat,
                    revisionToken: player.coverRevision
                )
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
            }
        }
    }
}

/// 右栏(看歌词时是左栏):歌名、艺人(看歌词时前面一张小封面)、进度、传输键,放得下时再一行音量。
private struct LandscapePreviewDetailColumn: View {
    let context: NowPlayingPreviewContext
    let surface: NowPlayingPreviewSurface
    let titleLineLimit: Int
    let showsEdges: Bool
    let showsVolume: Bool
    /// 看歌词时歌名前面那张小封面的边长;封面那一面为 nil。
    let lyricsThumbnail: CGFloat?
    let accent: Color
    var expandedHeight: CGFloat = 0

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @AppStorage(NowPlayingControlLayout.musicStorageKey) private var storage = ""
    @AppStorage(NowPlayingLyricsPageControls.storageKey) private var lyricsStorage = ""

    private var appearance: NowPlayingAppearance {
        NowPlayingAppearance(colorScheme: colorScheme, contrast: colorSchemeContrast)
    }

    private var title: String {
        switch surface {
        case .audiobook: String(localized: "player_preview_sample_book")
        case .podcast: String(localized: "player_preview_sample_episode")
        case .radio: String(localized: "player_preview_sample_station")
        default: (player.isLiveRadio ? nil : player.currentSong)?.title ?? NowPlayingPreviewDemo.title
        }
    }

    private var subtitle: String {
        switch surface {
        case .radio: return String(localized: "player_preview_sample_station_now")
        case .audiobook, .podcast: return ""
        default:
            guard let song = player.isLiveRadio ? nil : player.currentSong else { return ImmersiveDemoContent.artist }
            return library.artistDisplayName(for: song) ?? ""
        }
    }

    var body: some View {
        NowPlayingEdgeAlignedColumn(minimumHeight: expandedHeight, distributesSpace: expandedHeight > 0) {
            HStack(spacing: CGFloat(NowPlayingCompactLandscapeLayoutPolicy.lyricsHeaderSpacing)) {
                if let lyricsThumbnail {
                    LandscapePreviewArtwork(surface: surface, cornerRadius: 8)
                        .frame(width: lyricsThumbnail, height: lyricsThumbnail)
                }
                VStack(alignment: .leading, spacing: CGFloat(NowPlayingCompactLandscapeLayoutPolicy.titleBottomSpacing)) {
                    Text(verbatim: title)
                        .font(lyricsThumbnail == nil ? Font.title.weight(.bold) : Font.headline)
                        .foregroundStyle(appearance.primary)
                        .lineLimit(max(1, titleLineLimit))
                    if !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(lyricsThumbnail == nil ? .title3 : .subheadline)
                            .foregroundStyle(appearance.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if surface != .radio {
                PreviewProgressBar(fillTint: accent, timeTint: appearance.tertiary)
                    .padding(.top, CGFloat(NowPlayingCompactLandscapeLayoutPolicy.progressTopSpacing))
            }

            transportRow
                .frame(height: CGFloat(NowPlayingCompactLandscapeLayoutPolicy.primaryTransportDiameter))
                .padding(.top, CGFloat(NowPlayingCompactLandscapeLayoutPolicy.transportTopSpacing))

            if showsVolume {
                PreviewVolumeRow(primary: appearance.primary, iconTint: appearance.tertiary, fillTint: accent)
                    .padding(.top, CGFloat(NowPlayingCompactLandscapeLayoutPolicy.volumeTopSpacing))
            }
        }
    }

    @ViewBuilder
    private var transportRow: some View {
        let spoken = surface == .audiobook || surface == .podcast
        let sizes = context.canvas.transportSizes
        NowPlayingTransportRowLayout(fitsSides: showsEdges) {
            edge(.leadingEdge)
            PreviewSkipGlyph(forward: false, tint: appearance.primary, fixedSymbol: spoken ? "gobackward.15" : nil, scale: sizes.scale)
            PreviewPlayGlyph(tint: appearance.primary, diameter: CGFloat(sizes.playDiameter)).transportPlayKey()
            PreviewSkipGlyph(forward: true, tint: appearance.primary, fixedSymbol: spoken ? "goforward.30" : nil, scale: sizes.scale)
            edge(.trailingEdge)
        }
    }

    /// 传输键两端那一格(和竖屏同一份配置)。放不下、有声内容、空着又不在挑按钮时不占位。
    @ViewBuilder
    private func edge(_ slot: NowPlayingControlSlot) -> some View {
        let cover = NowPlayingControlLayout.decode(storage)
        let lyrics = NowPlayingLyricsPageControls.decode(lyricsStorage)
        let showsLyrics = surface == .lyrics
        let layout = showsLyrics ? lyrics.resolvedLayout(cover: cover) : cover
        let target: NowPlayingPreviewSlot = showsLyrics ? .lyrics(.slot(slot)) : .cover(.slot(slot))
        let action = layout.action(in: slot)
        if showsEdges, surface.isMusic, action != nil || context.showsPlaceholder(for: target) {
            PreviewSlotCell(target: target, context: context, isEditable: !showsLyrics || lyrics.usesOwnButtons) {
                PreviewActionGlyph(
                    action: action,
                    showsPlaceholder: context.showsPlaceholder(for: target),
                    appearance: appearance
                )
            }
        }
    }
}

/// 一格按钮的样子:正文字号、淡色;空着时编辑才画加号。
struct PreviewActionGlyph: View {
    let action: NowPlayingControlAction?
    let showsPlaceholder: Bool
    let appearance: NowPlayingAppearance

    var body: some View {
        Group {
            if let action {
                Image(systemName: action == .airPlay ? "airplayaudio" : action.editorSymbol)
                    .font(.body)
                    .foregroundStyle(appearance.tertiary)
            } else {
                PreviewEmptySlotFace(showsPlaceholder: showsPlaceholder, tint: appearance.faint)
            }
        }
        .frame(width: 44, height: 44)
    }
}

/// 顶上那一排圆钮(照 `NowPlayingView.compactLandscapeChromeRow`):锁、底栏那几颗(放不下的从后往前让掉),
/// 右边全屏效果、歌名旁那一格、更多、收起。有声内容是锁、目录 / 接下来、书签、喜欢、更多、收起。
private struct LandscapePreviewChromeRow: View {
    let context: NowPlayingPreviewContext
    let surface: NowPlayingPreviewSurface
    var minimalWideLyrics = false
    let width: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @AppStorage(NowPlayingControlLayout.musicStorageKey) private var storage = ""
    @AppStorage(NowPlayingLyricsPageControls.storageKey) private var lyricsStorage = ""

    private var appearance: NowPlayingAppearance {
        NowPlayingAppearance(colorScheme: colorScheme, contrast: colorSchemeContrast)
    }

    var body: some View {
        let diameter = CGFloat(NowPlayingCompactLandscapeLayoutPolicy.chromeButtonDiameter)
        HStack(spacing: 10) {
            if minimalWideLyrics {
                minimalActions(diameter: diameter)
            } else {
                PreviewGlassCircle(symbol: "lock")
                if surface.isMusic {
                    musicActions(diameter: diameter)
                } else if surface == .radio {
                    Spacer(minLength: 0)
                } else {
                    PreviewGlassCircle(symbol: "list.bullet")
                    Spacer(minLength: 0)
                    PreviewGlassCircle(symbol: "bookmark")
                    PreviewGlassCircle(symbol: "ellipsis")
                }
                PreviewGlassCircle(symbol: "arrow.down.right.and.arrow.up.left")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: diameter)
    }

    @ViewBuilder
    private func minimalActions(diameter: CGFloat) -> some View {
        let cover = NowPlayingControlLayout.decode(storage)
        let actions = NowPlayingLyricsPageControls.decode(lyricsStorage).minimalActions(header: cover.action(in: .header))
        PreviewGlassCircle(symbol: "quote.bubble", diameter: diameter, isSelected: true)
        if actions[.topSecondary] != nil || context.showsPlaceholder(for: .minimalLyrics(.topSecondary)) {
            PreviewSlotCell(target: .minimalLyrics(.topSecondary), context: context, cornerRadius: diameter / 2) {
                PreviewGlassCircle(
                    symbol: actions[.topSecondary].map { $0 == .airPlay ? "airplayaudio" : $0.editorSymbol } ?? "plus",
                    diameter: diameter
                )
            }
        }
        Spacer(minLength: 0)
        let toolSlots = [NowPlayingMinimalLyricsSlot.topPrimary, .bottomPrimary, .bottomSecondary].filter {
            actions[$0] != nil || context.showsPlaceholder(for: .minimalLyrics($0))
        }
        HStack(spacing: 0) {
            NowPlayingBarColumnPlayIcon(action: .pause, isLoading: false, appearance: appearance, size: diameter)
            ForEach(toolSlots) { slot in
                let action = actions[slot]
                PreviewSlotCell(target: .minimalLyrics(slot), context: context, cornerRadius: diameter / 2) {
                    NowPlayingBarColumnIcon(
                        symbol: action.map { $0 == .airPlay ? "airplayaudio" : $0.editorSymbol } ?? "plus",
                        appearance: appearance, size: diameter
                    )
                    .opacity(action == nil ? 0.6 : 1)
                }
            }
            NowPlayingBarColumnIcon(symbol: "text.bubble", appearance: appearance, size: diameter)
        }
        .modifier(NowPlayingToolCapsule(appearance: appearance, isInteractive: false))
    }

    @ViewBuilder
    private func musicActions(diameter: CGFloat) -> some View {
        let cover = NowPlayingControlLayout.decode(storage)
        let lyrics = NowPlayingLyricsPageControls.decode(lyricsStorage)
        let showsLyrics = surface == .lyrics
        let layout = showsLyrics ? lyrics.resolvedLayout(cover: cover) : cover
        let editable = !showsLyrics || lyrics.usesOwnButtons
        let fixedCount = 4 + (layout.compactLandscapeChrome().trailing != nil ? 1 : 0)
        let leadingLimit = max(1, Int(((width + 10) / (diameter + 10)).rounded(.down)) - fixedCount)
        let chrome = layout.compactLandscapeChrome(leadingLimit: leadingLimit)
        let target: (NowPlayingControlPosition) -> NowPlayingPreviewSlot = { showsLyrics ? .lyrics($0) : .cover($0) }
        ForEach(chrome.leading, id: \.self) { action in
            if let index = layout.bar.firstIndex(of: action) {
                PreviewSlotCell(target: target(.bar(index)), context: context, isEditable: editable, cornerRadius: 22) {
                    PreviewGlassCircle(symbol: action == .airPlay ? "airplayaudio" : action.editorSymbol)
                }
            } else {
                PreviewGlassCircle(symbol: action == .airPlay ? "airplayaudio" : action.editorSymbol)
            }
        }
        Spacer(minLength: 0)
        PreviewGlassCircle(symbol: "viewfinder.rectangular")
        if let trailing = chrome.trailing {
            PreviewSlotCell(target: target(.slot(.header)), context: context, isEditable: editable, cornerRadius: 22) {
                PreviewGlassCircle(symbol: trailing == .airPlay ? "airplayaudio" : trailing.editorSymbol)
            }
        }
        PreviewGlassCircle(symbol: "ellipsis")
    }
}
#endif
