#if os(macOS)
import SwiftUI
import PrimuseKit

/// 迷你播放器内容。竖排:工具条 / 进度 / 传输键 / 滚动歌词。整体材质用
/// regularMaterial + 封面虚化做 ambient 背景,跟 NowPlaying 风格统一。
/// iOS 端同名 MiniPlayerView 是底栏 mini 卡片,跟这个全窗口 mini 播放
/// 器作用不同,所以这里命名为 `MacMiniPlayerView`。
struct MacMiniPlayerView: View {
    var onClose: () -> Void = {}
    /// 由 controller 注入,bottomMode 切换时回调,用来 resize NSWindow
    /// 高度——展开歌词/队列就拉长窗口,折叠回去就缩成一小块。
    var onBottomModeChange: ((BottomMode) -> Void)? = nil

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(ThemeService.self) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var inheritedLayoutDirection
    @Environment(\.lyricsTypeface) private var lyricsTypeface
    private var lyricsColors = PlayerLyricsColors()
    @AppStorage(PlayerAppearancePreferences.showsVolumeBarKey)
    private var showsPlayerVolumeBar = PlayerAppearancePreferences.showsVolumeBarByDefault
    @AppStorage(PlayerAppearancePreferences.tapLyricsToSeekKey)
    private var tapLyricsToSeek = PlayerAppearancePreferences.tapLyricsToSeekByDefault
    @State private var lyricsDocument = PlayerLyricsDocument([])
    private var lyrics: [LyricLine] { lyricsDocument.lines }
    @State private var currentIndex: Int = -1
    /// 对唱两人时间重叠时同时在唱的几行(`currentIndex` 是其中最早开口的那一行);只有一行在唱时为 nil。
    @State private var concurrentLyricRows: LyricActiveRows?
    @State private var lyricsLoadRevision: UInt = 0
    /// 最近一次真正跑完的歌词加载对应的世代。跟当前世代不一致就说明还在加载。
    @State private var settledLyricsIdentity: LyricsLoadTaskIdentity?
    @State private var pendingLyricsOverride: PendingLyricsOverride?
    @State private var lastManualLyricsScroll = Date.distantPast
    /// 触控板、滚轮正在滚歌词(`onScrollPhaseChange` 报的阶段)。只在事件里读写, body 不读。
    @State private var isScrollingLyricsByHand = false
    @State private var lyricsAutoFollowTask: Task<Void, Never>?
    @State private var airPlayShown = false
    @State private var preferences = MacUIPreferences.shared

    private var lyricsWritingDirection: LyricWritingDirection {
        LyricWritingDirectionPolicy.resolve(in: lyrics)
    }

    private var lyricLayoutDirection: LayoutDirection {
        switch lyricsWritingDirection {
        case .natural: inheritedLayoutDirection
        case .leftToRight: .leftToRight
        case .rightToLeft: .rightToLeft
        }
    }

    /// 下半部分内容模式 —— 跟 Apple Music 一样,Lyrics / Queue 是互斥的
    /// 内容面板,工具条上的按钮高亮的就是当前激活模式。默认折叠 (.none)
    /// 时窗口只剩工具条 + 进度条 + 传输键这一小块;点击歌词/队列再让
    /// controller 把窗口拉高。
    enum BottomMode { case lyrics, queue, none }
    @State private var bottomMode: BottomMode = .none

