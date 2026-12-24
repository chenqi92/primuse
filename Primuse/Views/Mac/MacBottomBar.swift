#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

/// 1.6 重设计的底部 Now Playing Bar — 三列布局: 左 cover+title+heart, 中
/// transport+scrubber, 右 secondary controls + volume。两套外观 (Liquid Glass
/// / Classic Material) 由 `pmAppearance` 环境驱动。
struct MacBottomBar: View {
    var isFloating = false
    var isExpanded: Bool = false
    var isQueueShown: Bool = false
    var onToggleNowPlaying: () -> Void = {}
    var onToggleQueue: () -> Void = {}
    var onMiniPlayer: () -> Void = {}
    var onFullScreen: () -> Void = {}
    var onPickFullscreenEffect: () -> Void = {}
    var isFullscreenEffectPickerShown: Bool = false

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(\.pmAppearance) private var mode
    @AppStorage(PlayerAppearancePreferences.showsVolumeBarKey)
    private var showsPlayerVolumeBar = PlayerAppearancePreferences.showsVolumeBarByDefault
    @AppStorage(PlayerAppearancePreferences.showsAlbumInSubtitleKey)
    private var showsAlbumInSubtitle = PlayerAppearancePreferences.showsAlbumInSubtitleByDefault

    @State private var airPlayShown = false
    @State private var castShown = false
    @State private var coverMenuShown = false
    @State private var sleepTimerShown = false
    @State private var libraryActions = NowPlayingLibraryActions()

    static func backgroundShape(isFloating: Bool, appearance: PMAppearanceMode) -> UnevenRoundedRectangle {
        let topRadius: CGFloat = isFloating || appearance == .glass ? 14 : 0
        let bottomRadius: CGFloat = isFloating ? 14 : 0
        return UnevenRoundedRectangle(
            topLeadingRadius: topRadius,
            bottomLeadingRadius: bottomRadius,
            bottomTrailingRadius: bottomRadius,
            topTrailingRadius: topRadius,
            style: .continuous
        )
    }

