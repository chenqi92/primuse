#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 沉浸风格（全屏播放的效果）选择页。设置页整页弹出它，沉浸播放页按「风格」把它盖在暂停的舞台上。
///
/// 展示窗版式：静止的暗底上，右边一扇 16:9 的预览窗放焦点停稳的那一种（`TVImmersiveStyleLiveStage`，整页只有
/// 这一套舞台在动），左边一栏写它的名字和分组；右上角一条设置栏装着帧率、动效强度、自动换效果这些设置，只写当前的
/// 值，焦点落上去才在下面写出是哪一项；底下一排是全部效果的缩略图（只有画面，不带字）。
struct TVFullscreenEffectPicker: View {
    @Environment(TVStore.self) private var store
    @Binding var selectedRawValue: String
    @Binding var lyricsMotionEnabled: Bool
    let onDismiss: () -> Void

    @AppStorage(TVPlaybackAudioInfo.showsFullSpecsKey) private var showsFullSpecs = false
    @AppStorage(AppThemePreferences.accentHexKey)
    private var accentHex = AppThemePreferences.defaultAccentHex
    @AppStorage(AppThemePreferences.coverDrivenAmbientKey)
    private var coverDrivenAmbient = AppThemePreferences.defaultCoverDrivenAmbient

    var body: some View {
        // 取色和正在听的歌在这一层算好往下传：焦点挪动只让下面那层重算，不再每挪一格查一次曲库。
        TVImmersiveStylePickerContent(
            selectedRawValue: $selectedRawValue,
            lyricsMotionEnabled: $lyricsMotionEnabled,
            palette: previewPalette,
            song: previewSong,
            onDismiss: onDismiss
        )
    }

    private var previewPalette: ImmersiveArtworkPalette {
        let playbackColors = store.nowPlayingPresentationColors
        return ImmersiveArtworkPalette(
            primary: coverDrivenAmbient ? playbackColors.primary : TVColor.brand(hex: accentHex),
            secondary: coverDrivenAmbient ? playbackColors.secondary : TVColor.brandSecondary(hex: accentHex)
        )
    }

    /// 有歌在放时预览里放这首，没有（或在听电台）才用演示内容。
    private var previewSong: ImmersivePreviewSong? {
        let np = store.nowPlaying
        let title = store.nowPlayingItemText.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard store.hasNowPlaying, !store.isLiveRadio, !title.isEmpty else { return nil }
        return ImmersivePreviewSong(
            id: np.songID,
            title: title,
            artist: store.nowPlayingItemText.subtitle,
            album: store.publishedNames == nil ? np.album : store.nowPlayingItemText.detail,
            format: TVPlaybackAudioInfo(playing: np, store: store).stageText(showSpecs: showsFullSpecs),
            artwork: { side in AnyView(TVEffectPreviewArtwork(nowPlaying: np, side: side)) }
        )
    }
}

/// 选择页本身。取色和正在听的歌由外面那层传进来，这里管焦点、预览窗、设置栏和底下那排。
/// 各块的位置都按 `TVImmersiveStyleShowcaseLayout` 摆，整页不按安全区排（沉浸播放页上它本来就铺满全屏），两个入口看到的一样。
private struct TVImmersiveStylePickerContent: View {
    @Binding var selectedRawValue: String
    @Binding var lyricsMotionEnabled: Bool
    let palette: ImmersiveArtworkPalette
    let song: ImmersivePreviewSong?
    let onDismiss: () -> Void

