#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

/// 屏幕顶部的歌词岛 —— 见 `DesktopLyricsIslandController`。
///
/// 视觉上刻意不做成一块纯黑的播放器面板：
/// - 本体是和刘海连成一片的墨黑，封面的颜色只以「光」的形式出现 —— 底边一道
///   跟着进度走的光缝、岛下方一圈晕光、展开后从卡片底部透上来的低亮度光池；
/// - 收起时宽度跟着当前这句歌词呼吸，换句时整块随之伸缩；
/// - 展开后歌词是主角，播放信息收成顶上一行，进度就是底边那道光缝本身。
/// 系统状态（耳机、音量、电源）来时暂时占住这一行，几秒后退回歌词。
struct DesktopLyricsIslandView: View {
    let state: DesktopLyricsIslandState
    var onToggleDesktop: () -> Void = {}
    var onClose: () -> Void = {}
    var onAlwaysOnTopChange: (Bool) -> Void = { _ in }

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(ThemeService.self) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var inheritedLayoutDirection
    /// 设置里选的歌词字体(#332),只用在歌词那几行;歌名、音量这些照旧是系统字体。
    @Environment(\.lyricsTypeface) private var lyricsTypeface

    @State private var lyricsLoadRevision: UInt = 0
    @State private var pendingLyricsOverride: PendingLyricsOverride?
    @State private var libraryActions = NowPlayingLibraryActions()

    /// 与浮动桌面歌词共用颜色设置：用户挑了颜色就用它，否则在墨黑底上用白字。
    @AppStorage("desktopLyricsColor") private var colorHex: String = "#FFFFFF"
    @AppStorage("desktopLyricsUsesArtworkColor") private var usesArtworkColor = true
    @AppStorage(MacLyricsVisibilityPreferences.desktopKey) private var keepsDesktopLyricsVisible = false

    private var metrics: DesktopLyricsIslandMetrics { state.metrics }

    var body: some View {
        let size = islandSize
        island(size: size)
            .opacity(state.peeking ? 0.14 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .onChange(of: size, initial: true) { _, newSize in
                state.islandSize = newSize
            }
            .task(id: lyricsLoadTaskIdentity) { await refreshLyrics() }
            .background {
                DesktopLyricsTimeObserver { updateIndex(time: $0) }
            }
            .onCachedLyricsChanged(songID: player.isLiveRadio ? nil : player.currentSong?.id) { songID, lines in
            pendingLyricsOverride = PendingLyricsOverride(songID: songID, lyrics: LyricsTrackSelectionStore.shared.presentingDisplayLines(SpokenWordTranscriptOffsetStore.shared.presenting(lines, for: player.currentSong), forSongID: songID))
            lyricsLoadRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseLyricsDidChange)) { note in
                guard let songID = note.object as? String,
                      songID == player.currentSong?.id else { return }
                pendingLyricsOverride = (note.userInfo?["lyrics"] as? [LyricLine]).map {
                    PendingLyricsOverride(songID: songID, lyrics: $0)
                }
                lyricsLoadRevision &+= 1
            }
            .macStandaloneLibraryActionAlert(libraryActions) { isShowingAlert in
                state.holdsExpansion = isShowingAlert
            }
    }

    // MARK: - Silhouette