    var body: some View {
        let hasSideInset = isFloating || mode == .glass
        HStack(alignment: .center, spacing: 14) {
            // 两侧同宽, 中间的传输键才居中。右侧多了睡眠定时键, 两侧一起放宽。
            leftColumn
                .frame(width: 284, alignment: .leading)
            transportColumn
                .frame(maxWidth: .infinity)
            rightColumn
                .frame(width: 284, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(height: PMSize.bottomBar)
        .background {
            let shape = Self.backgroundShape(isFloating: isFloating, appearance: mode)
            ZStack {
                if mode == .glass {
                    shape.fill(.ultraThinMaterial)     // 半透模糊, 只在圆角内
                    shape.fill(PMColor.barGlassFill)   // 叠一层品牌半透色拉对比 (设计 pm-glass)
                } else {
                    shape.fill(PMColor.bgElev)         // 经典模式: 实色
                }
                // 顶边高光 (Apple "玻璃感" 配方 inset 0 1px 0 rgba(255,255,255,.3))
                shape.strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.4), .white.opacity(0.06)],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )
            }
        }
        .shadow(color: .black.opacity(hasSideInset ? 0.18 : 0), radius: 12, y: -3)
        .padding(.horizontal, hasSideInset ? MacPlaybackBarMode.floating.windowInset : 0)
        .nowPlayingLibraryActionAlert(libraryActions)
    }

    // MARK: - Left column

    private var leftColumn: some View {
        HStack(spacing: 10) {
            MacBottomBarCoverButton(isExpanded: isExpanded, action: onToggleNowPlaying) {
                coverThumb
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(isSpokenWord
                        ? SpokenWordPlayerText.bookTitle(player)
                        : (player.currentSong?.title ?? String(localized: "player_empty_title")))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(player.currentSong == nil ? PMColor.textMuted : PMColor.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let chapterLabel {
                        Text(chapterLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(PMColor.textMuted)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                Text(metaLine.isEmpty ? String(localized: "player_empty_message") : metaLine)
                    .font(.system(size: 11.5))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .contentTransition(.opacity)
            .pmAnimation(.trackChange, value: player.currentSong?.id)

            Spacer(minLength: 4)

            MacNowPlayingLikeButton(actions: libraryActions)
                .buttonStyle(.plain)
        }
    }

    private var coverThumb: some View {
        Group {
            if let station = player.currentRadioStation, player.isLiveRadio {
                RadioStationArtworkView(station: station, size: 48, cornerRadius: 5)
            } else if let song = player.currentSong {
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 48, cornerRadius: 5,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
                .artworkCrossfade()
            } else {
                CoverArtView(data: nil, size: 48, cornerRadius: 5)
            }
        }
    }

    private var isSpokenWord: Bool {
        player.currentItemIsSpokenWord && !player.isLiveRadio
    }

    /// 有声内容的标题是书名, 后面跟「第 n / m 章」。
    private var chapterLabel: String? {
        guard isSpokenWord else { return nil }
        return SpokenWordPlayerText.partPosition(player.spokenWordNowPlayingSummary(live: false))
    }

    private var metaLine: String {
        if let song = player.currentSong, player.iCloudDownloadingSongID == song.id {
            return player.iCloudDownloadStatusText(for: song.id)
        }
        // 有声内容第二行是正在听的章与演播者。
        if isSpokenWord {
            return [SpokenWordPlayerText.partTitle(player), SpokenWordPlayerText.author(player)]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
        }
        // 「歌名下显示专辑名」关掉时音乐只写艺人(和播放页同一个开关);电台照旧。
        let parts = [
            player.currentSong.flatMap { library.artistDisplayName(for: $0) },
            showsAlbumInSubtitle || player.isLiveRadio ? player.currentSong?.albumDisplayTitle : nil,
        ]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    // MARK: - Transport column

    private var transportColumn: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                // 有声内容两端换成上一章 / 下一章: 一本书不随机, 也不单曲循环。
                if isSpokenWord {
                    transportBtn("backward.end.fill", size: 12,
                                 help: SpokenWordPlayerText.partButtonLabelKey(player, forward: false)) {
                        player.goToPreviousSpokenWordPart()
                    }
                    .pmFadeTransition()
                } else if !player.isLiveRadio {
                    let shuffleKey = ShuffleKeyState(shuffleEnabled: player.shuffleEnabled, queueCount: player.queueCount)
                    transportBtn(shuffleKey.symbolName, size: 13, active: shuffleKey.isActive,
                                 isToggle: true, help: "shuffle") {
                        player.shuffleEnabled.toggle()
                    }
                    .pmPlaybackModeSymbolEffect(shuffleEnabled: player.shuffleEnabled, repeatMode: 0)
                    // 右键选抽歌偏好(#332),左键照旧开关随机。
                    .contextMenu {
                        Picker(selection: Binding(
                            get: { player.playbackSettings.shufflePreference },
                            set: { player.playbackSettings.shufflePreference = $0 }
                        )) {
                            ForEach(ShufflePreference.allCases) { preference in
                                Text(verbatim: preference.displayName).tag(preference)
                            }
                        } label: {
                            Text("shuffle_preference_title")
                        }
                        .pickerStyle(.inline)
                    }
                    .pmFadeTransition()
                }
                if player.currentItemIsSpokenWord, !player.isLiveRadio {
                    transportBtn(player.spokenWordSkipBackwardSymbol, size: 13, help: "a11y_skip_backward") {
                        player.skipSpokenWordBackward()
                    }
                    .pmFadeTransition()
                } else if !player.isLiveRadio || player.canSwitchRadioStation {
                    transportBtn("backward.fill", size: 13, help: player.isLiveRadio ? "radio_previous_station" : "previous_song") {
                        Task { await player.previous() }
                    }
                    .pmFadeTransition()
                }
                Button {
                    guard !(player.isLoading && !player.isLiveRadio) else { return }
                    player.togglePlayPause()
                } label: {
                    ZStack {
                        Circle().fill(PMColor.brand).frame(width: 36, height: 36)
                        if player.showsLoadingIndicator && !player.isLiveRadio {
                            ProgressView().controlSize(.small).tint(.white)
                                .pmFadeTransition(motion: .control)
                        } else {
                            Image(systemName: playPauseSymbolName)
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                                .contentTransition(.symbolEffect(.replace))
                                // play.fill 的视觉重心偏左, 补 1pt。跟符号互换放进
                                // 同一个事务, 否则符号在淡、位移在跳。
                                .offset(x: playPauseSymbolName == "play.fill" ? 1 : 0)
                                .pmAnimation(.control, value: playPauseSymbolName)
                                .pmFadeTransition(motion: .control)
                        }
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(player.showsLoadingIndicator && !player.isLiveRadio)
                .help(Text(player.isLiveRadio && (player.isPlaying || player.isLoading)
                    ? "radio_stop"
                    : (player.isPlaying || player.isLoading ? "pause" : "play")))
                .accessibilityLabel(Text(player.isLiveRadio && (player.isPlaying || player.isLoading)
                    ? "radio_stop"
                    : (player.isPlaying || player.isLoading ? "pause" : "play")))

                if player.currentItemIsSpokenWord, !player.isLiveRadio {
                    transportBtn(player.spokenWordSkipForwardSymbol, size: 13, help: "a11y_skip_forward") {
                        player.skipSpokenWordForward()
                    }
                    .pmFadeTransition()
                } else if !player.isLiveRadio || player.canSwitchRadioStation {
                    transportBtn("forward.fill", size: 13, help: player.isLiveRadio ? "radio_next_station" : "next_song") {
                        Task { await player.next() }
                    }
                    .pmFadeTransition()
                }
                if isSpokenWord {
                    transportBtn("forward.end.fill", size: 12,
                                 help: SpokenWordPlayerText.partButtonLabelKey(player, forward: true)) {
                        player.goToNextSpokenWordPart()
                    }
                    .disabled(!player.canGoToNextSpokenWordPart)
                    .pmFadeTransition()
                } else if !player.isLiveRadio {
                    transportBtn(repeatIconName, size: 13, active: player.repeatMode != .off,
                                 isToggle: true, help: "repeat") {
                        cycleRepeat()
                    }
                    .pmPlaybackModeSymbolEffect(shuffleEnabled: false, repeatMode: player.repeatMode)
                    .pmFadeTransition()
                }
            }
            // 电台态没有随机/循环/上下曲, 整组按钮要进出。只盯这一个布尔。
            .pmAnimation(.panel, value: player.isLiveRadio)

            scrubberRow
        }
    }

    private var scrubberRow: some View {
        MacBottomBarProgress()
    }

    /// 播放键的图标名。抽成属性是为了让符号互换和 1pt 光学补偿共用同一个触发值。
    private var playPauseSymbolName: String {
        if player.isLiveRadio && (player.isPlaying || player.isLoading) { return "stop.fill" }
        return player.isPlaying || player.isLoading ? "pause.fill" : "play.fill"
    }

    private var repeatIconName: String {
        switch player.repeatMode {
        case .off, .all: return "repeat"
        case .one:       return "repeat.1"
        }
    }

    private func cycleRepeat() {
        switch player.repeatMode {
        case .off: player.repeatMode = .all
        case .all: player.repeatMode = .one
        case .one: player.repeatMode = .off
        }
    }

    /// `isToggle` 区分开关型按钮(随机、循环)与普通传输键(上一首、下一首)。
    /// 只有开关型才需要「关闭态压淡 + 开启态圆底」这套状态表达 —— 传输键没有
    /// 状态可言，压淡只会让它看起来像被禁用。
    private func transportBtn(_ symbol: String, size: CGFloat,
                              active: Bool = false,
                              isToggle: Bool = false,
                              help: LocalizedStringKey,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(
                    active ? PMColor.brand : (isToggle ? PMColor.textMuted : PMColor.text)
                )
                .frame(width: 28, height: 28)
                .playbackToggleHighlight(
                    isActive: isToggle && active,
                    tint: PMColor.brand,
                    diameter: 24
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(help))
        .accessibilityLabel(Text(help))
        .accessibilityValue(
            isToggle
                ? Text(active ? "a11y_value_on" : "a11y_value_off")
                : Text("")
        )
    }

    // MARK: - Right column

    private var rightColumn: some View {
        HStack(spacing: 8) {
            if !player.isLiveRadio {
                PMRoundBtn(icon: isExpanded ? "text.bubble.fill" : "text.bubble",
                           iconSize: 12, style: .plain,
                           isActive: isExpanded, help: "lyrics_word",
                           action: onToggleNowPlaying)

                PMRoundBtn(icon: isQueueShown ? "list.bullet.indent" : "list.bullet",
                           iconSize: 12, style: .plain,
                           isActive: isQueueShown, help: "queue_title") {
                    onToggleQueue()
                }

                PMRoundBtn(icon: "tv.and.hifispeaker.fill", iconSize: 12, style: .plain,
                           isActive: player.isCastingMode, help: "cast_picker_title") {
                    castShown = true
                }
                .popover(isPresented: $castShown, arrowEdge: .top) {
                    CastDevicePickerSheet()
                        .focusEffectDisabled()
                }
            }

            if player.isRepeatingCurrentSpokenWordChapter {
                PMRoundBtn(icon: "repeat.1", iconSize: 12, style: .plain,
                           isActive: true, help: "spoken_word_repeat_chapter_stop") {
                    player.setSpokenWordChapterRepeat(false)
                }
                .pmFadeTransition()
            }

            // 睡眠定时三个空间都在同一个位置; 电台没有「更多」菜单, 这是它唯一的入口。
            if player.currentSong != nil || player.isLiveRadio {
                sleepTimerButton
                    .pmFadeTransition()
            }

            volumeControl

            PMRoundBtn(icon: "rectangle.inset.filled.on.rectangle", iconSize: 12, style: .plain,
                       help: "mini_player", action: onMiniPlayer)
            fullScreenPlayerButton

            if !player.isLiveRadio {
                PlayerMoreMenu {
                    PMRoundBtnIcon(icon: "ellipsis", help: "more")
                }
                .frame(width: PMSize.medBtn, height: PMSize.medBtn)
            }
        }
    }

    private var sleepTimerButton: some View {
        PMRoundBtn(icon: player.isSleepTimerActive ? "moon.zzz.fill" : "moon.zzz",
                   iconSize: 12, style: .plain,
                   isActive: player.isSleepTimerActive || sleepTimerShown,
                   help: player.isSleepTimerActive ? "sleep_timer_active" : "sleep_timer") {
            sleepTimerShown.toggle()
        }
        .popover(isPresented: $sleepTimerShown, arrowEdge: .top) {
            MacSleepTimerPopover {
                sleepTimerShown = false
            }
            .focusEffectDisabled()
        }
    }

    /// 全屏播放只有这一个入口:进去就是系统全屏加选定的全屏效果,没有单独的「全屏」键。
    /// 音乐先在按钮上方展开效果面板(每一项都是真实舞台缩略图,与 iPhone、Apple TV 上看到的是同一套),
    /// 点哪一张就带着它进全屏,「原生」也是其中一张;电台、有声内容、MV 和没在放的时候没有效果可选,
    /// 点了直接进全屏。
    private var fullScreenPlayerButton: some View {
        let entry = MacFullScreenPlayerPolicy.entryControlAction(
            hasCurrentSong: player.currentSong != nil,
            isLiveRadio: player.isLiveRadio,
            isSpokenWord: isSpokenWord,
            isPlayingMusicVideo: player.isMusicVideoPlaybackActive
        )
        return PMRoundBtn(icon: "viewfinder.rectangular", iconSize: 12, style: .plain,
                          isActive: isFullscreenEffectPickerShown,
                          help: "full_screen_player") {
            switch entry {
            case .presentEffectPicker: onPickFullscreenEffect()
            case .enterDirectly: onFullScreen()
            }
        }
    }

    private var volumeControl: some View {
        HStack(spacing: 5) {
            Button { airPlayShown.toggle() } label: {
                PMVolumeSymbol()
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textMuted)
                    .frame(width: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("audio_output"))
            .accessibilityLabel(Text("audio_output"))
            .popover(isPresented: $airPlayShown, arrowEdge: .top) {
                AudioOutputPickerView()
            }

            if showsPlayerVolumeBar {
                PMPlaybackVolumeSlider()
                .frame(width: 72)
                .pmFadeTransition()
            }
        }
        // PMPlaybackVolumeSlider 内部禁掉了动画事务, 出入动画只能挂在它的父容器上。
        .pmAnimation(.panel, value: showsPlayerVolumeBar)
    }

}

/// 把 `currentTime` 的高频观察限制在进度条内，避免每次播放器 tick 都重算
/// 整个底栏（封面、菜单、投放设备和音量控件）。
private struct MacBottomBarProgress: View {
    @Environment(AudioPlayerService.self) private var player
    @State private var dragValue: Double?

    /// 电台态的中间列。直播流没有时长也没法拖拽，硬套音乐那套
    /// 「时间 — 进度条 — 剩余」只会留下一条空槽；这里换成实时频谱 +
    /// 连接状态 + 已连时长，宽度也收窄到内容需要的尺寸。
    private var radioStatusLine: some View {
        let isBuffering = player.isLoading
        let isActive = player.isPlaying && !isBuffering

        return HStack(spacing: PMSpace.s10) {
            HStack(spacing: 5) {
                Circle()
                    .fill(isActive ? Color.red : PMColor.textFaint)
                    .frame(width: 6, height: 6)
                Text(isBuffering ? String(localized: "radio_buffering") : String(localized: "live_badge"))
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(isActive ? PMColor.brand : PMColor.textMuted)
            }

            if isActive {
                MacRadioLevelBars()
                    .pmFadeTransition(motion: .control)
            }

            if let detail = streamDetail {
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(PMColor.textFaint)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(player.currentTime.formattedDuration)
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(PMColor.textFaint)
                .help(Text("radio_connected_for"))
        }
        .frame(maxWidth: 340)
    }

    /// 「128 kbps · MP3」。仅在左栏正显示曲目元数据时才补 —— 没有元数据时
    /// 左栏回落显示的就是 `playbackSubtitle`(同样是码率/格式)，再显示一遍就重了。
    private var streamDetail: String? {
        guard player.radioMetadataTitle?.isEmpty == false else { return nil }
        var parts: [String] = []
        if let bitRate = player.radioBitRate, bitRate > 0 {
            parts.append("\(bitRate / 1_000) kbps")
        }
        if player.radioStreamFormat != .automatic {
            parts.append(player.radioStreamFormat.displayName)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        if player.isLiveRadio {
            radioStatusLine
        } else {
        let current = dragValue ?? player.currentTime
        let duration = max(player.duration, 0.001)

        HStack(spacing: 8) {
            Text(player.currentSong == nil ? "--:--" : current.formattedDuration)
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(PMColor.textFaint)
                .frame(minWidth: 36, alignment: .trailing)

            Scrubber(
                value: current,
                total: duration,
                isInteractive: player.currentSong != nil && player.duration > 0,
                onDrag: { dragValue = $0 },
                onCommit: { value in
                    player.seek(to: value)
                    dragValue = nil
                }
            )
            .frame(height: 14)
            .opacity(player.currentSong == nil ? 0.4 : 1)

            Text(player.currentSong == nil ? "--:--" : "-\(max(0, duration - current).formattedDuration)")
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(PMColor.textFaint)
                .frame(minWidth: 36, alignment: .leading)
        }
        .frame(maxWidth: 560)
        }
    }
}

// MARK: - Scrubber

private struct Scrubber: View {
    @AppStorage(PlayerAppearancePreferences.progressThicknessKey)
    private var thicknessRawValue = PlayerTrackThickness.standard.rawValue
    let value: Double
    let total: Double
    var isInteractive = true
    var onDrag: (Double) -> Void
    var onCommit: (Double) -> Void

    @State private var hover = false
    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let frac = total > 0 ? CGFloat(max(0, min(1, value / total))) : 0
            let dotSize: CGFloat = isInteractive && (hover || dragging) ? 10 : 0
            let barHeight: CGFloat = (isInteractive && (hover || dragging) ? 4 : 3) * PlayerTrackThickness.resolved(thicknessRawValue).scale

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(PMColor.dividerStrong)
                    .frame(height: barHeight)

                Capsule()
                    .fill(PMColor.brand)
                    .frame(width: max(0, min(width, width * frac)), height: barHeight)

                if dotSize > 0 {
                    Circle()
                        .fill(.white)
                        .frame(width: dotSize, height: dotSize)
                        .shadow(color: .black.opacity(0.25), radius: 1, y: 1)
                        .overlay {
                            Circle().strokeBorder(.black.opacity(0.15), lineWidth: 0.5)
                        }
                        .offset(x: max(0, min(width - dotSize, width * frac - dotSize / 2)))
                }
            }
            .frame(height: geo.size.height, alignment: .center)
            .contentShape(Rectangle())
            .onHover { h in pmWithAnimation(.hover) { hover = h } }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard isInteractive, width > 0, total > 0 else { return }
                        dragging = true
                        let frac = max(0, min(1, g.location.x / width))
                        onDrag(Double(frac) * total)
                    }
                    .onEnded { g in
                        guard isInteractive, width > 0, total > 0 else { dragging = false; return }
                        let frac = max(0, min(1, g.location.x / width))
                        onCommit(Double(frac) * total)
                        dragging = false
                    }
            )
        }
        .allowsHitTesting(isInteractive)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("desktop_lyrics_island_progress"))
        .accessibilityValue(Text(verbatim: isInteractive ? "\(value.formattedDuration) / \(total.formattedDuration)" : "--:--"))
        .accessibilityAdjustableAction { direction in
            guard isInteractive, total > 0 else { return }
            let delta: Double = direction == .increment ? 10 : -10
            onCommit(min(total, max(0, value + delta)))
        }
    }
}