    @AppStorage(ImmersiveFrameRateMode.storageKey)
    private var frameRateRawValue = ImmersiveFrameRateMode.defaultValue.rawValue
    @AppStorage(ImmersiveMotionIntensity.storageKey)
    private var motionIntensityRawValue = ImmersiveMotionIntensity.defaultValue.rawValue
    @AppStorage(ImmersiveEffectRotationMode.storageKey)
    private var rotationModeRawValue = ImmersiveEffectRotationMode.defaultValue.rawValue
    @AppStorage(ImmersiveEffectRotationScope.storageKey)
    private var rotationScopeRawValue = ImmersiveEffectRotationScope.defaultValue.rawValue
    @AppStorage(ImmersiveKineticScenePreference.storageKey)
    private var kineticSceneRawValue = ImmersiveKineticScenePreference.automaticValue
    /// 播放时屏幕常亮默认只在全屏播放画面上起作用，所以收在这里。只存在这台电视上，不随 iCloud 同步。
    @AppStorage(ScreenIdleHoldMode.storageKey)
    private var screenIdleModeRawValue = ScreenIdleHoldMode.defaultValue.rawValue
    @AppStorage(ScreenIdleHoldMode.outsideImmersiveStorageKey)
    private var screenIdleOutsideImmersive = ScreenIdleHoldMode.outsideImmersiveByDefault
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 按到 60 帧时先弹说明，确认了才换。
    @State private var pendingHighRefresh: ImmersiveFrameRateMode? = nil
    /// 屏幕常亮的说明（设置栏最右那颗圈问号）。
    @State private var showsScreenIdleHelp = false
    @State private var preview: TVImmersiveStylePreviewSchedule
    /// 打开时预览窗轻轻放大着淡入，底下那排从下面升上来，标题和设置栏淡入。
    @State private var hasAppeared = false
    /// 选好了、正在收起：预览窗不再跟着焦点换，收起的这一下不建新的舞台。
    @State private var isClosing = false
    @FocusState private var focusedEffect: FullscreenPlayerEffect?
    @FocusState private var focusedChip: TVImmersiveStyleChip?
    @FocusState private var helpFocused: Bool

    init(
        selectedRawValue: Binding<String>,
        lyricsMotionEnabled: Binding<Bool>,
        palette: ImmersiveArtworkPalette,
        song: ImmersivePreviewSong?,
        onDismiss: @escaping () -> Void
    ) {
        _selectedRawValue = selectedRawValue
        _lyricsMotionEnabled = lyricsMotionEnabled
        self.palette = palette
        self.song = song
        self.onDismiss = onDismiss
        // 打开时预览窗先放眼下选着的那一种。
        let selected = FullscreenPlayerEffect(rawValue: selectedRawValue.wrappedValue) ?? .defaultValue
        _preview = State(initialValue: TVImmersiveStylePreviewSchedule(previewed: selected))
    }