    private func island(size: CGSize) -> some View {
        let radius = bottomRadius(for: size)
        let topCapWidth = metrics.hasNotch && !state.expanded && state.presented
            ? min(size.width, metrics.compactMinWidth)
            : size.width
        let stepHeight = metrics.hasNotch ? metrics.topBand : 0
        return ZStack(alignment: .top) {
            compactLayer
                .opacity(state.presented && !state.expanded ? 1 : 0)
            if state.presented && state.expanded {
                expandedLayer
                    .frame(width: metrics.expandedWidth, height: metrics.expandedHeight, alignment: .top)
                    .transition(expandedTransition)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .clipShape(IslandSilhouette(
            bottomRadius: radius,
            shoulder: 0,
            topWidth: topCapWidth,
            stepHeight: stepHeight
        ))
        .background(alignment: .top) {
            IslandSilhouette(
                bottomRadius: radius,
                shoulder: shoulder,
                topWidth: topCapWidth,
                stepHeight: stepHeight
            )
            .fill(Color.black)
            .padding(.horizontal, -shoulder)
            .shadow(
                color: glowColor.opacity(glowOpacity),
                radius: state.expanded ? 26 : 12,
                y: state.expanded ? 10 : 4
            )
        }
        .animation(morphAnimation, value: size)
        .animation(morphAnimation, value: radius)
        .animation(morphAnimation, value: topCapWidth)
    }

    private var islandSize: CGSize {
        guard state.presented else { return metrics.tuckedSize }
        if state.expanded { return metrics.expandedSize }
        if case .idle = compactLine { return metrics.restingSize }
        return metrics.compactSize(textWidth: compactTextWidth)
    }

    private func bottomRadius(for size: CGSize) -> CGFloat {
        if state.presented && state.expanded { return 26 }
        return metrics.hasNotch ? min(15, size.height * 0.42) : min(size.height / 2, 17)
    }

    private var shoulder: CGFloat {
        state.expanded ? 12 : (metrics.hasNotch ? 7 : 6)
    }

    private var morphAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.42, dampingFraction: 0.8)
    }