// MARK: - Like

/// 正在播的这一首的「喜欢」:底栏、歌词岛、菜单栏弹窗共用这一颗,判定和写法只在这里。
/// 有声书的每个文件也能加进「我喜欢」;播客单集记在播客自己的喜欢里;搜索里点播的
/// Apple Music 歌先加进资料库、同步进曲库,再标喜欢。电台没有这颗。
///
/// 按钮样式由外面的 `.buttonStyle` 定;没做成时的说明由持有 `actions` 的一方挂
/// (主窗口用 `nowPlayingLibraryActionAlert`,岛和菜单栏用 `macStandaloneLibraryActionAlert`)。
struct MacNowPlayingLikeButton: View {
    let actions: NowPlayingLibraryActions
    var symbolSize: CGFloat = 13
    var symbolWeight: Font.Weight = .regular
    var side: CGFloat = 28
    var likedTint: Color = PMColor.brand
    var idleTint: Color = PMColor.textMuted
    var spinnerTint: Color?

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library

    var body: some View {
        if let song = player.currentSong, !player.isLiveRadio {
            let isEpisode = PodcastPlaybackSong.isEpisode(song)
            let liked = isEpisode
                ? PodcastStore.shared.isLiked(episodeID: song.id)
                : NowPlayingLibraryActions.isLiked(song, library: library)
            Button {
                if isEpisode {
                    player.toggleLikeForCurrentPodcastEpisode()
                } else {
                    Task { await actions.perform(.like(!liked), song: song, library: library) }
                }
            } label: {
                Image(systemName: LikeSymbolStyle.current.symbol(isLiked: liked))
                    .font(.system(size: symbolSize, weight: symbolWeight))
                    .foregroundStyle(liked ? likedTint : idleTint)
                    .pmLikeBurst(isLiked: liked, identity: song.id, tint: likedTint)
                    .opacity(actions.isBusy ? 0 : 1)
                    .overlay {
                        if actions.isBusy {
                            ProgressView().controlSize(.mini).tint(spinnerTint)
                        }
                    }
                    .frame(width: side, height: side)
                    .contentShape(Rectangle())
            }
            .disabled(actions.isBusy)
            .help(Text(liked ? "a11y_unlike" : "a11y_like"))
            .accessibilityLabel(Text(liked ? "a11y_unlike" : "a11y_like"))
            .pmAnimation(.hover, value: liked)
        }
    }
}

