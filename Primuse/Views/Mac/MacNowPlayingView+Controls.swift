#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

extension MacNowPlayingView {
    /// 右上角那排浮动控件。
    @ViewBuilder
    func topRightControls(surfaceWidth: CGFloat) -> some View {
        if !isImmersiveStageActive && !isMusicVideoStageActive {
            let visibility = controlsVisibility
            VStack(alignment: .trailing, spacing: 10) {
                if player.isLiveRadio {
                    radioFloatingControls(visibility: visibility)
                } else {
                    floatingControls(visibility: visibility, columns: playerColumns(surfaceWidth: surfaceWidth))
                }
                if visibility.showsVolumePill {
                    nowPlayingVolumePill
                }
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .named(Self.surfaceSpace)).maxY
            } action: { floatingControlsBottom = $0 }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { floatingControlsWidth = $0 }
            .padding(floatingControlsInset)
            .pmLogFrame("topRight")
        }
    }

    var floatingControlsInset: CGFloat { isWindowFullScreen ? 24 : 16 }

    /// 封面一栏和右栏按播放页宽度怎么分(窄了先缩封面栏,再收成一栏),见 `MacNowPlayingControlsPolicy.columnLayout`。
    func playerColumns(surfaceWidth: CGFloat) -> MacNowPlayingControlsPolicy.ColumnLayout {
        MacNowPlayingControlsPolicy.columnLayout(surfaceWidth: surfaceWidth, isWindowFullScreen: isWindowFullScreen)
    }

    /// 左栏里翻右栏某一页的入口(点书封看文稿、「接下来」):一栏只摆着封面时一并换到右栏那一屏。
    func revealContents(_ tab: SpokenWordContentsView.Tab) {
        contentsRequestedTab = tab
        showsSidePaneInSingleColumn = true
    }

    /// 一栏时整屏排在右上角按钮排下面:按钮排横跨了大半个宽度,标准的顶部留白躲不开它。返回比标准多让的高度。
    func singleColumnTopExtra(_ columns: MacNowPlayingControlsPolicy.ColumnLayout) -> CGFloat {
        guard columns.isSingleColumn else { return 0 }
        return max(0, floatingControlsBottom + 12 - (isWindowFullScreen ? 70 : 50))
    }

    /// 全屏时左上角的退出与效果入口。
    @ViewBuilder
    var topLeftControls: some View {
        if isWindowFullScreen, !isImmersiveStageActive, !isMusicVideoStageActive {
            HStack(spacing: 10) {
                exitFullScreenPill
                if MacFullScreenPlayerPolicy.offersEffects(
                    hasCurrentSong: player.currentSong != nil,
                    isLiveRadio: player.isLiveRadio,
                    isSpokenWord: isSpokenWord
                ) {
                    nativeFullscreenEffectButton
                }
            }
            .padding(.top, 18)
            .padding(.leading, 22)
        }
    }

    /// 效果面板开着时铺在下面的遮罩，点它就收起。
    @ViewBuilder
    var fullscreenEffectScrim: some View {
        if !isImmersiveStageActive, !isMusicVideoStageActive,
           showsNativeFullscreenEffectPicker,
           (isWindowFullScreen || controlsVisibility.showsFloatingFullScreenEntry) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { closeFullscreenEffectPicker() }
                .accessibilityHidden(true)
        }
    }

    /// 全屏态贴左上角按钮展开，窗口无底栏态贴右上角全屏播放键展开。
    @ViewBuilder
    var fullscreenEffectPanel: some View {
        if !isImmersiveStageActive, !isMusicVideoStageActive,
           showsNativeFullscreenEffectPicker {
            if isWindowFullScreen {
                MacImmersiveEffectPicker(
                    selected: fullscreenPlayerEffect,
                    effects: FullscreenPlayerEffect.allCases,
                    palette: ImmersiveArtworkPalette(
                        primary: theme.accentColor,
                        secondary: theme.secondaryDarkAccent
                    ),
                    onSelect: { candidate in
                        closeFullscreenEffectPicker()
                        selectFullscreenEffect(candidate)
                    },
                    onClose: { closeFullscreenEffectPicker() }
                )
                .padding(.top, 58)
                .padding(.leading, 22)
                .transition(
                    .scale(scale: 0.96, anchor: .topLeading).combined(with: .opacity)
                )
            } else if controlsVisibility.showsFloatingFullScreenEntry {
                MacImmersiveEffectPicker(
                    selected: fullscreenPlayerEffect,
                    effects: FullscreenPlayerEffect.allCases,
                    palette: ImmersiveArtworkPalette(
                        primary: theme.accentColor,
                        secondary: theme.secondaryDarkAccent
                    ),
                    launchActionTitle: "enter_full_screen",
                    onSelect: { candidate in
                        closeFullscreenEffectPicker()
                        enterFullScreenFromWindowControls(with: candidate)
                    },
                    onClose: { closeFullscreenEffectPicker() }
                )
                .onExitCommand { closeFullscreenEffectPicker() }
                .padding(.top, 58)
                .padding(.trailing, 16)
                .transition(
                    .scale(scale: 0.96, anchor: .topTrailing).combined(with: .opacity)
                )
            }
        }
    }

    // MARK: - Top-right floating buttons

    private func radioFloatingControls(visibility: MacNowPlayingControlsPolicy.Visibility) -> some View {
        HStack(spacing: 8) {
            // 「刚播过」: 这个台最近放过的标题, 在电台详情页里 (共用 iPhone 那一页)。
            if let station = player.currentRadioStation {
                Button { radioDetailStationID = station.id } label: {
                    circleIcon("clock.arrow.circlepath")
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text("radio_detail_heard_title"))
                .accessibilityLabel(Text("radio_detail_heard_title"))
                .sheet(item: Binding(
                    get: { radioDetailStationID.map(MacRadioDetailTarget.init) },
                    set: { radioDetailStationID = $0?.id }
                )) { target in
                    RadioStationDetailView(stationID: target.id)
                        .frame(minWidth: 420, minHeight: 540)
                }
            }
            if NowPlayingRadioControlLayout.decode(radioControlLayoutStorage).isShown(.voiceBoost) {
                RadioVoiceEnhanceToggleButton(style: .circle(primary: playerPrimaryColor, onAccent: theme.onAccent, accent: theme.accentColor))
            }
            // 电台没有「更多」菜单, 睡眠定时直接放在这排。
            Button { showsRadioSleepTimer.toggle() } label: {
                circleIcon(player.isSleepTimerActive ? "moon.zzz.fill" : "moon.zzz",
                           tint: player.isSleepTimerActive ? theme.onAccent : nil,
                           fill: player.isSleepTimerActive ? theme.accentColor.opacity(0.9) : nil)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .pmGlassControl(Circle())
            .help(player.isSleepTimerActive ? Text("sleep_timer_active") : Text("sleep_timer"))
            .accessibilityLabel(player.isSleepTimerActive ? Text("sleep_timer_active") : Text("sleep_timer"))
            .popover(isPresented: $showsRadioSleepTimer, arrowEdge: .bottom) {
                MacSleepTimerPopover {
                    showsRadioSleepTimer = false
                }
                .focusEffectDisabled()
            }
            if let url = player.currentRadioStation?.url {
                ShareLink(item: url) {
                    circleIcon("square.and.arrow.up")
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text("share"))
                .accessibilityLabel(Text("share"))
            }
            if visibility.showsStandaloneAudioOutputButton {
                standaloneAudioOutputButton
            }
            if visibility.showsFloatingFullScreenEntry {
                floatingFullScreenButton
            }
            if visibility.showsFloatingClose {
                closeNowPlayingButton
            }
        }
    }

    private func floatingControls(
        visibility: MacNowPlayingControlsPolicy.Visibility,
        columns: MacNowPlayingControlsPolicy.ColumnLayout
    ) -> some View {
        HStack(spacing: 8) {
            if columns.isSingleColumn, player.currentSong != nil {
                singleColumnPaneToggle
            }

            if player.currentSong != nil {
                Button { toggleLikedCurrent() } label: {
                    circleIcon(LikeSymbolStyle.current.symbol(isLiked: isCurrentLiked),
                               tint: isCurrentLiked ? theme.onAccent : nil,
                               fill: isCurrentLiked ? theme.accentColor : nil)
                        .contentTransition(.symbolEffect(.replace))
                        .opacity(libraryActions.isBusy ? 0 : 1)
                        .overlay {
                            if libraryActions.isBusy { ProgressView().controlSize(.small) }
                        }
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text(isCurrentLiked ? "a11y_unlike" : "a11y_like"))
                .accessibilityLabel(Text(isCurrentLiked ? "a11y_unlike" : "a11y_like"))
                .disabled(player.currentSong == nil || libraryActions.isBusy)
            }

            if player.canPlayMusicVideo, player.currentSong?.isStandaloneMusicVideo != true,
               !PodcastPlaybackSong.isVideoEpisode(player.currentSong) {
                Button { player.toggleMusicVideoMode() } label: {
                    circleIcon(player.isMusicVideoModeEnabled ? "play.rectangle.fill" : "play.rectangle",
                               tint: player.isMusicVideoModeEnabled ? theme.onAccent : nil,
                               fill: player.isMusicVideoModeEnabled ? theme.accentColor.opacity(0.9) : nil)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text("MV"))
                .accessibilityLabel(Text("MV"))
                .disabled(player.isLoading)
            }

            if player.offersSpokenWordVideoToggle {
                let videoShown = player.isSpokenWordVideoShown
                Button { player.setShowsSpokenWordVideo(!videoShown) } label: {
                    circleIcon(videoShown ? "play.rectangle.fill" : "play.rectangle",
                               tint: videoShown ? theme.onAccent : nil,
                               fill: videoShown ? theme.accentColor.opacity(0.9) : nil)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text(videoShown ? "spoken_word_video_hide" : "spoken_word_video_show"))
                .accessibilityLabel(Text(videoShown ? "spoken_word_video_hide" : "spoken_word_video_show"))
                .disabled(player.isLoading)
            }

            SongCommentsEntryGate(isEligible: !isSpokenWord && !player.isLiveRadio && player.currentSong != nil) {
                Button {
                    commentsSong = player.currentSong
                } label: {
                    circleIcon("bubble.left.and.text.bubble.right")
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text("comments_view_action"))
                .accessibilityLabel(Text("comments_view_action"))
            }

            if visibility.showsFloatingSearch {
                Button {
                    if !(isWindowFullScreen || hostIsFullScreen) {
                        onClose()
                    }
                    NotificationCenter.default.post(name: .primuseFocusSearch, object: nil)
                } label: {
                    circleIcon("magnifyingglass")
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text("search_library_action"))
                .accessibilityLabel(Text("search_library_action"))
                .accessibilityIdentifier("nowPlaying.floatingSearch")
            }

            // 一栏只摆着封面时歌词不在屏上,字号键先收起来(「更多」里照样能调),给切换键腾地方。
            if columns.showsSidePane(sidePaneSelected: showsSidePaneInSingleColumn) {
                Button {
                    lyricsFontScale = max(Self.lyricsMinScale, lyricsFontScale - 0.15)
                } label: {
                    Text(verbatim: "A-")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(playerPrimaryColor.opacity(0.88))
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text("lyrics_font_smaller"))
                .accessibilityLabel(Text("lyrics_font_smaller"))
                .disabled(lyrics.isEmpty)
                .opacity(lyrics.isEmpty ? 0.38 : 1)

                Button {
                    lyricsFontScale = min(Self.lyricsMaxScale, lyricsFontScale + 0.15)
                } label: {
                    Text(verbatim: "A+")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(playerPrimaryColor.opacity(0.88))
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text("lyrics_font_larger"))
                .accessibilityLabel(Text("lyrics_font_larger"))
                .disabled(lyrics.isEmpty)
                .opacity(lyrics.isEmpty ? 0.38 : 1)
            }

            if visibility.showsFloatingQueue {
                Button(action: onToggleQueue) {
                    circleIcon(isQueueShown ? "list.bullet.indent" : "list.bullet",
                               tint: isQueueShown ? theme.onAccent : nil,
                               fill: isQueueShown ? theme.accentColor.opacity(0.9) : nil)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text("queue_title"))
                .accessibilityLabel(Text("queue_title"))
                .accessibilityIdentifier("nowPlaying.floatingQueue")
            }

            if visibility.showsFloatingCast {
                Button { showsCastPicker.toggle() } label: {
                    circleIcon("tv.and.hifispeaker.fill",
                               tint: theme.onAccent,
                               fill: theme.accentColor.opacity(0.9))
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text("cast_picker_title"))
                .accessibilityLabel(Text("cast_picker_title"))
                .accessibilityIdentifier("nowPlaying.floatingCast")
                .popover(isPresented: $showsCastPicker, arrowEdge: .bottom) {
                    CastDevicePickerSheet()
                        .focusEffectDisabled()
                }
            }

            if visibility.showsStandaloneAudioOutputButton {
                standaloneAudioOutputButton
            }

            if visibility.showsFloatingFullScreenEntry {
                floatingFullScreenButton
            }

            PlayerMoreMenu {
                circleIcon("ellipsis")
            }
            .frame(width: 36, height: 36)
            .fixedSize()
            .pmGlassControl(Circle())
            .help(Text("more"))

            if visibility.showsFloatingClose {
                closeNowPlayingButton
            }
        }
    }

    /// 一栏时在封面和右栏(歌词、有声内容目录、环境音面板)之间切换。右栏这一屏亮着,和待播键一样。
    private var singleColumnPaneToggle: some View {
        let showsSidePane = showsSidePaneInSingleColumn
        let label = singleColumnSidePaneLabel
        return Button {
            pmWithAnimation(.panel) { showsSidePaneInSingleColumn.toggle() }
        } label: {
            circleIcon(label.symbol,
                       tint: showsSidePane ? theme.onAccent : nil,
                       fill: showsSidePane ? theme.accentColor.opacity(0.9) : nil)
        }
        .buttonStyle(.plain)
        .pmGlassControl(Circle())
        .help(Text(label.title))
        .accessibilityLabel(Text(label.title))
        .accessibilityAddTraits(showsSidePane ? .isSelected : [])
        .accessibilityIdentifier("nowPlaying.singleColumnPaneToggle")
    }

    private var singleColumnSidePaneLabel: (symbol: String, title: LocalizedStringKey) {
        if isSpokenWord { return ("list.bullet.rectangle", "spoken_word_contents_title") }
        if player.currentItemIsAmbient { return (ListeningSpace.ambient.systemImage, "listening_space_ambient") }
        return ("quote.bubble", "lyrics_title")
    }

    private var closeNowPlayingButton: some View {
        Button(action: onClose) {
            circleIcon("chevron.down")
        }
        .buttonStyle(.plain)
        .pmGlassControl(Circle())
        .help(Text("close"))
        .accessibilityLabel(Text("close"))
        .accessibilityIdentifier("nowPlaying.floatingClose")
        .keyboardShortcut(showsNativeFullscreenEffectPicker ? nil : .cancelAction)
    }

    private var standaloneAudioOutputButton: some View {
        Button { showsAudioOutputPicker.toggle() } label: {
            PMVolumeSymbol()
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(playerPrimaryColor.opacity(0.85))
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .pmGlassControl(Circle())
        .help(Text("audio_output"))
        .accessibilityLabel(Text("audio_output"))
        .accessibilityIdentifier("nowPlaying.floatingAudioOutput")
        .popover(isPresented: $showsAudioOutputPicker, arrowEdge: .bottom) {
            AudioOutputPickerView()
        }
    }

    private var floatingFullScreenButton: some View {
        let entry = MacFullScreenPlayerPolicy.entryControlAction(
            hasCurrentSong: player.currentSong != nil,
            isLiveRadio: player.isLiveRadio,
            isSpokenWord: isSpokenWord,
            isPlayingMusicVideo: player.isMusicVideoPlaybackActive
        )
        return Button {
            switch entry {
            case .presentEffectPicker:
                pmWithAnimation(.panel) {
                    showsNativeFullscreenEffectPicker.toggle()
                }
            case .enterDirectly:
                enterFullScreenFromWindowControls(with: nil)
            }
        } label: {
            circleIcon("viewfinder.rectangular",
                       tint: showsNativeFullscreenEffectPicker ? theme.onAccent : nil,
                       fill: showsNativeFullscreenEffectPicker ? theme.accentColor.opacity(0.9) : nil)
        }
        .buttonStyle(.plain)
        .pmGlassControl(Circle())
        .help(Text("full_screen_player"))
        .accessibilityLabel(Text("full_screen_player"))
        .accessibilityIdentifier("nowPlaying.floatingFullScreen")
    }

    private var nowPlayingVolumePill: some View {
        HStack(spacing: 8) {
            Button { showsAudioOutputPicker.toggle() } label: {
                PMVolumeSymbol()
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(playerPrimaryColor.opacity(0.82))
                    .frame(width: 20, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("audio_output"))
            .accessibilityLabel(Text("audio_output"))
            .popover(isPresented: $showsAudioOutputPicker, arrowEdge: .bottom) {
                AudioOutputPickerView()
            }

            PMPlaybackVolumeSlider(tint: theme.accentColor)
                .frame(width: isWindowFullScreen ? 118 : 98)

            PMVolumePercentage()
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(playerSecondaryColor)
                .frame(width: 28, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(playerGlassFill, in: Capsule())
        .overlay {
            Capsule().strokeBorder(playerGlassBorder, lineWidth: 0.5)
        }
        .pmGlassControl(Capsule())
        .accessibilityIdentifier("nowPlaying.volumePill")
        .help(!player.isLiveRadio && player.playbackSettings.outputMode == .highFidelity
            ? Text("volume_high_fidelity_system_hint")
            : Text("volume"))
    }

    // MARK: - Top-left fullscreen pills

    private var exitFullScreenPill: some View {
        Button {
            exitFullScreen()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 12, weight: .semibold))
                Text("exit_full_screen")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(playerPrimaryColor.opacity(0.88))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(playerGlassFill, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(playerGlassBorder, lineWidth: 0.5)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(showsNativeFullscreenEffectPicker ? nil : .cancelAction)
        .pmGlassControl(Capsule())
        .help(Text("exit_full_screen"))
        .accessibilityLabel(Text("exit_full_screen"))
    }

    private var nativeFullscreenEffectButton: some View {
        Button {
            pmWithAnimation(.panel) {
                showsNativeFullscreenEffectPicker.toggle()
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "viewfinder.rectangular")
                    .font(.system(size: 12, weight: .semibold))
                Text(verbatim: fullscreenPlayerEffect.localizedTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(playerPrimaryColor.opacity(0.88))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(playerGlassFill, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(playerGlassBorder, lineWidth: 0.5)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .pmPointingHand()
        .fixedSize()
        .pmGlassControl(Capsule())
        .help(Text("fullscreen_effect_settings_title"))
        .accessibilityLabel(Text("fullscreen_effect_settings_title"))
        .accessibilityValue(Text(verbatim: fullscreenPlayerEffect.localizedTitle))
    }

    func circleIcon(
        _ symbol: String,
        tint: Color? = nil,
        fill: Color? = nil
    ) -> some View {
        ZStack {
            if let fill {
                Circle().fill(fill)
            }
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint ?? playerPrimaryColor.opacity(0.85))
        }
        .frame(width: 36, height: 36)
        .contentShape(Circle())
    }

    private func enterFullScreenFromWindowControls(with effect: FullscreenPlayerEffect?) {
        if let onEnterFullScreen {
            onEnterFullScreen(effect)
            return
        }
        if let effect {
            selectFullscreenEffect(effect)
        }
        guard let window = hostWindow else {
            PrimuseAppDelegate.shared?.toggleFullScreenPlayer()
            return
        }
        if !window.collectionBehavior.contains(.fullScreenPrimary) {
            window.collectionBehavior.insert(.fullScreenPrimary)
        }
        guard !window.styleMask.contains(.fullScreen) else { return }
        window.toggleFullScreen(nil)
    }
}

/// `.sheet(item:)` 要一个 Identifiable; 电台详情只认 id。
struct MacRadioDetailTarget: Identifiable {
    let id: String
}

/// Owns the 0.5-second progress dependency so the large now-playing layout is
/// not reevaluated for every playback tick.
struct MacNowPlayingProgressRow: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(ThemeService.self) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let width: CGFloat
    let accent: Color
    @AppStorage(PlayerAppearancePreferences.progressStyleKey)
    private var progressStyleRawValue = NowPlayingProgressStyle.standard.rawValue
    @AppStorage(PlayerAppearancePreferences.progressGlowKey)
    private var progressGlows = PlayerAppearancePreferences.progressGlowByDefault
    @AppStorage(PlayerAppearancePreferences.progressMotionKey)
    private var progressMotionRawValue = NowPlayingProgressMotion.none.rawValue
    @AppStorage(PlayerAppearancePreferences.progressArtworkColorsKey)
    private var progressUsesArtworkColors = PlayerAppearancePreferences.progressArtworkColorsByDefault
    @State private var preview: TimeInterval?

    var body: some View {
        HStack(spacing: 8) {
            Text((preview ?? player.currentTime).formattedDuration)
                .frame(width: 38, alignment: .trailing)
            ProgressSlider(
                value: player.currentTime,
                total: player.duration,
                interactionID: player.currentSong?.id,
                fillTint: accent,
                fillGradient: progressUsesArtworkColors
                    ? theme.progressArtworkGradient.colors(isLight: colorScheme == .light)
                    : [],
                trackStyle: .forProgressStyle(
                    PlayerAppearancePreferences.progressStyle(rawValue: progressStyleRawValue),
                    glows: progressGlows,
                    motion: PlayerAppearancePreferences.progressMotion(rawValue: progressMotionRawValue)
                ),
                isPlaying: player.isPlaying,
                onPreview: { preview = $0 },
                onSeek: { player.seek(to: $0) }
            )
            Text(player.duration.formattedDuration)
                .frame(width: 38, alignment: .leading)
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(.primary.opacity(0.6))
        .frame(width: width)
        .accessibilityIdentifier("nowPlaying.coverProgress")
    }
}

/// 左栏封面与元数据下方的主传输控制条（系统全屏与窗口无底栏共用，按 `isFullScreen` 调整紧凑尺寸）。
struct MacNowPlayingCoverTransport: View {
    let isFullScreen: Bool
    let isSpokenWord: Bool
    let accent: Color
    let onAccent: Color
    let primary: Color
    let secondary: Color
    let glassFill: Color
    let glassBorder: Color

    @Environment(AudioPlayerService.self) private var player

    private var shuffleKey: ShuffleKeyState {
        ShuffleKeyState(shuffleEnabled: player.shuffleEnabled, queueCount: player.queueCount)
    }

    private var primaryButtonDiameter: CGFloat { isFullScreen ? 52 : 44 }
    private var primaryIconSize: CGFloat { isFullScreen ? 20 : 17 }
    private var stepButtonDiameter: CGFloat { isFullScreen ? 40 : 36 }
    private var stepIconSize: CGFloat { isFullScreen ? 16 : 14 }
    private var modeButtonDiameter: CGFloat { isFullScreen ? 34 : 32 }
    private var modeIconSize: CGFloat { isFullScreen ? 14 : 13 }

    var body: some View {
        HStack(spacing: isFullScreen ? 16 : 14) {
            if isSpokenWord {
                modeActionButton(
                    symbol: "backward.end.fill",
                    label: SpokenWordPlayerText.partButtonLabelKey(player, forward: false)
                ) {
                    player.goToPreviousSpokenWordPart()
                }
            } else {
                toggleButton(
                    symbol: shuffleKey.symbolName,
                    active: shuffleKey.isActive,
                    label: "shuffle"
                ) {
                    player.shuffleEnabled.toggle()
                }
                .pmPlaybackModeSymbolEffect(shuffleEnabled: player.shuffleEnabled, repeatMode: 0)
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
            }

            if isSpokenWord {
                iconButton(symbol: player.spokenWordSkipBackwardSymbol, label: "a11y_skip_backward") {
                    player.skipSpokenWordBackward()
                }
            } else {
                iconButton(symbol: "backward.fill", label: "a11y_previous_track") {
                    Task { await player.previous() }
                }
                .disabled(player.currentSong == nil)
            }

            Button {
                guard !player.isLoading else { return }
                player.togglePlayPause()
            } label: {
                let symbol = player.isPlaying || player.isLoading ? "pause.fill" : "play.fill"
                ZStack {
                    Image(systemName: symbol)
                        .font(.system(size: primaryIconSize, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                        .offset(x: symbol == "play.fill" ? 1 : 0)
                        .opacity(player.showsLoadingIndicator ? 0 : 1)
                    if player.showsLoadingIndicator {
                        ProgressView()
                            .controlSize(.small)
                            .tint(onAccent)
                    }
                }
                .foregroundStyle(onAccent)
                .frame(width: primaryButtonDiameter, height: primaryButtonDiameter)
                .background(accent, in: Circle())
                .shadow(color: accent.opacity(0.32), radius: isFullScreen ? 10 : 8, y: isFullScreen ? 4 : 3)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .disabled(player.currentSong == nil || player.showsLoadingIndicator)
            .help(Text(player.isPlaying || player.isLoading ? "a11y_pause" : "a11y_play"))
            .accessibilityLabel(Text(player.isPlaying || player.isLoading ? "a11y_pause" : "a11y_play"))
            .accessibilityIdentifier("nowPlaying.fullScreenPlayPause")

            if isSpokenWord {
                iconButton(symbol: player.spokenWordSkipForwardSymbol, label: "a11y_skip_forward") {
                    player.skipSpokenWordForward()
                }
            } else {
                iconButton(symbol: "forward.fill", label: "a11y_next_track") {
                    Task { await player.next() }
                }
                .disabled(player.currentSong == nil)
            }

            if isSpokenWord {
                modeActionButton(
                    symbol: "forward.end.fill",
                    label: SpokenWordPlayerText.partButtonLabelKey(player, forward: true)
                ) {
                    player.goToNextSpokenWordPart()
                }
                .disabled(!player.canGoToNextSpokenWordPart)
            } else {
                toggleButton(
                    symbol: player.repeatMode == .one ? "repeat.1" : "repeat",
                    active: player.repeatMode != .off,
                    label: "repeat"
                ) {
                    switch player.repeatMode {
                    case .off: player.repeatMode = .all
                    case .all: player.repeatMode = .one
                    case .one: player.repeatMode = .off
                    }
                }
                .pmPlaybackModeSymbolEffect(shuffleEnabled: false, repeatMode: player.repeatMode)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func iconButton(
        symbol: String,
        label: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: stepIconSize, weight: .semibold))
                .foregroundStyle(primary.opacity(0.9))
                .frame(width: stepButtonDiameter, height: stepButtonDiameter)
                .background(glassFill, in: Circle())
                .overlay { Circle().strokeBorder(glassBorder, lineWidth: 0.5) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .pmPointingHand()
        .help(Text(label))
        .accessibilityLabel(Text(label))
    }

    private func modeActionButton(
        symbol: String,
        label: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: modeIconSize, weight: .semibold))
                .foregroundStyle(secondary)
                .frame(width: modeButtonDiameter, height: modeButtonDiameter)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .pmPointingHand()
        .help(Text(label))
        .accessibilityLabel(Text(label))
    }

    private func toggleButton(
        symbol: String,
        active: Bool,
        label: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: modeIconSize, weight: .medium))
                .foregroundStyle(active ? accent : secondary)
                .frame(width: modeButtonDiameter, height: modeButtonDiameter)
                .background(active ? accent.opacity(0.16) : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .pmPointingHand()
        .help(Text(label))
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(active ? "a11y_value_on" : "a11y_value_off"))
    }
}
#endif