    var body: some View {
        GeometryReader { proxy in
            let layout = TVImmersiveStyleShowcaseLayout(canvas: proxy.size)
            ZStack(alignment: .topLeading) {
                TVImmersiveStyleAmbience(palette: palette, window: layout.window)
                    .equatable()
                previewWindow(layout: layout)
                infoColumn
                    .frame(width: layout.column.width, height: layout.column.height, alignment: .topLeading)
                    .position(x: layout.column.midX, y: layout.column.midY)
                strip(layout: layout)
                // 设置栏最后摆：焦点落在上面时写出的说明可以压在预览窗的右上角。
                settingsBlock
                    .padding(.top, TVImmersiveStyleShowcaseLayout.topInset)
                    .padding(.trailing, TVImmersiveStyleShowcaseLayout.horizontalInset)
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topTrailing)
            }
        }
        .ignoresSafeArea()
        .focusSection()
        .defaultFocus($focusedEffect, selectedEffect)
        .task(id: focusedEffect) {
            await followFocus(focusedEffect)
        }
        .onAppear { playOpening() }
        .accessibilityAddTraits(.isModal)
        .environment(\.colorScheme, .dark)
        .alert(
            Text("immersive_high_refresh_title"),
            isPresented: Binding(
                get: { pendingHighRefresh != nil },
                set: { if !$0 { pendingHighRefresh = nil } }
            ),
            presenting: pendingHighRefresh
        ) { mode in
            Button {
                frameRateRawValue = mode.rawValue
                motionIntensityRawValue = ImmersiveMotionIntensity.maximum.rawValue
            } label: {
                Text("immersive_high_refresh_maximize")
            }
            Button {
                frameRateRawValue = mode.rawValue
            } label: {
                Text("immersive_high_refresh_frame_rate_only")
            }
            Button(role: .cancel) {
            } label: {
                Text("cancel")
            }
        } message: { _ in
            Text(verbatim: ImmersiveFrameRateMode.highRefreshExplanation)
        }
    }

    // MARK: 状态

    private var selectedEffect: FullscreenPlayerEffect {
        FullscreenPlayerEffect(rawValue: selectedRawValue) ?? .defaultValue
    }

    private var frameRate: ImmersiveFrameRateMode {
        ImmersiveFrameRateMode(storedValue: frameRateRawValue)
    }

    private var motionIntensity: ImmersiveMotionIntensity {
        ImmersiveMotionIntensity(storedValue: motionIntensityRawValue)
    }

    private var rotationMode: ImmersiveEffectRotationMode {
        ImmersiveEffectRotationMode(storedValue: rotationModeRawValue)
    }

    private var rotationScope: ImmersiveEffectRotationScope {
        ImmersiveEffectRotationScope(storedValue: rotationScopeRawValue)
    }

    private var screenIdleMode: ScreenIdleHoldMode {
        ScreenIdleHoldMode(storedValue: screenIdleModeRawValue)
    }

    private var visibleChips: [TVImmersiveStyleChip] {
        TVImmersiveStyleChip.visible(
            previewed: preview.previewed,
            focused: focusedEffect,
            focusedChip: focusedChip,
            rotation: rotationMode,
            screenIdle: screenIdleMode
        )
    }

    /// 焦点在一种上停稳了，预览窗换成它（`TVImmersiveStylePreviewSchedule`）。焦点一挪开这次等待就取消，
    /// 一路按过去时一张也不建。
    private func followFocus(_ focused: FullscreenPlayerEffect?) async {
        guard !isClosing,
              let focused,
              let wait = preview.delay(toward: focused, now: ProcessInfo.processInfo.systemUptime) else { return }
        try? await Task.sleep(for: .seconds(wait))
        guard !Task.isCancelled, !isClosing else { return }
        let duration = reduceMotion
            ? TVImmersiveStylePreviewSchedule.reducedTransitionDuration
            : TVImmersiveStylePreviewSchedule.transitionDuration
        withAnimation(.easeInOut(duration: duration)) {
            preview.commit(focused, at: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func playOpening() {
        guard !hasAppeared else { return }
        withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.55, dampingFraction: 0.86)) {
            hasAppeared = true
        }
    }

    private func choose(_ candidate: FullscreenPlayerEffect) {
        isClosing = true
        // 先写本地值并立刻开始收起:iCloud 键值同步和变更通知留到淡出结束后再做。
        // 它们在主线程上有明显开销,和收起动画同帧执行会丢帧,看起来就是「白闪一下」。
        selectedRawValue = candidate.rawValue
        onDismiss()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(360))
            FullscreenPlayerEffectSync.shared.select(candidate)
        }
    }

    // MARK: 预览窗

    /// 右边的预览窗：里面按窗口自己的尺寸跑焦点停稳的那一种，和全屏时一模一样，只是小一号。换一种时新旧两块
    /// 在窗里按 `switchTransition` 交叉着换。窗外我们自己的东西都不压在它上面（设置栏的说明除外，只在焦点落在栏上时）。
    private func previewWindow(layout: TVImmersiveStyleShowcaseLayout) -> some View {
        let shape = RoundedRectangle(cornerRadius: TVImmersiveStyleShowcaseLayout.windowCornerRadius, style: .continuous)
        let budget = ImmersiveDeviceConditions.shared.budget(frameRate: frameRate, intensity: motionIntensity)
        // 窗口比整屏小，换场时的虚化跟着按比例收。
        let transition = reduceMotion
            ? AnyTransition.opacity
            : TVImmersiveStyleLiveStage.switchTransition(blur: 30 * layout.windowScale)
        return ZStack {
            // 只放一种。换的时候新的叠在上面，旧的走完就拆掉。
            ForEach([preview.previewed], id: \.self) { effect in
                TVImmersiveStyleLiveStage(
                    effect: effect,
                    palette: palette,
                    song: song,
                    frameRate: budget.frameRate,
                    motionIntensity: budget.intensity,
                    animates: !reduceMotion
                )
                .equatable()
                .transition(transition)
                .zIndex(Double(preview.switchCount))
            }
        }
        .frame(width: layout.window.width, height: layout.window.height)
        .background(ImmersiveStagePalette.obsidian)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        }
        .scaleEffect(hasAppeared || reduceMotion ? 1 : 0.96)
        .opacity(hasAppeared ? 1 : 0)
        .position(x: layout.window.midX, y: layout.window.midY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: 左边一栏

    /// 左边一栏：一行小字「沉浸风格」，下面是预览窗里那一种的名字（最多两行）和它属于哪一组，换的时候往上滑着淡出淡入。
    /// 副标题和动效说明不上屏，写在缩略图的读屏提示里。
    private var infoColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(PMString("ext.tv.settings.immersive"))
                .tvFont(.eyebrow)
                .foregroundStyle(.white.opacity(0.6))
                .padding(.bottom, 14)
            ZStack(alignment: .topLeading) {
                ForEach([preview.previewed], id: \.self) { effect in
                    VStack(alignment: .leading, spacing: 16) {
                        Text(verbatim: effect.localizedTitle)
                            .tvFont(size: 68, weight: .bold, relativeTo: .largeTitle)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: effect.collection.title)
                            .tvFont(.caption, weight: .medium)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .transition(titleTransition)
                }
            }
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .easeOut(duration: 0.32), value: preview.previewed)
        }
        .opacity(hasAppeared ? 1 : 0)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var titleTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .opacity.combined(with: .offset(y: 22)),
                removal: .opacity.combined(with: .offset(y: -22))
            )
    }

    // MARK: 设置栏

    /// 右上角：一条设置栏和焦点落在栏上时写出的说明。
    private var settingsBlock: some View {
        VStack(alignment: .trailing, spacing: 12) {
            settingsBar
            chipCaption
        }
        .opacity(hasAppeared ? 1 : 0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: visibleChips)
        .animation(.easeOut(duration: 0.18), value: focusedChip)
        .animation(.easeOut(duration: 0.18), value: helpFocused)
    }

    /// 一条圆角的栏装下全部设置，颗与颗之间一道细竖线（挨着焦点的那两道收起）。底是压暗的半透明色块，
    /// 不用材质：材质每帧都要把底下的画面重新模糊一遍。
    private var settingsBar: some View {
        let chips = visibleChips
        return HStack(spacing: 0) {
            ForEach(Array(chips.enumerated()), id: \.element) { index, chip in
                if index > 0 {
                    barSeparator(hidden: focusedChip == chip || focusedChip == chips[index - 1])
                }
                chipButton(chip)
            }
            barSeparator(hidden: helpFocused || focusedChip == chips.last)
            helpButton
        }
        .padding(.horizontal, 6)
        .frame(height: TVImmersiveStyleShowcaseLayout.toolbarHeight)
        .background {
            Capsule().fill(Color.black.opacity(0.42))
            Capsule().fill(Color.white.opacity(0.08))
        }
        .overlay {
            Capsule().strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        }
        .focusSection()
        // 反过来也一样隔得远:按下直接落回预览窗里正在放的那一张。
        .onMoveCommand { direction in
            guard direction == .down, focusedChip != nil || helpFocused else { return }
            focusedEffect = preview.previewed
        }
    }

    private func barSeparator(hidden: Bool) -> some View {
        Rectangle()
            .fill(Color.white.opacity(hidden ? 0 : 0.16))
            .frame(width: 1, height: 24)
            .accessibilityHidden(true)
    }

    private func chipButton(_ chip: TVImmersiveStyleChip) -> some View {
        let content = chipContent(chip)
        return Button(action: content.action) {
            TVImmersiveStyleChipLabel(
                symbol: content.symbol,
                value: content.value,
                isOn: content.isOn,
                isHighlighted: content.isHighlighted,
                isFocused: focusedChip == chip,
                tint: palette.primary,
                showsAttention: content.note != nil
            )
        }
        .buttonStyle(TVBareButtonStyle())
        .focused($focusedChip, equals: chip)
        .focusEffectDisabled()
        .accessibilityLabel(Text(verbatim: content.title))
        .accessibilityValue(Text(verbatim: content.accessibilityValue))
        .accessibilityHint(Text(verbatim: content.accessibilityHint))
        .accessibilityAddTraits(content.isOn == true ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(content.identifier)
        .transition(.opacity)
    }

    /// 屏幕常亮各档怎么拦屏保：设置栏最右那颗圈问号，弹的说明和设置页的说明按钮一样。
    private var helpButton: some View {
        Button {
            showsScreenIdleHelp = true
        } label: {
            TVImmersiveStyleChipLabel(
                symbol: "questionmark.circle",
                value: nil,
                isOn: nil,
                isHighlighted: false,
                isFocused: helpFocused,
                tint: palette.primary,
                showsAttention: false
            )
        }
        .buttonStyle(TVBareButtonStyle())
        .focused($helpFocused)
        .focusEffectDisabled()
        .accessibilityLabel(Text("settings_info_button"))
        .accessibilityHint(Text("screen_idle_title"))
        .accessibilityIdentifier("tv.immersive.screenIdleHelp")
        .alert("screen_idle_title", isPresented: $showsScreenIdleHelp) {
            Button("done", role: .cancel) {}
        } message: {
            Text("screen_idle_info_tv")
        }
    }

    /// 焦点落在栏上哪一颗，就在栏下面写出它是哪一项（和要说明的话）。颗上本身不常驻文字。
    @ViewBuilder
    private var chipCaption: some View {
        if let caption = focusedCaption {
            VStack(alignment: .trailing, spacing: 6) {
                Text(verbatim: caption.title)
                    .tvFont(.caption, weight: .semibold)
                    .foregroundStyle(.white)
                if let detail = caption.detail {
                    Text(verbatim: detail)
                        .tvFont(.meta)
                        .foregroundStyle(.white.opacity(0.74))
                }
                if let note = caption.note {
                    Text(verbatim: note)
                        .tvFont(.meta, weight: .semibold)
                        .foregroundStyle(TVColor.warn)
                }
            }
            .multilineTextAlignment(.trailing)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
            }
            .frame(maxWidth: TVImmersiveStyleShowcaseLayout.captionMaxWidth, alignment: .trailing)
            .transition(.opacity)
            .accessibilityHidden(true)
        }
    }

    private var focusedCaption: (title: String, detail: String?, note: String?)? {
        if let chip = focusedChip {
            let content = chipContent(chip)
            return (content.title, content.detail, content.note)
        }
        if helpFocused {
            return (String(localized: "settings_info_button"), String(localized: "screen_idle_title"), nil)
        }
        return nil
    }

    /// 每颗胶囊的标题、图标、当前值和按一下做什么。循环的顺序和以前那排按钮一样。
    private func chipContent(_ chip: TVImmersiveStyleChip) -> TVImmersiveStyleChipContent {
        switch chip {
        case .kineticScene:
            // 「动态歌词」的背景：每首歌随机、各个背景依次循环。
            let options = ImmersiveKineticScenePreference.options
            let current = ImmersiveKineticScenePreference.normalized(kineticSceneRawValue)
            let index = options.firstIndex { $0.value == current } ?? 0
            return TVImmersiveStyleChipContent(
                title: String(localized: "kinetic_scene_title"),
                symbol: "photo.on.rectangle.angled",
                value: options[index].title,
                isHighlighted: current != ImmersiveKineticScenePreference.automaticValue,
                identifier: "tv.immersive.kineticScene"
            ) {
                kineticSceneRawValue = options[(index + 1) % options.count].value
            }
        case .frameRate:
            return TVImmersiveStyleChipContent(
                title: String(localized: "immersive_frame_rate_title"),
                symbol: "speedometer",
                value: frameRate.localizedTitle,
                identifier: "tv.immersive.frameRate"
            ) {
                cycleFrameRate()
            }
        case .motionIntensity:
            // 细腻、标准、强烈、拉满循环。电视上帧率仍按各层的上限走，拉满只加幅度、灵敏度和粒子。
            return TVImmersiveStyleChipContent(
                title: String(localized: "immersive_motion_intensity_title"),
                symbol: "dial.medium",
                value: motionIntensity.localizedTitle,
                isHighlighted: motionIntensity != .standard,
                identifier: "tv.immersive.motionIntensity"
            ) {
                let levels = ImmersiveMotionIntensity.allCases
                let index = levels.firstIndex(of: motionIntensity) ?? 0
                motionIntensityRawValue = levels[(index + 1) % levels.count].rawValue
            }
        case .rotation:
            // 自动换效果(#312)：关、每首歌、每 1/2/5/10 分钟循环。
            return TVImmersiveStyleChipContent(
                title: String(localized: "immersive_effect_rotation_title"),
                symbol: "shuffle",
                value: rotationMode.localizedTitle,
                isHighlighted: rotationMode.isEnabled,
                identifier: "tv.immersive.rotation"
            ) {
                let modes = ImmersiveEffectRotationMode.allCases
                let index = modes.firstIndex(of: rotationMode) ?? 0
                rotationModeRawValue = modes[(index + 1) % modes.count].rawValue
            }
        case .rotationScope:
            // 轮换在哪些效果里挑，只在开着轮换时出现。
            return TVImmersiveStyleChipContent(
                title: String(localized: "immersive_effect_rotation_scope_title"),
                symbol: "square.stack.3d.up",
                value: rotationScope.localizedTitle,
                identifier: "tv.immersive.rotationScope"
            ) {
                let scopes = ImmersiveEffectRotationScope.allCases
                let index = scopes.firstIndex(of: rotationScope) ?? 0
                rotationScopeRawValue = scopes[(index + 1) % scopes.count].rawValue
            }
        case .lyricsMotion:
            // 原生全屏是播放页本身，不用这项；预览原生时写明，免得拨了看不出变化。
            let showsNote = TVImmersiveStyleChip.showsLyricsMotionNativeNote(previewed: preview.previewed)
            return TVImmersiveStyleChipContent(
                title: PMString("immersive_lyrics_motion_title"),
                symbol: "quote.bubble",
                value: nil,
                isOn: lyricsMotionEnabled,
                isHighlighted: lyricsMotionEnabled,
                detail: PMString("immersive_lyrics_motion_subtitle"),
                note: showsNote ? PMString("immersive_lyrics_motion_native_note") : nil,
                identifier: "tv.immersive.lyricsMotion"
            ) {
                lyricsMotionEnabled.toggle()
            }
        case .screenIdle:
            // 跟随系统、延长 5/10/15/30 分钟、1 小时、一直常亮循环；圈问号里说明各档怎么拦屏保。
            return TVImmersiveStyleChipContent(
                title: String(localized: "screen_idle_title"),
                symbol: "sun.max",
                value: String(localized: String.LocalizationValue(screenIdleMode.titleKey)),
                isHighlighted: screenIdleMode.holdsWhilePlaying,
                identifier: "tv.immersive.screenIdleMode"
            ) {
                let modes = ScreenIdleHoldMode.allCases
                let index = modes.firstIndex(of: screenIdleMode) ?? 0
                screenIdleModeRawValue = modes[(index + 1) % modes.count].rawValue
                ScreenIdleHoldController.shared.settingsDidChange()
            }
        case .screenIdleOutsideImmersive:
            // 选了常亮档才出现：别的页面播放时也挡住屏保。一直常亮时静止页面怎么防烧屏写在圈问号里。
            return TVImmersiveStyleChipContent(
                title: String(localized: "screen_idle_outside_immersive_title"),
                symbol: "square.grid.2x2",
                value: nil,
                isOn: screenIdleOutsideImmersive,
                isHighlighted: screenIdleOutsideImmersive,
                detail: String(localized: "screen_idle_outside_immersive_subtitle"),
                identifier: "tv.immersive.screenIdleOutsideImmersive"
            ) {
                screenIdleOutsideImmersive.toggle()
                ScreenIdleHoldController.shared.settingsDidChange()
            }
        }
    }

    /// 按一下换到下一档，四档循环；从省电、30 帧换到 60 帧或跟随屏幕之前先弹说明。
    private func cycleFrameRate() {
        let modes = ImmersiveFrameRateMode.allCases
        let index = modes.firstIndex(of: frameRate) ?? 0
        let next = modes[(index + 1) % modes.count]
        if ImmersiveFrameRateMode.requiresConfirmation(from: frameRate, to: next) {
            pendingHighRefresh = next
        } else {
            frameRateRawValue = next.rawValue
        }
    }

    // MARK: 底下那排

    private func strip(layout: TVImmersiveStyleShowcaseLayout) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: TVImmersiveStyleShowcaseLayout.tileSpacing) {
                    ForEach(TVImmersiveStyleStrip.entries) { @Sendable entry in
                        LazyItemCell {
                            stripCell(entry)
                        }
                    }
                }
                .padding(.horizontal, TVImmersiveStyleShowcaseLayout.horizontalInset)
                .padding(.top, TVImmersiveStyleShowcaseLayout.stripTopPadding)
                .padding(.bottom, TVImmersiveStyleShowcaseLayout.stripBottomPadding)
            }
            // 落着焦点的那张放大、浮起、带光晕，不能被横向的滚动区裁掉。
            .scrollClipDisabled()
            .focusSection()
            // 从右上角的设置栏按下来，落回预览窗里正在放的那一张。
            .defaultFocus($focusedEffect, preview.previewed, priority: .userInitiated)
            // 设置栏在屏幕最上面，中间隔着不可选的预览窗，系统按位置找不到它(真机上按上不动):按上直接交给设置栏。
            .onMoveCommand { direction in
                guard direction == .up, let effect = focusedEffect else { return }
                if effect == .kineticLyrics, preview.previewed != .kineticLyrics {
                    let duration = reduceMotion
                        ? TVImmersiveStylePreviewSchedule.reducedTransitionDuration
                        : TVImmersiveStylePreviewSchedule.transitionDuration
                    withAnimation(.easeInOut(duration: duration)) {
                        preview.commit(.kineticLyrics, at: ProcessInfo.processInfo.systemUptime)
                    }
                }
                focusedChip = visibleChips.first
            }
            .onAppear {
                // 当前效果排在后面时还没建出来，直接设焦点会落空（沉浸播放页上焦点会留在被盖住的控件上）。
                // 先把它滚到中间建好，再把焦点放上去。这一排保持懒加载：一次建齐十几张舞台缩略图太重。
                proxy.scrollTo(selectedEffect, anchor: .center)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(80))
                    focusedEffect = selectedEffect
                }
            }
            .onChange(of: focusedEffect) { _, effect in
                guard let effect else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.4)) {
                    proxy.scrollTo(effect, anchor: .center)
                }
            }
        }
        .frame(width: layout.strip.width, height: layout.strip.height, alignment: .top)
        .position(x: layout.strip.midX, y: layout.strip.midY)
        .offset(y: hasAppeared || reduceMotion ? 0 : 120)
        .opacity(hasAppeared ? 1 : 0)
    }

    private func stripCell(_ entry: TVImmersiveStyleStripEntry) -> some View {
        let effect = entry.effect
        let isFocused = focusedEffect == effect
        let isSelected = selectedEffect == effect
        // 组名和缩略图之间留得比放大、浮起多出来的那截宽：落着焦点的那张不压住组名。
        return VStack(alignment: .leading, spacing: TVImmersiveStyleShowcaseLayout.groupLabelGap) {
            // 每组第一张上面写组名；别的留同样的高度，几张缩略图上下对齐。
            Text(verbatim: entry.startsGroup ? entry.collection.title : " ")
                .tvFont(.meta, weight: .semibold)
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(
                    width: TVImmersiveStyleShowcaseLayout.tileSize.width,
                    height: TVImmersiveStyleShowcaseLayout.groupLabelHeight,
                    alignment: .bottomLeading
                )
                .accessibilityHidden(!entry.startsGroup)
            Button {
                choose(effect)
            } label: {
                TVImmersiveStyleTile(
                    effect: effect,
                    isFocused: isFocused,
                    isSelected: isSelected,
                    palette: palette,
                    song: song,
                    motionIntensity: motionIntensity
                )
                .equatable()
            }
            .buttonStyle(TVBareButtonStyle())
            .focused($focusedEffect, equals: effect)
            .focusEffectDisabled()
            .accessibilityLabel(Text(verbatim: effect.localizedTitle))
            .accessibilityHint(Text(verbatim: effect.localizedSubtitle + " " + effect.motionDescription))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("tv.immersive.effect.\(effect.rawValue)")
        }
        .padding(.leading, entry.hasGroupGap ? TVImmersiveStyleShowcaseLayout.groupGap : 0)
        .zIndex(isFocused ? 1 : 0)
        .id(effect)
    }
}