extension View {
    /// 歌词岛、菜单栏弹窗里「喜欢」没做成时的说明。岛的面板当不了 key 窗口,菜单栏弹窗
    /// 一点别处就收起,SwiftUI 的 alert 挂在它们上面要么出不来、要么跟着弹窗一起没了,
    /// 这里改弹一个独立的系统提示框。
    func macStandaloneLibraryActionAlert(_ actions: NowPlayingLibraryActions) -> some View {
        onChange(of: actions.failureMessage) { _, message in
            guard let message else { return }
            let title = actions.failureTitle
            actions.failureMessage = nil
            // 等这一轮视图更新走完再进模态循环。
            Task { @MainActor in
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = title
                alert.informativeText = message
                alert.addButton(withTitle: String(localized: "done"))
                NSApp.activate()
                alert.runModal()
            }
        }
    }
}

// MARK: - PlayerMoreMenu label helper

/// 没有点击行为的纯展示 icon — 给 PlayerMoreMenu 当 label 用 (PlayerMoreMenu
/// 自己接管点击)。复用 PMRoundBtn 的视觉但不要 button。
/// 电台态的律动条。**装饰性动画，不是真实频谱** —— 直播流走 `AVPlayer`，
/// 拿不到 `AudioVisualizerService` 依赖的 `AVAudioEngine` tap，所以这里只
/// 用固定相位差的正弦摆动表示「正在出声」。仅在真的在播时才挂起来(调用方
/// 已用 `isActive` 判过)，不会在暂停/缓冲时空跳。
private struct MacRadioLevelBars: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = false

    private let heights: [CGFloat] = [5, 11, 7, 13, 8]

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(heights.enumerated()), id: \.offset) { index, height in
                Capsule()
                    .fill(PMColor.brand.opacity(0.75))
                    .frame(width: 2, height: phase ? height : height * 0.4)
                    .animation(
                        reduceMotion
                            ? nil
                            : .easeInOut(duration: 0.42 + Double(index) * 0.07)
                                .repeatForever(autoreverses: true),
                        value: phase
                    )
            }
        }
        .frame(height: 14)
        .accessibilityHidden(true)
        .onAppear { phase = true }
        .onDisappear { phase = false }
    }
}