    private var expandedTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(y: -8)),
            removal: .opacity
        )
    }

    private var lineTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 9)),
            removal: .opacity.combined(with: .offset(y: -9))
        )
    }

    // MARK: - Light

    /// 封面给的光：自动取色开着时是封面主色，关掉时是主题色。
    private var glowColor: Color { theme.accentColor }

    /// 描在墨黑底上的细线（光缝、声线）要比取色原值亮一些，深色封面才看得见。
    private var lightColors: [Color] {
        [
            theme.accentColor.mix(with: .white, by: 0.28),
            theme.secondaryAccent.mix(with: .white, by: 0.42)
        ]
    }

    private var glowOpacity: Double {
        guard state.presented, hasSomethingPlaying else { return 0 }
        guard player.isPlaying else { return 0.12 }
        return state.expanded ? 0.28 : 0.24
    }

    private var lyricTint: Color {
        usesArtworkColor ? .white : (Color.fromHexString(colorHex) ?? .white)
    }

    /// 开着的开关(置顶、桌面歌词)和点亮的红心:封面色提亮到墨黑底上看得清。
    private var selectedTint: Color {
        theme.accentColor.mix(with: .white, by: 0.45)
    }

    private func activityTint(_ tint: DesktopLyricsIslandActivity.Tint) -> Color {
        switch tint {
        case .neutral: return .white
        case .charging: return Color(red: 0.36, green: 0.86, blue: 0.47)
        case .warning: return Color(red: 1.0, green: 0.42, blue: 0.36)
        }
    }

    // MARK: - Compact

    /// 收起时这一行显示什么。
    private enum CompactLine: Equatable {
        case lyric(String)
        case nowPlaying(title: String, artist: String?)
        case activity(DesktopLyricsIslandActivity)
        case idle
    }

    private var hasSomethingPlaying: Bool {
        player.currentSong != nil || player.currentRadioStation != nil
    }

    private var compactLine: CompactLine {
        if let activity = state.activity { return .activity(activity) }
        guard hasSomethingPlaying, let title = displayTitle else { return .idle }
        if !player.isLiveRadio,
           let line = activeLyricLine,
           !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .lyric(line.text)
        }
        // 前奏、间奏、没有歌词、电台：这一行改成歌名和歌手。
        return .nowPlaying(title: title, artist: compactSubtitle)
    }

    /// 换句的过渡按这个键走；连续调音量时键不变，只更新读数。
    private var compactLineKey: String {
        switch compactLine {
        case .lyric: return "lyric-\(state.currentIndex)"
        case .nowPlaying(let title, _): return "playing-\(player.currentSong?.id ?? "")-\(title)"
        case .activity(let activity):
            switch activity.kind {
            case .volume: return "activity-volume"
            case .output, .power: return "activity-\(activity.symbol)-\(activity.title)"
            }
        case .idle: return "idle"
        }
    }

    private var lyricFontSize: CGFloat { metrics.hasNotch ? 14 : 13 }

    /// 电平条在普通屏胶囊里的长度；刘海屏上它铺满垂下来的那一行。
    private static let flatMeterWidth: CGFloat = 112

    /// 这一行文字要多宽。直接用 AppKit 量，不绕 SwiftUI 布局回传 —— 岛的外形
    /// 要先知道目标宽度才能做形变动画，靠布局回传会晚一帧还可能来回震。
    private var compactTextWidth: CGFloat {
        switch compactLine {
        case .lyric(let text):
            // 按画出来的那种字体量,换了宽一些的西文字体时岛也跟着放宽,不会被截掉。
            return lyricsTypeface.textWidth(text, size: lyricFontSize, weight: .semibold) + 4
        case .nowPlaying(let title, let artist):
            var width = Self.textWidth(title, size: 13, weight: .semibold)
            if let artist {
                width += 8 + Self.textWidth(artist, size: 12, weight: .regular)
            }
            return width + 4
        case .activity(let activity):
            if activity.level != nil {
                guard !metrics.hasNotch else { return 0 }
                let trailing = activity.trailing.map {
                    Self.textWidth($0, size: 11, weight: .semibold) + 4
                } ?? 0
                return Self.flatMeterWidth + max(0, trailing - metrics.glyphWidth)
            }
            return Self.textWidth(activity.caption, size: 11.5, weight: .medium)
                + 7 + Self.textWidth(activity.title, size: 13, weight: .semibold) + 4
        case .idle:
            return 0
        }
    }

    private static func textWidth(_ text: String, size: CGFloat, weight: NSFont.Weight) -> CGFloat {
        textWidth(text, font: NSFont.systemFont(ofSize: size, weight: weight))
    }

    private static func textWidth(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    @ViewBuilder
    private var compactLayer: some View {
        if metrics.hasNotch {
            notchedCompact
        } else {
            flatCompact
        }
    }

    /// 刘海屏：顶部那条左封面、右声线，歌词从刘海正下方垂下来一行。
    private var notchedCompact: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                leadingGlyph
                    .frame(width: metrics.wingWidth, height: metrics.topBand)
                Spacer(minLength: 0)
                trailingGlyph
                    .frame(width: metrics.wingWidth, height: metrics.topBand)
            }
            .frame(width: metrics.compactMinWidth, height: metrics.topBand)

            compactCenter
                .frame(maxWidth: .infinity)
                .frame(height: metrics.stripHeight)
                .padding(.horizontal, metrics.horizontalPadding)
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .overlay(alignment: .bottom) { compactSeam }
    }

    /// 普通屏：一枚挂在屏幕顶边的胶囊，封面、歌词、声线排成一行。
    private var flatCompact: some View {
        HStack(spacing: metrics.innerSpacing) {
            leadingGlyph
                .frame(width: metrics.artworkSide, height: metrics.artworkSide)
            compactCenter
                .frame(maxWidth: .infinity)
            trailingGlyph
                .frame(minWidth: metrics.glyphWidth)
        }
        .padding(.horizontal, metrics.horizontalPadding)
        .frame(maxWidth: .infinity)
        .frame(height: metrics.compactHeight)
        .overlay(alignment: .bottom) { compactSeam }
    }

    /// 左翼：封面；系统状态来时换成它的图标。两个分支叠在同一个 ZStack 里交替，
    /// 过渡期间不会在外层 HStack 里占出两个位置。
    private var leadingGlyph: some View {
        ZStack {
            if let activity = state.activity {
                Image(systemName: activity.symbol)
                    .font(.system(size: metrics.artworkSide * 0.72, weight: .semibold))
                    .foregroundStyle(activityTint(activity.tint))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: metrics.artworkSide, height: metrics.artworkSide)
                    .transition(.opacity)
            } else if hasSomethingPlaying {
                artwork(side: metrics.artworkSide, cornerRadius: metrics.artworkSide * 0.28)
                    .transition(.opacity)
            } else {
                Image("BrandGlyph")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: metrics.artworkSide * 0.8, height: metrics.artworkSide * 0.8)
                    .transition(.opacity)
            }
        }
    }

    /// 右翼：声线；系统状态来时换成读数（音量百分比），没有读数就亮一颗同色小点。
    private var trailingGlyph: some View {
        ZStack {
            if let activity = state.activity {
                if let trailing = activity.trailing {
                    Text(verbatim: trailing)
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.85))
                        .contentTransition(.numericText())
                        .lineLimit(1)
                        .fixedSize()
                        .transition(.opacity)
                } else {
                    Circle()
                        .fill(activityTint(activity.tint))
                        .frame(width: 6, height: 6)
                        .transition(.opacity)
                }
            } else {
                IslandVoiceLine(
                    isPlaying: player.isPlaying && hasSomethingPlaying && state.isCompactRenderingActive,
                    colors: lightColors
                )
                .frame(width: metrics.glyphWidth, height: 12)
                .transition(.opacity)
            }
        }
    }

    private var compactCenter: some View {
        ZStack {
            compactLineView
                .id(compactLineKey)
                .transition(lineTransition)
        }
        .animation(.easeOut(duration: 0.28), value: compactLineKey)
    }

    @ViewBuilder
    private var compactLineView: some View {
        switch compactLine {
        case .lyric(let text):
            lyricsTypeface.text(text, size: lyricFontSize, weight: .semibold)
                .foregroundStyle(lyricTint)
                .lineLimit(1)
                .truncationMode(.tail)
                .environment(\.layoutDirection, lyricLayoutDirection)
        case .nowPlaying(let title, let artist):
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                if let artist {
                    Text(artist)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
            .lineLimit(1)
            .truncationMode(.tail)
        case .activity(let activity):
            if let level = activity.level {
                IslandLevelMeter(level: level, tint: activityTint(activity.tint))
                    .frame(width: metrics.hasNotch ? nil : Self.flatMeterWidth, height: 5)
                    .frame(maxWidth: metrics.hasNotch ? .infinity : nil)
                    .accessibilityLabel(Text(verbatim: activity.caption))
                    .accessibilityValue(Text(verbatim: activity.trailing ?? ""))
            } else {
                HStack(spacing: 7) {
                    Text(verbatim: activity.caption)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                    Text(verbatim: activity.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(activityTint(activity.tint))
                }
                .lineLimit(1)
                .truncationMode(.tail)
            }
        case .idle:
            Color.clear.frame(width: 1, height: 1)
        }
    }

    /// 收起时底边那道光缝就是播放进度。展开、隐藏、被遮挡、电台和系统状态占住时不挂载。
    @ViewBuilder
    private var compactSeam: some View {
        if state.isCompactRenderingActive, state.activity == nil, player.currentSong != nil, !player.isLiveRadio {
            IslandProgressSeam(colors: lightColors, thickness: 2)
                .frame(height: 2)
                .padding(.horizontal, metrics.hasNotch ? 16 : 14)
                .padding(.bottom, 3)
                .opacity(player.isPlaying ? 1 : 0.45)
        }
    }

    // MARK: - Expanded

    private var expandedLayer: some View {
        ZStack(alignment: .top) {
            lightPool
            VStack(spacing: 0) {
                Color.clear.frame(height: metrics.expandedContentTop)
                header
                    .frame(height: 44)
                    .padding(.horizontal, 18)
                lyricsBlock
                    .frame(height: 64)
                    .padding(.horizontal, 24)
                footer
                    .frame(height: 34)
                    .padding(.horizontal, 16)
                Spacer(minLength: 0)
            }
        }
    }

    /// 用主题色铺低亮度的光池，避免浅色封面把岛面洗白。
    private var lightPool: some View {
        ZStack(alignment: .bottom) {
            RadialGradient(
                colors: [glowColor.opacity(0.18), .clear],
                center: UnitPoint(x: 0.35, y: 1),
                startRadius: 0,
                endRadius: metrics.expandedWidth * 0.65
            )
            RadialGradient(
                colors: [theme.secondaryAccent.opacity(0.1), .clear],
                center: UnitPoint(x: 0.7, y: 1),
                startRadius: 0,
                endRadius: metrics.expandedWidth * 0.45
            )
        }
        .frame(width: metrics.expandedWidth, height: metrics.expandedHeight, alignment: .bottom)
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.28),
                    .init(color: .black, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .opacity(player.isPlaying ? 1 : 0.6)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var header: some View {
        HStack(spacing: 11) {
            artwork(side: 38, cornerRadius: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(displayTitle ?? String(localized: "desktop_lyrics_no_song"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                if let subtitle = headerSubtitle {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.52))
                }
            }
            .lineLimit(1)
            .contentTransition(.opacity)
            .pmAnimation(.trackChange, value: player.currentSong?.id)
            Spacer(minLength: 8)
            transport
        }
    }

    private var transport: some View {
        HStack(spacing: 6) {
            // 红心挨着传输键:全屏干活时切到好歌,在岛上点一下就收进「我喜欢」。
            // 判定与写法和底栏同一颗(`MacNowPlayingLikeButton`),电台不出现。
            MacNowPlayingLikeButton(
                actions: libraryActions,
                symbolSize: 13,
                symbolWeight: .semibold,
                likedTint: selectedTint,
                idleTint: .white,
                spinnerTint: .white
            )
            .buttonStyle(IslandControlButtonStyle())
            .pmPointingHand()
            .accessibilityIdentifier("lyricsIsland.like")

            if player.currentItemIsSpokenWord, !player.isLiveRadio {
                islandButton(player.spokenWordSkipBackwardSymbol, size: 14, help: "a11y_skip_backward") {
                    player.skipSpokenWordBackward()
                }
            } else if !player.isLiveRadio || player.canSwitchRadioStation {
                islandButton("backward.fill", size: 14,
                             help: player.isLiveRadio ? "radio_previous_station" : "previous_song") {
                    Task { await player.previous() }
                }
            }

            Button {
                guard !(player.isLoading && !player.isLiveRadio) else { return }
                player.togglePlayPause()
            } label: {
                ZStack {
                    Circle().fill(.white).frame(width: 32, height: 32)
                    if player.showsLoadingIndicator && !player.isLiveRadio {
                        ProgressView().controlSize(.small).tint(.black)
                            .pmFadeTransition(motion: .control)
                    } else {
                        Image(systemName: playSymbol)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.black)
                            .contentTransition(.symbolEffect(.replace))
                            .offset(x: playSymbol == "play.fill" ? 1 : 0)
                            .pmFadeTransition(motion: .control)
                    }
                }
                .contentShape(Circle())
            }
            .buttonStyle(IslandControlButtonStyle(prominent: true))
            .pmPointingHand()
            .disabled(player.showsLoadingIndicator && !player.isLiveRadio)
            .help(Text(playHelpKey))
            .accessibilityLabel(Text(playHelpKey))

            if player.currentItemIsSpokenWord, !player.isLiveRadio {
                islandButton(player.spokenWordSkipForwardSymbol, size: 14, help: "a11y_skip_forward") {
                    player.skipSpokenWordForward()
                }
            } else if !player.isLiveRadio || player.canSwitchRadioStation {
                islandButton("forward.fill", size: 14,
                             help: player.isLiveRadio ? "radio_next_station" : "next_song") {
                    Task { await player.next() }
                }
            }
        }
    }

    private var playSymbol: String {
        if player.isLiveRadio && (player.isPlaying || player.isLoading) { return "stop.fill" }
        return player.isPlaying || player.isLoading ? "pause.fill" : "play.fill"
    }

    private var playHelpKey: LocalizedStringKey {
        if player.isLiveRadio && (player.isPlaying || player.isLoading) { return "radio_stop" }
        return player.isPlaying || player.isLoading ? "pause" : "play"
    }

    private var lyricsBlock: some View {
        VStack(spacing: 6) {
            ZStack {
                expandedCurrentLine
                    .id(state.currentIndex)
                    .transition(lineTransition)
            }
            .frame(maxWidth: .infinity)
            if !player.isLiveRadio, let next = nextLyricLine,
               !next.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lyricsTypeface.text(next.text, size: 12.5, weight: .medium)
                    .foregroundStyle(.white.opacity(0.4))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center)
                    .environment(\.layoutDirection, lyricLayoutDirection)
                    .id(state.currentIndex + 1)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(.easeOut(duration: 0.3), value: state.currentIndex)
    }

    @ViewBuilder
    private var expandedCurrentLine: some View {
        if !player.isLiveRadio,
           let line = activeLyricLine,
           !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if line.isWordLevel {
                KaraokeLineView(
                    line: line,
                    isDuet: state.isDuet,
                    fontSize: 17,
                    weight: .semibold,
                    activeColor: lyricTint,
                    inactiveColor: .white.opacity(0.3),
                    textAlignment: .center,
                    writingDirection: lyricsWritingDirection,
                    timeAt: { date in player.interpolatedTime(at: date) },
                    fixedTime: player.isPlaying ? nil : player.currentTime,
                    isPlaybackActive: player.isPlaying && state.isExpandedRenderingActive,
                    isolatesAnimatedProgressFromLayout: true,
                    deactivationTime: line.voice == .secondary ? line.endTime : nil
                )
                .lineLimit(2)
            } else {
                lyricsTypeface.text(line.text, size: 17, weight: .semibold)
                    .foregroundStyle(lyricTint)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .environment(\.layoutDirection, lyricLayoutDirection)
            }
        } else if player.isLiveRadio {
            Text(player.currentRadioStation?.name ?? "")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
        } else if hasSomethingPlaying, state.lyrics.isEmpty {
            Text("no_lyrics")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.4))
        } else {
            Image(systemName: "ellipsis")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white.opacity(0.35))
                .symbolEffect(.variableColor.iterative, isActive: player.isPlaying && !reduceMotion)
        }
    }

    private var footer: some View {
        let desktopLyricsVisible = keepsDesktopLyricsVisible || MacPlaybackBarPlacement.shared.mode == .desktopLyrics
        return HStack(spacing: 10) {
            if player.isLiveRadio {
                HStack(spacing: 6) {
                    Circle().fill(Color.red).frame(width: 6, height: 6)
                    Text("live_badge")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer(minLength: 0)
            } else if player.currentSong != nil {
                IslandScrubber(colors: lightColors)
            } else {
                Spacer(minLength: 0)
            }
            // 和菜单栏弹窗里的「打开主窗口」同一条路:主窗口在就拉到前面,关掉了就重建。
            islandButton("macwindow", size: 12, help: "open_main_window") {
                PrimuseAppDelegate.shared?.openMainWindow()
            }
            .accessibilityIdentifier("lyricsIsland.openMainWindow")
            islandButton(
                state.alwaysOnTop ? "pin.fill" : "pin",
                size: 11,
                help: "lyrics_island_always_on_top",
                selected: state.alwaysOnTop
            ) {
                onAlwaysOnTopChange(!state.alwaysOnTop)
            }
            .accessibilityIdentifier("lyricsIsland.alwaysOnTop")
            .accessibilityValue(Text(
                state.alwaysOnTop
                    ? "desktop_widget_sync_status_enabled"
                    : "desktop_widget_sync_status_disabled"
            ))
            islandButton(
                desktopLyricsVisible ? "text.bubble.fill" : "text.bubble",
                size: 12,
                help: desktopLyricsVisible ? "hide_desktop_lyrics" : "show_desktop_lyrics",
                selected: desktopLyricsVisible
            ) {
                onToggleDesktop()
            }
            .accessibilityIdentifier("lyricsIsland.desktopLyrics")
            .accessibilityValue(Text(desktopLyricsVisible
                ? "desktop_widget_sync_status_enabled" : "desktop_widget_sync_status_disabled"))
            islandButton("xmark", size: 11, help: "hide_lyrics_island") {
                onClose()
            }
        }
    }

    private func islandButton(
        _ symbol: String,
        size: CGFloat,
        help: LocalizedStringKey,
        selected: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(selected ? selectedTint : .white)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(IslandControlButtonStyle())
        .pmPointingHand()
        .help(Text(help))
        .accessibilityLabel(Text(help))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func artwork(side: CGFloat, cornerRadius: CGFloat) -> some View {
        if player.isLiveRadio, let station = player.currentRadioStation {
            RadioStationArtworkView(station: station, size: side, cornerRadius: cornerRadius)
        } else if let song = player.currentSong {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: side,
                cornerRadius: cornerRadius,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat,
                revisionToken: player.coverRevision
            )
            .artworkCrossfade()
        } else {
            CoverArtView(data: nil, size: side, cornerRadius: cornerRadius)
        }
    }

    // MARK: - Now playing text

    private var displayTitle: String? {
        if let title = player.currentSong?.title, !title.isEmpty { return title }
        return player.currentRadioStation?.name
    }

    private var compactSubtitle: String? {
        if player.isLiveRadio {
            let name = player.currentRadioStation?.name
            return name == displayTitle ? nil : name
        }
        guard let song = player.currentSong,
              let artist = library.artistDisplayName(for: song),
              !artist.isEmpty else { return nil }
        return artist
    }

    private var headerSubtitle: String? {
        if player.isLiveRadio { return compactSubtitle }
        let parts = [compactSubtitle, player.currentSong?.albumTitle]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Lyrics state

    private var lyricsWritingDirection: LyricWritingDirection {
        LyricWritingDirectionPolicy.resolve(in: state.lyrics)
    }

    private var lyricLayoutDirection: LayoutDirection {
        switch lyricsWritingDirection {
        case .natural: inheritedLayoutDirection
        case .leftToRight: .leftToRight
        case .rightToLeft: .rightToLeft
        }
    }

    private var activeLyricLine: LyricLine? {
        guard state.lyrics.indices.contains(state.currentIndex) else { return nil }
        return state.lyrics[state.currentIndex]
    }

    private var nextLyricLine: LyricLine? {
        let next = state.currentIndex + 1
        guard !state.lyrics.isEmpty, next < state.lyrics.count else { return nil }
        return state.lyrics[next]
    }

    private struct LyricsLoadTaskIdentity: Hashable {
        let songID: String?
        let isLiveRadio: Bool
        let revision: UInt
    }

    private struct PendingLyricsOverride {
        let songID: String
        let lyrics: [LyricLine]
    }

    private var lyricsLoadTaskIdentity: LyricsLoadTaskIdentity {
        LyricsLoadTaskIdentity(
            songID: player.currentSong?.id,
            isLiveRadio: player.isLiveRadio,
            revision: lyricsLoadRevision &+ LyricsTrackSelectionStore.shared.displayRevision()
        )
    }

    private func refreshLyrics() async {
        if let pendingLyricsOverride,
           pendingLyricsOverride.songID == player.currentSong?.id {
            self.pendingLyricsOverride = nil
            state.updateLyrics(pendingLyricsOverride.lyrics, songID: pendingLyricsOverride.songID)
            updateIndex(time: player.currentTime)
            return
        }
        pendingLyricsOverride = nil
        // 面板重建（再次上岛）时同一首歌的歌词已经在状态里，不必清空重读 ——
        // 否则会先闪一下歌名再换回歌词。歌词被改过会带着新的修订号进来，照常重读。
        if lyricsLoadTaskIdentity.revision == 0,
           let songID = player.currentSong?.id,
           state.lyricsSongID == songID,
           !player.isLiveRadio {
            updateIndex(time: player.currentTime)
            return
        }
        await reloadLyrics()
    }

    private func reloadLyrics() async {
        // 直播电台没有歌词可跟。
        guard let song = player.currentSong, !player.isLiveRadio else {
            state.updateLyrics([], songID: nil)
            state.currentIndex = -1
            return
        }
        state.updateLyrics([], songID: nil)
        state.currentIndex = -1
        let loaded = await LyricsLoader.loadForDisplay(
            for: song,
            sourceManager: sourceManager,
            sourceType: sourcesStore.source(id: song.sourceID)?.type
        )
        guard !Task.isCancelled, player.currentSong?.id == song.id else { return }
        state.updateLyrics(loaded, songID: song.id)
        updateIndex(time: player.currentTime)
    }

    private func updateIndex(time: TimeInterval) {
        let index = LyricPlaybackPositionPolicy.activeLineIndex(in: state.lyrics, at: time) ?? -1
        if state.currentIndex != index { state.currentIndex = index }
    }
}
#endif