// MARK: - 设置栏里的一颗

/// 右上角设置栏里的那几颗，从左往右。
enum TVImmersiveStyleChip: String, CaseIterable, Identifiable, Sendable {
    /// 动态歌词的背景：只在预览窗或焦点是动态歌词时出现。排在最左边：出现、消失时别的几颗不挪位置。
    case kineticScene
    case frameRate
    case motionIntensity
    case rotation
    /// 轮换在哪些效果里挑：只在开着自动换效果时出现。
    case rotationScope
    case lyricsMotion
    case screenIdle
    /// 非全屏时也常亮：只在播放时屏幕常亮选了常亮档时出现，紧跟在它后面。
    case screenIdleOutsideImmersive

    var id: Self { self }

    static func visible(
        previewed: FullscreenPlayerEffect,
        focused: FullscreenPlayerEffect?,
        focusedChip: TVImmersiveStyleChip? = nil,
        rotation: ImmersiveEffectRotationMode,
        screenIdle: ScreenIdleHoldMode
    ) -> [TVImmersiveStyleChip] {
        allCases.filter { chip in
            switch chip {
            case .kineticScene: previewed == .kineticLyrics || focused == .kineticLyrics || focusedChip == .kineticScene
            case .rotationScope: rotation.isEnabled
            case .screenIdleOutsideImmersive: screenIdle.holdsWhilePlaying
            case .frameRate, .motionIntensity, .rotation, .lyricsMotion, .screenIdle: true
            }
        }
    }