private struct PMRoundBtnIcon: View {
    var icon: String
    var help: LocalizedStringKey

    @Environment(\.pmAppearance) private var mode
    @State private var hover = false

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(PMColor.text)
            .frame(width: PMSize.medBtn, height: PMSize.medBtn)
            .background(hover ? (mode == .glass ? PMColor.glassBtnHover : PMColor.matBtnHover) : .clear, in: .circle)
            .help(Text(help))
            .onHover { hover = $0 }
            .pmAnimation(.hover, value: hover)
    }
}


// MARK: - Listening space style

/// 三个收听空间在 Mac 上的共用小零件: 正在播的是哪个空间、每个空间的颜色。
/// 首页「接着听」和睡眠定时面板都从这里取, 免得各处各判一遍。
enum MacListeningSpaceStyle {
    /// 正在播 (或暂停在) 哪个空间; 什么都没有时为 nil。
    @MainActor
    static func playingSpace(of player: AudioPlayerService) -> ListeningSpace? {
        if player.isLiveRadio { return .radio }
        guard let song = player.currentSong else { return nil }
        if PodcastPlaybackSong.isEpisode(song) { return .podcast }
        return player.currentItemIsSpokenWord ? .spokenWord : .music
    }

    /// 颜色与 iPhone / Apple TV 同源 (`ListeningSpace.tint`)。
    @MainActor
    static func color(for space: ListeningSpace) -> Color {
        space.tint
    }
}