    var body: some View {
        ZStack {
            ambientBackdrop
            VStack(spacing: 0) {
                miniTopBar

                VStack(spacing: bottomMode == .none ? 8 : 12) {
                    coverArea
                    metaArea
                    scrubber
                    if !player.isLiveRadio {
                        transport
                    }

                    // 歌词/队列 tab 只在展开态出现(底部面板的切换条)。
                    if bottomMode != .none {
                        subviewTabs
                            .padding(.top, 2)
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, 16)

                if bottomMode != .none {
                    bottomPanel
                        .padding(.horizontal, 18)
                        .padding(.top, 14)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                } else {
                    Spacer(minLength: 0)
                }
                footerToolbar
            }
            .animation(.easeInOut(duration: 0.28), value: bottomMode)
        }
        .frame(width: MiniPlayerWindowController.fixedWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .pmWindowDragRegion()
        .macPlaybackErrorFeedback(topInset: 44)
        .task(id: lyricsLoadTaskIdentity) {
            let identity = lyricsLoadTaskIdentity
            if player.isLiveRadio {
                lyricsDocument = PlayerLyricsDocument([])
            } else {
                await refreshLyrics()
            }
            // 被换歌顶掉的旧任务恢复执行时不能写回旧世代。
            guard lyricsLoadTaskIdentity == identity else { return }
            settledLyricsIdentity = identity
        }
        .background {
            MacMiniPlayerTimeObserver { updateIndex(time: $0) }
        }
        .onChange(of: bottomMode) { _, new in onBottomModeChange?(new) }
        .onChange(of: player.isLiveRadio, initial: true) { _, isLive in
            if isLive, bottomMode != .none { bottomMode = .none }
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
    }

    /// 固定的 36pt 顶部 bar — 流量灯 (close/min/zoom) 左, 中间空白可拖拽,
    /// 右侧两个按钮: 折叠/展开箭头 + 直接关窗 X (双保险, 防 NSPanel 上传统流量
    /// 灯失效用户没法关窗)。底部 0.5pt divider 让 bar 跟下方内容分开, 视觉
    /// 一定能找到。
    private var miniTopBar: some View {
        HStack(spacing: 8) {
            Spacer()

            // 折叠 / 展开
            if !player.isLiveRadio {
                Button {
                    bottomMode = bottomMode == .none ? .lyrics : .none
                } label: {
                    topBarIcon(bottomMode == .none ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.plain)
                .pmPointingHand()
                .help(Text(bottomMode == .none ? "mini_player_expand" : "mini_player_collapse"))
                .accessibilityLabel(Text(bottomMode == .none ? "mini_player_expand" : "mini_player_collapse"))
                .accessibilityIdentifier("miniPlayer.toggleExpand")
            }

            // 关闭(收起窗口)—— 右上角关闭键,替代之前的红绿灯。
            Button { onClose() } label: {
                topBarIcon("xmark")
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .help(Text("close"))
            .accessibilityLabel(Text("close"))
            .accessibilityIdentifier("miniPlayer.close")
        }
        .padding(.trailing, 12)
        .frame(height: bottomMode == .none ? 32 : 40)
        .pmWindowDragRegion()
        // 不放背景色带 + 分隔线:控件直接浮在 ambient 渐变上,顶部不再有断层色带。
    }

    private func topBarIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(PMColor.text.opacity(0.85))
            .frame(width: 26, height: 26)
            .background(PMColor.text.opacity(0.10), in: .circle)
    }

    // MARK: - Backdrop

    private var ambientBackdrop: some View {
        // 不用共享的 `AmbientBackdrop`：它的 drawingGroup 会干扰 mini hosting。
        // 这里用跟随外观的实色底 + 封面色微光，浅色与深色均保持完整对比度。
        PMColor.bgDeep
            .overlay(
                LinearGradient(
                    colors: [
                        theme.accentColor.opacity(
                            (colorScheme == .dark ? 0.28 : 0.18) * preferences.ambientStrength
                        ),
                        .clear,
                        theme.darkAccent.opacity(
                            (colorScheme == .dark ? 0.22 : 0.12) * preferences.ambientStrength
                        ),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
    }

    /// 折叠态居中显示的 96pt 封面 — 跟设计稿 NP-Mini 一致。
    private var coverArea: some View {
        let coverSize: CGFloat = bottomMode == .none ? 76 : 96
        let cornerRadius: CGFloat = bottomMode == .none ? 8 : 10
        return Group {
            if player.isLiveRadio, let station = player.currentRadioStation {
                RadioStationArtworkView(
                    station: station,
                    size: coverSize,
                    cornerRadius: cornerRadius
                )
            } else if let song = player.currentSong {
                CachedArtworkView(
                    coverRef: song.coverArtFileName, songID: song.id,
                    size: coverSize, cornerRadius: cornerRadius,
                    sourceID: song.sourceID, filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
                .artworkCrossfade()
            } else {
                CoverArtView(data: nil, size: coverSize, cornerRadius: cornerRadius)
            }
        }
        .frame(maxWidth: .infinity)
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.32 : 0.18), radius: 12, y: 5)
        .contentShape(Rectangle())
        // 点封面切换折叠/展开 —— 跟 Apple Music 一致,也作为顶栏折叠箭头的兜底
        // 入口(保证折叠态一定能展开到歌词/队列)。
        .onTapGesture {
            if !player.isLiveRadio {
                bottomMode = bottomMode == .none ? .lyrics : .none
            }
        }
        .pointerStyle(player.isLiveRadio ? nil : .link)
    }

    /// 标题/艺术家 — 居中显示, 紧贴 cover 下方。
    private var metaArea: some View {
        // 有声内容:书名在上,正在听的这一章在下。
        let isSpokenWord = player.currentItemIsSpokenWord && !player.isLiveRadio
        return VStack(spacing: 2) {
            Text(isSpokenWord
                ? SpokenWordPlayerText.bookTitle(player)
                : (player.currentRadioStation?.name ?? player.currentSong?.title ?? "—"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PMColor.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(
                isSpokenWord
                    ? (SpokenWordPlayerText.partTitle(player) ?? SpokenWordPlayerText.author(player) ?? "")
                    : (player.radioMetadataTitle
                        ?? player.currentSong.flatMap { library.artistDisplayName(for: $0) }
                        ?? "")
            )
                .font(.system(size: 11))
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity)
        .contentTransition(.opacity)
        .pmAnimation(.trackChange, value: player.currentSong?.id)
    }

    // MARK: - Top toolbar

    private var subviewTabs: some View {
        HStack(spacing: 16) {
            miniTab("lyrics_word", mode: .lyrics)
            miniTab("queue_title", mode: .queue)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func miniTab(_ title: LocalizedStringKey, mode: BottomMode) -> some View {
        let active = bottomMode == mode
        return Button {
            bottomMode = mode
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? PMColor.text : PMColor.textFaint)
                .padding(.vertical, 4)
                .overlay(alignment: .bottom) {
                    Capsule()
                        .fill(active ? PMColor.text : Color.clear)
                        .frame(height: 2)
                }
        }
        .buttonStyle(.plain)
        .pmPointingHand()
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder
    private var footerToolbar: some View {
        if player.isLiveRadio {
            radioFooterToolbar
        } else {
            trackFooterToolbar
        }
    }

    private var radioFooterToolbar: some View {
        HStack(spacing: 8) {
            Button { airPlayShown.toggle() } label: {
                miniIcon("airplayaudio", tint: airPlayShown ? theme.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .pmGlassControl(Circle())
            .popover(isPresented: $airPlayShown, arrowEdge: .top) {
                AudioOutputPickerView()
            }
            .help(Text("audio_output"))
            .accessibilityLabel(Text("audio_output"))
            .accessibilityAddTraits(airPlayShown ? .isSelected : [])

            Button { Task { await player.previous() } } label: {
                miniIcon("backward.fill")
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .disabled(!player.canSwitchRadioStation)
            .help(Text("radio_previous_station"))
            .accessibilityLabel(Text("radio_previous_station"))

            Button { player.togglePlayPause() } label: {
                miniIcon(
                    (player.isPlaying || player.isLoading) ? "stop.fill" : "play.fill",
                    tint: theme.onAccent
                )
                .background(theme.accentColor, in: Circle())
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .help(Text((player.isPlaying || player.isLoading) ? "radio_stop" : "a11y_play"))
            .accessibilityLabel(Text((player.isPlaying || player.isLoading) ? "radio_stop" : "a11y_play"))

            Button { Task { await player.next() } } label: {
                miniIcon("forward.fill")
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .disabled(!player.canSwitchRadioStation)
            .help(Text("radio_next_station"))
            .accessibilityLabel(Text("radio_next_station"))

            if showsPlayerVolumeBar {
                Spacer(minLength: 6)

                PMVolumeSymbol()
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(PMColor.textMuted)
                    .frame(width: 14)
                    .accessibilityHidden(true)

                PMPlaybackVolumeSlider(tint: theme.accentColor)
                .frame(width: 92)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay(alignment: .top) {
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
        }
    }

    private var trackFooterToolbar: some View {
        HStack(spacing: 6) {
            // Lyrics 切换 —— 高亮 = 当前下半部分显示歌词。再点切到 .none
            // 隐藏面板,留给封面更多空间。
            Button {
                bottomMode = (bottomMode == .lyrics) ? .none : .lyrics
            } label: {
                miniIcon(bottomMode == .lyrics ? "text.bubble.fill" : "text.bubble",
                         tint: bottomMode == .lyrics ? theme.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .pmGlassControl(Circle())
            .help(Text("lyrics_word"))
            .accessibilityLabel(Text("lyrics_word"))
            .accessibilityAddTraits(bottomMode == .lyrics ? .isSelected : [])

            // Queue —— 切到下半部分显示当前队列。
            Button {
                bottomMode = (bottomMode == .queue) ? .none : .queue
            } label: {
                miniIcon(bottomMode == .queue ? "list.bullet.indent" : "list.bullet",
                         tint: bottomMode == .queue ? theme.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .pmGlassControl(Circle())
            .help(Text("queue_title"))
            .accessibilityLabel(Text("queue_title"))
            .accessibilityAddTraits(bottomMode == .queue ? .isSelected : [])

            Button { airPlayShown.toggle() } label: {
                miniIcon("airplayaudio", tint: airPlayShown ? theme.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .pmGlassControl(Circle())
            .popover(isPresented: $airPlayShown, arrowEdge: .top) {
                AudioOutputPickerView()
            }
            .help(Text("audio_output"))
            .accessibilityLabel(Text("audio_output"))
            .accessibilityAddTraits(airPlayShown ? .isSelected : [])

            if showsPlayerVolumeBar {
                Spacer(minLength: 8)

                PMVolumeSymbol()
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(PMColor.textMuted)
                    .frame(width: 14)
                    .accessibilityHidden(true)

                PMPlaybackVolumeSlider(tint: theme.accentColor)
                .frame(width: 64)
            }

            PlayerMoreMenu {
                miniIcon("ellipsis", tint: .secondary)
            }
            .frame(width: 28, height: 28)
            .fixedSize()
            .pmGlassControl(Circle())
            .pmPointingHand()
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 12)
        .padding(.vertical, bottomMode == .none ? 8 : 10)
        .overlay(alignment: .top) {
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
        }
    }

    private func miniIcon(_ symbol: String, tint: Color = .secondary) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 28, height: 28)
            .contentShape(Circle())
            .contentTransition(.symbolEffect(.replace))
    }

    // MARK: - Scrubber

    private var scrubber: some View {
        MacMiniPlayerProgress(tint: theme.accentColor)
    }

    // MARK: - Transport

    private var transport: some View {
        let isCompact = bottomMode == .none
        let playSize: CGFloat = isCompact ? 38 : 46
        let playIconSize: CGFloat = isCompact ? 15 : 18
        return HStack(spacing: isCompact ? 14 : 18) {
            if !player.currentItemIsSpokenWord {
                Button { player.shuffleEnabled.toggle() } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(player.shuffleEnabled ? theme.accentColor : PMColor.textMuted)
                        .frame(width: 30, height: 30)
                        .playbackToggleHighlight(
                            isActive: player.shuffleEnabled,
                            tint: theme.accentColor,
                            diameter: 30,
                            inactiveFill: PMColor.text.opacity(0.06)
                        )
                }
                .buttonStyle(.plain)
                .pmPointingHand()
                .help(Text("shuffle"))
                .accessibilityLabel(Text("shuffle"))
                .accessibilityValue(Text(player.shuffleEnabled ? "a11y_value_on" : "a11y_value_off"))
            }

            Button {
                if player.currentItemIsSpokenWord {
                    player.skipSpokenWordBackward()
                } else {
                    Task { await player.previous() }
                }
            } label: {
                Image(systemName: player.currentItemIsSpokenWord
                    ? player.spokenWordSkipBackwardSymbol
                    : "backward.end.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(PMColor.text)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .help(Text(player.currentItemIsSpokenWord ? "a11y_skip_backward" : "previous_song"))
            .accessibilityLabel(Text(player.currentItemIsSpokenWord ? "a11y_skip_backward" : "previous_song"))
            .accessibilityIdentifier("miniPlayer.previous")

            // 播放/暂停 —— 实心强调色圆,设计稿里最醒目的粉色圆。
            Button {
                guard !player.isLoading else { return }
                player.togglePlayPause()
            } label: {
                ZStack {
                    Circle().fill(theme.accentColor).frame(width: playSize, height: playSize)
                    // 加载/缓冲时显示转圈, 跟主界面底栏播放键一致, 免得用户以为卡住了。
                    if player.showsLoadingIndicator {
                        ProgressView()
                            .controlSize(.small)
                            .tint(theme.onAccent)
                    } else {
                        Image(systemName: player.isPlaying || player.isLoading ? "pause.fill" : "play.fill")
                            .font(.system(size: playIconSize, weight: .bold))
                            .foregroundStyle(theme.onAccent)
                            .contentTransition(.symbolEffect(.replace))
                            .offset(x: player.isPlaying || player.isLoading ? 0 : 1)
                    }
                }
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .disabled(player.showsLoadingIndicator)
            .help(Text(player.isPlaying || player.isLoading ? "a11y_pause" : "a11y_play"))
            .accessibilityLabel(Text(player.isPlaying || player.isLoading ? "a11y_pause" : "a11y_play"))
            .accessibilityIdentifier("miniPlayer.playPause")

            Button {
                if player.currentItemIsSpokenWord {
                    player.skipSpokenWordForward()
                } else {
                    Task { await player.next() }
                }
            } label: {
                Image(systemName: player.currentItemIsSpokenWord
                    ? player.spokenWordSkipForwardSymbol
                    : "forward.end.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(PMColor.text)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .help(Text(player.currentItemIsSpokenWord ? "a11y_skip_forward" : "next_song"))
            .accessibilityLabel(Text(player.currentItemIsSpokenWord ? "a11y_skip_forward" : "next_song"))
            .accessibilityIdentifier("miniPlayer.next")

            if player.currentItemIsAudiobook {
                let isRepeating = player.isRepeatingCurrentSpokenWordChapter
                Button { player.toggleSpokenWordChapterRepeat() } label: {
                    Image(systemName: "repeat.1")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isRepeating ? theme.accentColor : PMColor.textMuted)
                        .frame(width: 30, height: 30)
                        .playbackToggleHighlight(
                            isActive: isRepeating,
                            tint: theme.accentColor,
                            diameter: 30,
                            inactiveFill: PMColor.text.opacity(0.06)
                        )
                }
                .buttonStyle(.plain)
                .pmPointingHand()
                .help(Text(isRepeating ? "spoken_word_repeat_chapter_stop" : "spoken_word_repeat_chapter"))
                .accessibilityLabel(Text(isRepeating ? "spoken_word_repeat_chapter_stop" : "spoken_word_repeat_chapter"))
                .accessibilityValue(Text(isRepeating ? "a11y_value_on" : "a11y_value_off"))
            } else {
                Button { cycleRepeat() } label: {
                    Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(player.repeatMode != .off ? theme.accentColor : PMColor.textMuted)
                        .frame(width: 30, height: 30)
                        .playbackToggleHighlight(
                            isActive: player.repeatMode != .off,
                            tint: theme.accentColor,
                            diameter: 30,
                            inactiveFill: PMColor.text.opacity(0.06)
                        )
                }
                .buttonStyle(.plain)
                .pmPointingHand()
                .help(Text("repeat"))
                .accessibilityLabel(Text("repeat"))
                .accessibilityValue(Text(player.repeatMode != .off ? "a11y_value_on" : "a11y_value_off"))
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func cycleRepeat() {
        switch player.repeatMode {
        case .off: player.repeatMode = .all
        case .all: player.repeatMode = .one
        case .one: player.repeatMode = .off
        }
    }

    // MARK: - Bottom panel (lyrics / queue / hidden)

    @ViewBuilder
    private var bottomPanel: some View {
        switch bottomMode {
        case .lyrics: lyricsList
        case .queue: queueList
        case .none:
            Color.clear.frame(maxHeight: 0)
        }
    }

    private var queueList: some View {
        MacMiniQueueList()
    }

    // MARK: - Lyrics list

    private var lyricsList: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .center, spacing: 14) {
                    if lyrics.isEmpty {
                        if player.currentSong == nil || isLoadingLyrics {
                            Color.clear.frame(height: 1)
                        } else {
                            Text("no_lyrics")
                                .font(.callout).foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 20)
                                // 父容器是 LazyVStack, 成对分支不做交叉淡入。
                                .pmAppearFade(.contentAppear)
                        }
                    } else {
                        Spacer().frame(height: 30)
                        let indexedLines = lyrics.indices.lazy.map { @Sendable [lyrics] i in (i, lyrics[i]) } // 不带主线程隔离:SwiftUI 会在别的线程取 ForEach 的元素
                        ForEach(indexedLines, id: \.1.id) { i, line in
                            let active = i == currentIndex || concurrentLyricRows?.contains(i) == true
                            miniLyricLine(line: line, index: i, isActive: active)
                                .id(line.id)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .contentShape(Rectangle())
                                .if(canSeekToLyricLine(line)) { view in
                                    view
                                        .onTapGesture { seekToLyricLine(line) }
                                        .pmPointingHand()
                                        .accessibilityAddTraits(.isButton)
                                        .accessibilityHint(Text("player_tap_lyrics_to_seek_description"))
                                }
                                .animation(.easeInOut(duration: 0.25), value: concurrentLyricRows ?? .single(currentIndex))
                        }
                        Spacer().frame(height: 60)
                    }
                }
                .padding(.horizontal, 4)
            }
            .onChange(of: currentIndex) { _, new in
                guard !isScrollingLyricsByHand,
                      Date().timeIntervalSince(lastManualLyricsScroll) >= 3 else { return }
                scrollLyrics(to: new, proxy: proxy, animated: true)
            }
            .onScrollPhaseChange { _, newPhase in
                switch newPhase {
                case .interacting, .decelerating:
                    lyricsAutoFollowTask?.cancel()
                    isScrollingLyricsByHand = true
                    lastManualLyricsScroll = Date()
                case .idle:
                    // 阶段只在切换时报一次: 手还在滚的这段时间不管多长都不抢回去, 停下来那一刻起再等 3 秒才自动跟。
                    guard isScrollingLyricsByHand else { break }
                    isScrollingLyricsByHand = false
                    lastManualLyricsScroll = Date()
                    scheduleLyricsAutoFollow(proxy: proxy)
                default:
                    break
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { _ in
                        lyricsAutoFollowTask?.cancel()
                        lastManualLyricsScroll = Date()
                    }
                    .onEnded { _ in
                        lastManualLyricsScroll = Date()
                        scheduleLyricsAutoFollow(proxy: proxy)
                    }
            )
            .task(id: lyricsScrollIdentity) {
                let targetIndex = updateIndex(time: player.currentTime)
                await Task.yield()
                guard !Task.isCancelled, let targetIndex else { return }
                scrollLyrics(to: targetIndex, proxy: proxy, animated: false)
            }
            .onDisappear {
                lyricsAutoFollowTask?.cancel()
                isScrollingLyricsByHand = false
            }
            .pmForceHideScrollers()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var lyricsScrollIdentity: String {
        "\(player.currentSong?.id ?? "")|\(lyricsLoadRevision)|\(lyrics.first?.id ?? "")|\(lyrics.count)"
    }

    private struct LyricsLoadTaskIdentity: Hashable {
        let songID: String?
        let revision: UInt
    }

    private struct PendingLyricsOverride {
        let songID: String
        let lyrics: [LyricLine]
    }

    private var lyricsLoadTaskIdentity: LyricsLoadTaskIdentity {
        LyricsLoadTaskIdentity(
            songID: player.currentSong?.id,
            revision: lyricsLoadRevision &+ LyricsTrackSelectionStore.shared.displayRevision()
        )
    }

    /// 歌词还在加载。换歌时 `reloadLyrics` 先清空歌词, 这段空窗期不露空态。
    private var isLoadingLyrics: Bool {
        settledLyricsIdentity != lyricsLoadTaskIdentity
    }

    private func scheduleLyricsAutoFollow(proxy: ScrollViewProxy) {
        lyricsAutoFollowTask?.cancel()
        lyricsAutoFollowTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, !isScrollingLyricsByHand,
                  Date().timeIntervalSince(lastManualLyricsScroll) >= 3 else { return }
            scrollLyrics(to: currentIndex, proxy: proxy, animated: true)
        }
    }

    private func scrollLyrics(to index: Int, proxy: ScrollViewProxy, animated: Bool) {
        guard lyrics.indices.contains(index) else { return }
        let update = { proxy.scrollTo(lyrics[index].id, anchor: .center) }
        if animated {
            withAnimation(.easeInOut(duration: 0.3), update)
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction, update)
        }
    }

    @ViewBuilder
    private func miniLyricLine(line: LyricLine, index: Int, isActive: Bool) -> some View {
        let fontSize: CGFloat = isActive ? 18 : 14
        let weight: Font.Weight = isActive ? .bold : .regular
        VStack(spacing: 3) {
            miniSingleLyricLine(
                line: line,
                index: index,
                isActive: isActive,
                fontSize: fontSize,
                weight: weight
            )
            if let backgrounds = line.background {
                ForEach(backgrounds) { background in
                    MacMiniBackgroundLyricLine(
                        background: background,
                        index: index,
                        currentIndex: currentIndex,
                        isDuet: lyricsDocument.isDuet,
                        fontSize: fontSize * 0.72,
                        weight: .medium,
                        lyricsColors: lyricsColors,
                        writingDirection: lyricsWritingDirection,
                        layoutDirection: lyricLayoutDirection
                    )
                    .opacity(0.72)
                }
            }
        }
    }

    @ViewBuilder
    private func miniSingleLyricLine(
        line: LyricLine,
        index: Int,
        isActive: Bool,
        fontSize: CGFloat,
        weight: Font.Weight
    ) -> some View {
        if shouldRenderWordTimeline(line: line, index: index, isActive: isActive) {
            MacMiniWordLyricLine(
                line: line,
                isActive: isActive,
                isDuet: lyricsDocument.isDuet,
                fontSize: fontSize,
                weight: weight,
                lyricsColors: lyricsColors,
                writingDirection: lyricsWritingDirection,
                layoutDirection: lyricLayoutDirection
            )
        } else {
            lyricsTypeface.text(line.text, size: fontSize, weight: weight)
                .foregroundStyle(lyricsColors.style(defaultColor: isActive ? .primary : .secondary, isActive: isActive, layoutDirection: lyricLayoutDirection))
                .opacity(isActive ? 1 : 0.55)
                .multilineTextAlignment(.center)
                .environment(\.layoutDirection, lyricLayoutDirection)
        }
    }

    private func shouldRenderWordTimeline(line: LyricLine, index: Int, isActive: Bool) -> Bool {
        guard line.isWordLevel else { return false }
        return isActive || (currentIndex >= 0 && abs(index - currentIndex) == 1)
    }

    private func refreshLyrics() async {
        if let pendingLyricsOverride,
           pendingLyricsOverride.songID == player.currentSong?.id {
            self.pendingLyricsOverride = nil
            lyricsDocument = PlayerLyricsDocument(pendingLyricsOverride.lyrics)
            _ = updateIndex(time: player.currentTime)
            return
        }
        pendingLyricsOverride = nil
        await reloadLyrics()
    }

    private func reloadLyrics() async {
        guard let song = player.currentSong else {
            lyricsDocument = PlayerLyricsDocument([]); currentIndex = -1; return
        }
        lyricsDocument = PlayerLyricsDocument([]); currentIndex = -1
        let loaded = await LyricsLoader.loadForDisplay(
            for: song,
            sourceManager: sourceManager,
            sourceType: sourcesStore.source(id: song.sourceID)?.type
        )
        guard !Task.isCancelled, player.currentSong?.id == song.id else { return }
        lyricsDocument = PlayerLyricsDocument(loaded)
        _ = updateIndex(time: player.currentTime)
    }

    @discardableResult
    private func updateIndex(time: TimeInterval) -> Int? {
        // 对唱两人同时在唱时停在最早开口的那一行,另一行一起亮着。
        guard let rows = LyricConcurrentVoicePolicy.activeRows(
            in: lyrics,
            at: time
        ) else {
            if currentIndex != -1 { currentIndex = -1 }
            if concurrentLyricRows != nil { concurrentLyricRows = nil }
            return nil
        }
        let concurrent = rows.isConcurrent ? rows : nil
        if concurrentLyricRows != concurrent { concurrentLyricRows = concurrent }
        if currentIndex != rows.anchor { currentIndex = rows.anchor }
        return rows.anchor
    }

    private func seekToLyricLine(_ line: LyricLine) {
        guard canSeekToLyricLine(line) else { return }
        player.seekToTappedLine(at: line.timestamp)
    }

    private func canSeekToLyricLine(_ line: LyricLine) -> Bool {
        NowPlayingInteractionPolicy.shouldSeekFromLyricTap(
            settingEnabled: tapLyricsToSeek,
            lineIsSynchronized: line.isSynchronized
        )
    }
}

/// 迷你播放器底下的队列。和队列面板一样从上往下是已播放、正在播放、接下来(见 `QueueHistoryLayout`),
/// 打开时停在正在播放,往上翻是已播放;随机时按实际要放的先后排。「播放列表保持」时不分段(见 `QueueListOrder`)。
private struct MacMiniQueueList: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(ThemeService.self) private var theme
    /// 已播放最多画几首(从最近的往前数),点「显示更早的」往上加一页。
    @State private var historyLimit = QueueHistoryLayout.pageSize

    private static let nowPlayingAnchor = "miniQueue.nowPlaying"

    var body: some View {
        let entries = player.queueEntries
        let list = player.queueList(historyLimit: historyLimit)
        let layout = list.layout
        let order = list.order
        let revealsCurrent = player.currentSong != nil && layout.revealsCurrentOnAppear
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                // 几段用普通的 VStack 叠,每段的行在各自的惰性列表里(`QueueSectionStack`):段若也是惰性的,
                // 定位到正在播放后往上翻到已播放,一行行建出来、估计的高度一路在改,整列跟着跳。
                VStack(alignment: .leading, spacing: 8) {
                    if entries.isEmpty {
                        emptyState
                    } else {
                        if layout.playedCount > 0 {
                            historySection(list.rowsBeforeCurrent, layout: layout, order: order)
                        }
                        if let current = player.currentSong {
                            // currentIndex 在切歌/换队列瞬间可能越界, 先钳到合法区间。
                            let currentEntry = entries[min(max(player.currentIndex, 0), entries.count - 1)]
                            VStack(alignment: .leading, spacing: 8) {
                                if order.showsSectionHeaders { sectionTitle("now_playing") }
                                row(currentEntry, ordinal: layout.currentOrdinal, totalCount: layout.totalCount, song: current, isPlaying: true)
                            }
                            .accessibilityElement(children: .contain)
                            .padding(.bottom, order.showsSectionHeaders ? 4 : 0)
                            .id(Self.nowPlayingAnchor)
                        }
                        upcomingSections(list.upcoming, layout: layout, order: order)
                    }
                }
                .padding(.vertical, 4)
                // 隐藏器放进 ScrollView 内容里 (而不是挂在 ScrollView 外层的
                // .background) —— 这样 enclosingScrollView 能直接拿到队列自己的
                // NSScrollView。迷你播放器这种多层嵌套下, 外层 .background 那个
                // 隐藏器是兄弟节点, 找不到, 滚动条隐不掉。
                .pmForceHideScrollers()
            }
            .scrollIndicators(.hidden)
            // 每次切到队列都停在正在播放这一段(保持时停在中间);开着时切歌不去抢正在看的位置,换排法时再定一次。
            .revealsCurrentQueueEntryOnAppear(revealsCurrent) { reveal(proxy, order: order) }
            .onChange(of: order) { _, newOrder in reveal(proxy, order: newOrder) }
        }
    }

    private func reveal(_ proxy: ScrollViewProxy, order: QueueListOrder) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(Self.nowPlayingAnchor, anchor: order.centersCurrentOnReveal ? .center : .top)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "music.note.list")
                .font(.title3)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text("queue_empty")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 30)
        .accessibilityElement(children: .combine)
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    /// 已播放:最早的在上,刚放完的紧挨正在播放。更早的收在顶上的「显示更早的」里。保持时不带标题、不压暗。
    private func historySection(_ played: [QueuePresentationEntry], layout: QueueHistoryLayout, order: QueueListOrder) -> some View {
        QueueSectionStack(spacing: 8) {
            if order.showsSectionHeaders { sectionTitle("played") }
            if layout.nextRevealCount > 0 {
                PMScrollingButton {
                    historyLimit = layout.expandedHistoryLimit
                } label: {
                    Label("queue_show_earlier \(layout.nextRevealCount)", systemImage: "chevron.up")
                        .font(.caption)
                        .foregroundStyle(theme.accentColor)
                        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                }
            }
        } rows: {
            ForEach(Array(played.enumerated()), id: \.element.id) { index, presentation in
                row(presentation.entry, ordinal: layout.historyOrdinal(visibleOffset: index), totalCount: layout.totalCount)
                    .opacity(order.dimsRowsBeforeCurrent ? 0.55 : 1)
            }
        }
        .padding(.bottom, order.showsSectionHeaders ? 4 : 0)
    }

    /// 接下来:自己排的歌在前,播完后自动续上的相似歌曲单独一段。
    @ViewBuilder
    private func upcomingSections(_ upcomingEntries: [QueuePresentationEntry], layout: QueueHistoryLayout, order: QueueListOrder) -> some View {
        let upNext = QueueContinuationPolicy.splitUpcoming(upcomingEntries) {
            player.isAutoContinuationEntry($0.entry)
        }
        // 外层是普通的 VStack,行一定要放进惰性列表,整条队列才不会一打开就全建出来。
        if !upNext.queued.isEmpty {
            QueueSectionStack(spacing: 8) {
                if order.showsSectionHeaders { sectionTitle("up_next").padding(.top, 6) }
            } rows: {
                ForEach(Array(upNext.queued.enumerated()), id: \.element.id) { index, presentation in
                    row(presentation.entry, ordinal: layout.upcomingOrdinal(offset: index), totalCount: layout.totalCount)
                }
            }
        }
        if !upNext.autoplay.isEmpty {
            QueueSectionStack(spacing: 8) {
                sectionTitle("queue_autoplay_section")
                    .padding(.top, 6)
            } rows: {
                ForEach(Array(upNext.autoplay.enumerated()), id: \.element.id) { index, presentation in
                    row(presentation.entry, ordinal: layout.upcomingOrdinal(offset: upNext.queued.count + index), totalCount: layout.totalCount)
                }
            }
        }
    }

    private func row(
        _ entry: QueueEntry,
        ordinal: Int,
        totalCount: Int,
        song overrideSong: Song? = nil,
        isPlaying: Bool = false
    ) -> some View {
        let song = overrideSong ?? entry.song
        return HStack(spacing: 9) {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: 32, cornerRadius: 6,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat
            )
            .overlay {
                if isPlaying {
                    Color.black.opacity(0.32)
                        .clipShape(.rect(cornerRadius: 6))
                    Image(systemName: "waveform")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    SongRowTrackNumber(number: ordinal, largestNumber: totalCount, respectsLibraryPreference: false)
                    Text(song.title).font(.caption).lineLimit(1)
                }
                Text(library.artistDisplayName(for: song) ?? "")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(isPlaying ? theme.accentColor.opacity(0.12) : Color.primary.opacity(0.04),
                    in: .rect(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { play(entry) }
        .pmPointingHand()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rowAccessibilityLabel(song: song, ordinal: ordinal))
        .accessibilityValue(isPlaying ? Text("now_playing") : Text(verbatim: ""))
        .accessibilityAddTraits(isPlaying ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { play(entry) }
    }

    private func rowAccessibilityLabel(song: Song, ordinal: Int) -> String {
        let artist = library.artistDisplayName(for: song) ?? ""
        if artist.isEmpty {
            return "\(ordinal), \(song.title)"
        }
        return "\(ordinal), \(song.title), \(artist)"
    }

    /// 按队列里的这一格(不是这首歌)找回它现在的位置再放:同一首歌可能排了几次,随机时还要把这一轮的
    /// 先后一起对上,所以走 `playFromQueue`,不直接改 `currentIndex`。
    private func play(_ entry: QueueEntry) {
        guard let index = player.queueEntries.firstIndex(where: { $0.id == entry.id }) else { return }
        Task { await player.playFromQueue(at: index) }
    }
}

private struct MacMiniWordLyricLine: View {
    @Environment(AudioPlayerService.self) private var player
    let line: LyricLine
    let isActive: Bool
    let isDuet: Bool
    let fontSize: CGFloat
    let weight: Font.Weight
    let lyricsColors: PlayerLyricsColors
    let writingDirection: LyricWritingDirection
    let layoutDirection: LayoutDirection

    var body: some View {
        KaraokeLineView(
            line: line,
            isDuet: isDuet,
            fontSize: fontSize,
            weight: weight,
            activeStyle: lyricsColors.style(defaultColor: .primary, isActive: isActive, opacity: isActive ? 1 : 0.72, layoutDirection: layoutDirection),
            inactiveColor: .secondary.opacity(isActive ? 0.55 : 0.42),
            writingDirection: writingDirection,
            timeAt: { date in player.interpolatedTime(at: date) },
            fixedTime: isActive && player.isPlaying ? nil : player.currentTime,
            isPlaybackActive: isActive && player.isPlaying,
            isAnimationEnabled: isActive,
            deactivationTime: line.voice == .secondary ? line.endTime : nil
        )
    }
}

private struct MacMiniBackgroundLyricLine: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.lyricsTypeface) private var lyricsTypeface
    let background: LyricLine
    let index: Int
    let currentIndex: Int
    let isDuet: Bool
    let fontSize: CGFloat
    let weight: Font.Weight
    let lyricsColors: PlayerLyricsColors
    let writingDirection: LyricWritingDirection
    let layoutDirection: LayoutDirection

    var body: some View {
        let isActive = LyricVoiceTimelinePolicy.isActive(background, at: player.currentTime)
        let shouldRenderWord = background.isWordLevel && (isActive || (currentIndex >= 0 && abs(index - currentIndex) == 1))
        if shouldRenderWord {
            MacMiniWordLyricLine(
                line: background,
                isActive: isActive,
                isDuet: isDuet,
                fontSize: fontSize,
                weight: weight,
                lyricsColors: lyricsColors,
                writingDirection: writingDirection,
                layoutDirection: layoutDirection
            )
        } else {
            lyricsTypeface.text(background.text, size: fontSize, weight: weight)
                .foregroundStyle(lyricsColors.style(defaultColor: isActive ? .primary : .secondary, isActive: isActive, layoutDirection: layoutDirection))
                .opacity(isActive ? 1 : 0.55)
                .multilineTextAlignment(.center)
                .environment(\.layoutDirection, layoutDirection)
        }
    }
}

private struct MacMiniPlayerTimeObserver: View {
    @Environment(AudioPlayerService.self) private var player
    let onTimeChange: (TimeInterval) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: player.currentTime) { _, time in onTimeChange(time) }
    }
}

private struct MacMiniPlayerProgress: View {
    @Environment(AudioPlayerService.self) private var player
    let tint: Color

    var body: some View {
        Group {
            if player.isLiveRadio {
                HStack(spacing: 7) {
                    Circle().fill(.red).frame(width: 7, height: 7)
                    Text("live_badge").fontWeight(.bold)
                    Spacer()
                    Text(formatTime(player.currentTime))
                }
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(PMColor.textMuted)
            } else {
                let canSeek = player.currentSong != nil && player.duration > 0
                VStack(spacing: 4) {
                    ScrubberLine(
                        value: player.currentTime,
                        total: max(player.duration, 0.01),
                        tint: tint,
                        onSeek: { player.seek(to: $0) }
                    )
                    .disabled(!canSeek)
                    .opacity(canSeek ? 1 : 0.45)
                    HStack {
                        Text(formatTime(player.currentTime))
                        Spacer()
                        Text(formatTime(player.duration))
                    }
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(PMColor.textFaint)
                }
            }
        }
    }

    private func formatTime(_ time: TimeInterval) -> String {
        guard time.isFinite, time >= 0 else { return "0:00" }
        let total = time.finiteInt()
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Scrubber slider only commits seek on release, otherwise AVAudioEngine
/// chokes on the per-frame seeks during a drag.
private struct ScrubberLine: View {
    @AppStorage(PlayerAppearancePreferences.progressThicknessKey)
    private var thicknessRawValue = PlayerTrackThickness.standard.rawValue
    let value: Double
    let total: Double
    var tint: Color = .secondary
    var onSeek: (Double) -> Void

    @State private var isDragging = false
    @State private var dragValue: Double = 0

    var body: some View {
        PMVolumeSlider(
            value: Binding(
                snapshot: isDragging ? dragValue : value,
                set: {
                    dragValue = $0
                    if !isDragging { onSeek($0) }
                }
            ),
            range: 0...max(total, 0.01),
            controlSize: .small,
            trackThicknessScale: PlayerTrackThickness.resolved(thicknessRawValue).scale,
            fillColor: tint,
            accessibilityLabel: String(localized: "playback"),
            onEditingChanged: { editing in
                if editing { isDragging = true; dragValue = value }
                else { isDragging = false; onSeek(dragValue) }
            }
        )
    }
}
#endif