    /// 歌词换句过渡对原生全屏不起作用：预览窗里是原生时，这一颗挂一个提示点，说明里写明。
    static func showsLyricsMotionNativeNote(previewed: FullscreenPlayerEffect) -> Bool {
        previewed.isNative
    }
}

/// 一颗要显示和要做的事。颗上只有图标和当前值，标题和说明在焦点落上去时写在栏下面。
private struct TVImmersiveStyleChipContent {
    let title: String
    let symbol: String
    /// 颗上写的当前值；开关不写字，看 `isOn`。
    let value: String?
    /// 开关（歌词换句过渡）开着没有：用勾和颜色表示。循环的设置为 nil。
    var isOn: Bool? = nil
    /// 不是默认的那一档：图标换成封面色。
    var isHighlighted = false
    /// 焦点落上去时标题下面多写的一段说明。
    var detail: String? = nil
    /// 要提醒的一句；有的话颗的右上角挂一个提示点。
    var note: String? = nil
    let identifier: String
    let action: () -> Void

    var accessibilityValue: String {
        if let isOn {
            return isOn ? String(localized: "a11y_value_on") : String(localized: "a11y_value_off")
        }
        return value ?? ""
    }

    var accessibilityHint: String {
        [detail, note].compactMap { $0 }.joined(separator: "\n")
    }
}