/// 底栏左边的封面:点一下展开或收起播放页。指上去时封面微微放大、压暗,中间亮出展开/收起的箭头,
/// 手形指针提示能点。悬停状态记在这里,不让整条底栏跟着重算。
private struct MacBottomBarCoverButton<Cover: View>: View {
    let isExpanded: Bool
    let action: () -> Void
    @ViewBuilder let cover: Cover
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            cover
                .overlay {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.black.opacity(hovering ? 0.34 : 0))
                }
                .overlay {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                        .opacity(hovering ? 1 : 0)
                }
                .scaleEffect(hovering && !reduceMotion ? 1.05 : 1)
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .pmPointingHand()
        .onHover { isHovering in
            pmWithAnimation(.hover) { hovering = isHovering }
        }
        .help(Text(isExpanded ? "close" : "now_playing"))
        .accessibilityLabel(Text(isExpanded ? "close" : "now_playing"))
    }
}


struct MacBottomBarSlot: View {
    @Binding var nowPlayingPresented: Bool
    @Binding var queuePresented: Bool
    @Binding var showsRecommendationsPanel: Bool
    @Binding var showsFullscreenEffectPicker: Bool
    let onMiniPlayer: () -> Void
    let onFullScreen: () -> Void
    @State private var preview: MacPlaybackBarDrop.Preview?