/// 设置栏里的一颗：图标和当前值（开关画一个勾）。平时没有底，和栏融在一起；不是默认的那一档时图标换成封面色；
/// 落着焦点时整颗变成白底黑字。不挂阴影。
private struct TVImmersiveStyleChipLabel: View {
    let symbol: String
    let value: String?
    let isOn: Bool?
    let isHighlighted: Bool
    let isFocused: Bool
    let tint: Color
    let showsAttention: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(iconColor)
            if let value {
                Text(verbatim: value)
                    .tvFont(size: 21, weight: .semibold, relativeTo: .caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            if let isOn {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(isFocused ? Color.black : (isOn ? tint : Color.white.opacity(0.5)))
            }
        }
        .foregroundStyle(isFocused ? Color.black : Color.white.opacity(0.92))
        .padding(.horizontal, value == nil && isOn == nil ? 12 : 18)
        .frame(height: TVImmersiveStyleShowcaseLayout.toolbarHeight - 12)
        .background {
            Capsule().fill(Color.white.opacity(isFocused ? 1 : 0))
        }
        .overlay(alignment: .topTrailing) {
            if showsAttention {
                Circle()
                    .fill(TVColor.warn)
                    .frame(width: 11, height: 11)
                    .overlay { Circle().strokeBorder(Color.black.opacity(0.3), lineWidth: 1) }
                    .offset(x: -4, y: 3)
            }
        }
        .scaleEffect(isFocused && !reduceMotion ? 1.06 : 1)
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.78), value: isFocused)
    }

    private var iconColor: Color {
        if isFocused { return .black }
        return isHighlighted ? tint : Color.white.opacity(0.92)
    }
}

/// 预览里正在听的这首的封面：取到之前透明，露出舞台底下的占位，和全屏舞台一样。
private struct TVEffectPreviewArtwork: View {
    let nowPlaying: TVNowPlaying
    let side: CGFloat

    @State private var hasResolvedArtwork = false

    var body: some View {
        TVArtworkView(
            coverKey: nowPlaying.albumID,
            artist: nowPlaying.artist,
            album: nowPlaying.album,
            songID: nowPlaying.songID,
            coverRef: nowPlaying.coverRef,
            tint: nowPlaying.tint,
            tint2: nowPlaying.tint2,
            glyph: nowPlaying.glyph,
            size: side,
            onResolutionChange: { hasResolvedArtwork = $0 }
        )
        .opacity(hasResolvedArtwork ? 1 : 0)
    }
}
#endif