    var body: some View {
        let mode = MacPlaybackBarPlacement.shared.mode
        let isFloating = (preview?.mode ?? mode) != .docked
        MacBottomBar(
            isFloating: isFloating,
            isExpanded: nowPlayingPresented,
            isQueueShown: queuePresented,
            onToggleNowPlaying: {
                pmWithAnimation(.panel) {
                    nowPlayingPresented.toggle()
                }
            },
            onToggleQueue: {
                pmWithAnimation(.panel) {
                    queuePresented.toggle()
                    if queuePresented { showsRecommendationsPanel = false }
                }
            },
            onMiniPlayer: onMiniPlayer,
            onFullScreen: onFullScreen,
            onPickFullscreenEffect: {
                pmWithAnimation(.panel) {
                    showsFullscreenEffectPicker.toggle()
                }
            },
            isFullscreenEffectPickerShown: showsFullscreenEffectPicker
        )
        .overlay(alignment: .top) {
            MacPlaybackBarDragHandle { preview = $0 }
                .frame(width: 48, height: 12)
        }
        .offset(y: mode.windowInset - (preview?.bottomInset ?? mode.windowInset))
        .opacity(preview?.mode == .desktopLyrics ? 0.32 : 1)
        .padding(.bottom, mode.windowInset)
    }
}

private struct MacPlaybackBarDragHandle: NSViewRepresentable {
    let onPreview: (MacPlaybackBarDrop.Preview?) -> Void

    func makeNSView(context: Context) -> MacPlaybackBarDragHandleView {
        MacPlaybackBarDragHandleView(frame: .zero)
    }

    func updateNSView(_ view: MacPlaybackBarDragHandleView, context: Context) {
        view.onPreview = onPreview
    }
}

struct MacDesktopLyricsCommands: Commands {
    @AppStorage(MacLyricsVisibilityPreferences.desktopKey)
    private var keepsDesktopLyricsVisible = false
    @AppStorage("desktopLyricsLocked")
    private var desktopLyricsLocked = false
    @AppStorage(MacLyricsVisibilityPreferences.islandKey)
    private var desktopLyricsIslandVisible = false
    @AppStorage(MacMenuBarController.lyricsEnabledKey)
    private var menuBarLyricsEnabled = false
    @State private var shortcutStore = MacKeyboardShortcutStore.shared

    var body: some Commands {
        let placement = MacPlaybackBarPlacement.shared
        let desktopLyricsVisible = keepsDesktopLyricsVisible || placement.mode == .desktopLyrics
        CommandGroup(after: .toolbar) {
            Button(desktopLyricsVisible ? "hide_desktop_lyrics" : "show_desktop_lyrics") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.showDesktopLyrics)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .showDesktopLyrics))

            Button("playback_bar_show") {
                placement.set(.docked)
                PrimuseAppDelegate.shared?.openMainWindow()
            }
            .disabled(placement.mode.isInWindow)

            Toggle("lock_desktop_lyrics", isOn: shortcutStore.menuToggleBinding(
                get: { desktopLyricsLocked },
                set: { desktopLyricsLocked = $0 }
            ))
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleDesktopLyricsLock))

            Toggle("desktop_lyrics_island", isOn: shortcutStore.menuToggleBinding(
                get: { desktopLyricsIslandVisible },
                set: { visible in
                    if visible != desktopLyricsIslandVisible {
                        PrimuseAppDelegate.shared?.toggleDesktopLyricsIsland()
                    }
                }
            ))
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleLyricsIsland))

            Toggle("menu_bar_lyrics", isOn: shortcutStore.menuToggleBinding(
                get: { menuBarLyricsEnabled },
                set: { menuBarLyricsEnabled = $0 }
            ))
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleMenuBarLyrics))

            Divider()

            Button("mini_player") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.showMiniPlayer)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .showMiniPlayer))

            Button("keyboard_shortcut_toggle_queue") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.toggleQueuePanel)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleQueuePanel))

            Button("keyboard_shortcut_toggle_now_playing") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.toggleNowPlaying)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleNowPlaying))

            Button("full_screen_player") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.toggleFullScreenPlayer)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleFullScreenPlayer))

            Button("open_main_window") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.openMainWindow)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .openMainWindow))

            Divider()

            Button("search_title") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.focusSearch)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .focusSearch))

            Button("keyboard_shortcut_navigate_back") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.navigateBack)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .navigateBack))

            Button("keyboard_shortcut_navigate_forward") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.navigateForward)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .navigateForward))

            Divider()

            Button("server_refresh_menu_item") {
                Task {
                    await AppServices.shared.serverCatalogAutoRefresh
                        .refreshNow(reportsNothingToCheck: true)
                }
            }
            .keyboardShortcut("r", modifiers: .command)

            Divider()

            Button("library_recommendations_title") {
                NotificationCenter.default.post(name: .primuseToggleRecommendationsPanel, object: nil)
            }
            Button("stats_title") {
                NotificationCenter.default.post(name: .primuseOpenListeningStats, object: nil)
            }
        }
    }
}
#endif
