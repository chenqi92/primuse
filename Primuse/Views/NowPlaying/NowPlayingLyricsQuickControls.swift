import PrimuseKit
import SwiftUI

extension PlayerAppearancePreferences {
    static let showsLyricsSingAlongButtonKey = "playerShowsLyricsSingAlongButton"
    static let showsLyricsSingAlongButtonByDefault = false
}

enum NowPlayingLyricsQuickControlsPolicy {
    static let sliderHeight: Double = 152
    static let expandedSliderHeight: Double = 184

    /// 将垂直滑块比例（0 = 0% 纯伴奏，1 = 100% 原唱）映射为伴唱混音。
    static func vocalMix(forNormalizedLevel level: Double, currentMix: KaraokeSingAlongMix) -> KaraokeSingAlongMix {
        let clamped = level.isFinite ? min(1, max(0, level)) : currentMix.vocal
        return KaraokeSingAlongMix(vocal: clamped, backing: currentMix.backing)
    }

    /// 未钳制的垂直拖动人声比例，用于同时计算实际比例与越界弹性拉伸。
    static func unclampedDraggedVocalLevel(
        startingAt startLevel: Double,
        translationY: Double,
        trackHeight: Double = sliderHeight
    ) -> Double {
        let safeStart = startLevel.isFinite ? min(1, max(0, startLevel)) : 1
        return safeStart - translationY / max(1, trackHeight)
    }

    /// 根据垂直拖动位移计算新的人声比例（向上拖增加人声，向下拖降低人声）。
    static func draggedVocalLevel(
        startingAt startLevel: Double,
        translationY: Double,
        trackHeight: Double = sliderHeight
    ) -> Double {
        min(1, max(0, unclampedDraggedVocalLevel(startingAt: startLevel, translationY: translationY, trackHeight: trackHeight)))
    }

    /// 未钳制的竖向滑轨纵坐标比例（顶部 = 1.0，底部 = 0.0）。
    static func unclampedTrackLevel(locationY: Double, trackHeight: Double = expandedSliderHeight) -> Double {
        guard locationY.isFinite else { return 0 }
        return 1.0 - locationY / max(1, trackHeight)
    }

    /// 将竖向滑轨内的局部纵坐标映射为人声比例（顶部 = 100% 原唱，底部 = 0% 纯伴奏）。
    static func normalizedTrackLevel(locationY: Double, trackHeight: Double = expandedSliderHeight) -> Double {
        min(1, max(0, unclampedTrackLevel(locationY: locationY, trackHeight: trackHeight)))
    }

    /// 滑过顶部（> 1）或底部（< 0）时的果冻弹性阻尼拉伸量，范围 `[-maxStretch, +maxStretch]`。
    static func rubberBandOverscroll(unclampedLevel: Double, maxStretch: Double = 14) -> Double {
        guard unclampedLevel.isFinite, maxStretch > 0 else { return 0 }
        if unclampedLevel > 1 { return maxStretch * (1 - exp(-(unclampedLevel - 1) * 1.6)) }
        if unclampedLevel < 0 { return -maxStretch * (1 - exp(-(-unclampedLevel) * 1.6)) }
        return 0
    }

    static func shouldAutoEnableSingAlong(forNormalizedLevel level: Double) -> Bool {
        level.isFinite && level < 0.99
    }

    enum MicTapAction: Equatable, Sendable {
        case finishQuickSing
        case confirmModelDownload
        case promptEffectsOutput
        case retrySeparation
        case enableAndExpandSlider
        case expandSlider
        case collapseAndDisable
        case presentUnavailable(KaraokeSingAlongAvailability)
    }

    /// 歌词页星耀麦克风轻点决策：与伴唱可用性与模型确认策略一致，需要确认时改走原生弹窗而非旧浮窗。
    static func tapDecision(
        isQuickSingActive: Bool, isSingAlongEnabled: Bool, isSliderExpanded: Bool,
        model: KaraokeSingAlongModelStatus, availability: KaraokeSingAlongAvailability, phase: KaraokeSingAlongPhase
    ) -> MicTapAction {
        if isQuickSingActive { return .finishQuickSing }
        switch KaraokeSingAlongPolicy.controlTap(isEnabled: isSingAlongEnabled, model: model, availability: availability) {
        case .confirmModelDownload:
            return .confirmModelDownload
        case .explain(.highFidelityOutput):
            return .promptEffectsOutput
        case .explain(let reason):
            return .presentUnavailable(reason)
        case .toggle:
            if isSingAlongEnabled {
                if model == .failed { return .confirmModelDownload }
                if KaraokeSingAlongText.canRetry(phase) { return .retrySeparation }
                return isSliderExpanded ? .collapseAndDisable : .expandSlider
            }
            return .enableAndExpandSlider
        }
    }

    enum MicScrubStartDecision: Equatable, Sendable {
        case beginScrub(startLevel: Double, autoEnableImmediately: Bool)
        case confirmModelDownload
        case promptEffectsOutput
        case presentUnavailable(KaraokeSingAlongAvailability)
    }

    /// 歌词页星耀麦克风起步纵向拖动决策：未开启时上滑从记忆/导唱基准直接开启推高，下滑从 100% 压低；
    /// 需确认下载模型或高保真直通时改为原生确认弹窗，不静默下载。
    static func scrubStartDecision(
        isSingAlongEnabled: Bool, currentMix: KaraokeSingAlongMix, initialTranslationY: Double,
        model: KaraokeSingAlongModelStatus, availability: KaraokeSingAlongAvailability
    ) -> MicScrubStartDecision {
        if isSingAlongEnabled {
            return .beginScrub(startLevel: currentMix.vocal.isFinite ? min(1, max(0, currentMix.vocal)) : 0, autoEnableImmediately: false)
        }
        switch KaraokeSingAlongPolicy.controlTap(isEnabled: false, model: model, availability: availability) {
        case .confirmModelDownload:
            return .confirmModelDownload
        case .explain(.highFidelityOutput):
            return .promptEffectsOutput
        case .explain(let reason):
            return .presentUnavailable(reason)
        case .toggle:
            if initialTranslationY > 0 { return .beginScrub(startLevel: 1.0, autoEnableImmediately: false) }
            let safeStored = currentMix.vocal.isFinite ? min(1, max(0, currentMix.vocal)) : 0
            return .beginScrub(
                startLevel: safeStored < 0.99 ? safeStored : KaraokeSingAlongPreset.guide.mix.vocal,
                autoEnableImmediately: true
            )
        }
    }
}

/// 有声书、播客的文稿:右上角一颗键,全屏读、调字体与间距。
struct TranscriptReaderFullscreenButton: View {
    let isVisible: Bool
    let foreground: Color
    let onTap: () -> Void

    var body: some View {
        if isVisible {
            Button(action: onTap) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(foreground)
                    .frame(width: 34, height: 34)
                    .modifier(TranscriptReaderGlassCircleModifier())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("transcript_read_fullscreen"))
            .modifier(NowPlayingControlDragCancellation())
        }
    }
}

private struct TranscriptReaderGlassCircleModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if !os(tvOS)
        if #available(iOS 26.0, macOS 26.0, *) {
            content.glassEffect(.clear.interactive(), in: Circle()).contentShape(Circle())
        } else {
            content.background(.ultraThinMaterial, in: Circle()).contentShape(Circle())
        }
        #else
        content.background(.ultraThinMaterial, in: Circle()).contentShape(Circle())
        #endif
    }
}

#if os(iOS)
extension View {
    func nowPlayingLyricsQuickControlsOverlay(
        isVisible: Bool,
        foreground: Color,
        accent: Color,
        trailingPadding: CGFloat = 14,
        bottomPadding: CGFloat = 16,
        onInteraction: (() -> Void)? = nil
    ) -> some View {
        overlay(alignment: .bottomTrailing) {
            if isVisible {
                NowPlayingLyricsQuickControls(
                    foreground: foreground,
                    accent: accent,
                    onInteraction: onInteraction
                )
                .padding(.trailing, trailingPadding)
                .padding(.bottom, bottomPadding)
            }
        }
    }
}

struct NowPlayingLyricsQuickControls: View {
    let foreground: Color
    let accent: Color
    var onInteraction: (() -> Void)? = nil

    @AppStorage(PlayerAppearancePreferences.showsLyricsSingAlongButtonKey)
    private var showsSingAlongButton = PlayerAppearancePreferences.showsLyricsSingAlongButtonByDefault

    var body: some View {
        if showsSingAlongButton {
            LyricsSingAlongButton(foreground: foreground, accent: accent, onInteraction: onInteraction)
        }
    }
}

/// 歌词页右下角的伴唱按钮，轻点展开人声滑杆，长按开麦。
private struct LyricsSingAlongButton: View {
    let foreground: Color
    let accent: Color
    let onInteraction: (() -> Void)?

    private enum PendingPrompt: Identifiable {
        case modelDownload
        case effectsOutput

        var id: Int {
            switch self {
            case .modelDownload: 1
            case .effectsOutput: 2
            }
        }
    }

    @Environment(AudioPlayerService.self) private var player
    @Environment(\.nowPlayingCarouselControlEditing) private var carouselControlEditing
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glassNamespace

    @State private var showsVocalSlider = false
    @State private var isScrubbingVocal = false
    @State private var scrubUsedExpandedTrack = false
    @State private var dragStartVocal: Double?
    @State private var overscrollStretch: Double = 0
    @State private var singCapsuleGlobalFrame: CGRect = .zero
    @State private var lastEndpointDetent: Int?
    @State private var statusNote: String?
    @State private var pendingPrompt: PendingPrompt?
    @State private var hideSliderTask: Task<Void, Never>?
    @State private var hideNoteTask: Task<Void, Never>?

    private var singAlong: KaraokeSingAlong { .shared }
    private var quickSing: KaraokeQuickSingController { .shared }

    private var currentVocalLevel: Double {
        singAlong.isEnabled ? singAlong.mix.vocal : 1.0
    }

    private var preparationProgress: Double? {
        guard singAlong.isEnabled else { return nil }
        switch singAlong.phase {
        case .preparing(let progress, _):
            guard let progress, progress < 1 else { return nil }
            return progress
        case .downloadingModel(let progress):
            return progress < 1 ? progress : nil
        default:
            return nil
        }
    }

    var body: some View {
        let availability = KaraokeSingAlong.availability(of: player)
        let isMicAvailable = !availability.keepsOriginalVocal
        let isMicActionable = isMicAvailable || availability == .highFidelityOutput
        let isRecording = quickSing.isCapturingOrStarting
        let isMicActive = isRecording || (singAlong.isEnabled && isMicAvailable)
        let isExpanded = showsVocalSlider && isMicAvailable && !isRecording
        let isHoldEnabled = isMicAvailable || availability == .unsupportedSystem || availability == .highFidelityOutput

        LyricsGlassContainerStack {
            if let statusNote {
                Text(verbatim: statusNote)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(foreground)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .modifier(LyricsNativeLiquidGlassModifier(style: .regularNote, shape: Capsule(style: .continuous)))
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .trailing)))
            }

            singMorphingLiquidControl(
                availability: availability,
                isAvailable: isMicAvailable,
                isActionable: isMicActionable,
                isActive: isMicActive,
                isRecording: isRecording,
                isExpanded: isExpanded,
                isHoldEnabled: isHoldEnabled
            )
        }
        .nowPlayingCarouselHorizontalRegion()
        .alert(
            Text("sing_along_title"),
            isPresented: Binding(
                get: { pendingPrompt != nil },
                set: { if !$0 { pendingPrompt = nil } }
            ),
            presenting: pendingPrompt
        ) { prompt in
            switch prompt {
            case .modelDownload:
                let bytes = ByteCountFormatter.string(
                    fromByteCount: KaraokeSeparationService.shared.modelDownloadBytes,
                    countStyle: .file
                )
                Button(String(format: String(localized: "karaoke_ai_download_format"), bytes)) {
                    onInteraction?()
                    PMHaptics.playbackModeToggled()
                    if singAlong.modelStatus == .failed, singAlong.isEnabled {
                        singAlong.retry()
                    } else {
                        singAlong.setEnabled(true)
                    }
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) { showsVocalSlider = true }
                    scheduleAutoCollapseSlider()
                }
                Button("cancel", role: .cancel) {}
            case .effectsOutput:
                Button("karaoke_use_effects_output") {
                    onInteraction?()
                    PMHaptics.playbackModeToggled()
                    player.playbackSettings.outputMode = .effects
                    let updatedAvailability = KaraokeSingAlong.availability(of: player)
                    if KaraokeSingAlongPolicy.controlTap(
                        isEnabled: singAlong.isEnabled,
                        model: singAlong.modelStatus,
                        availability: updatedAvailability
                    ) == .confirmModelDownload {
                        pendingPrompt = .modelDownload
                    } else {
                        singAlong.setEnabled(true)
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) { showsVocalSlider = true }
                        scheduleAutoCollapseSlider()
                    }
                }
                Button("cancel", role: .cancel) {}
            }
        } message: { prompt in
            switch prompt {
            case .modelDownload:
                Text(verbatim: KaraokeSingAlongText.notes(singAlong).joined(separator: "\n"))
            case .effectsOutput:
                Text(verbatim: KaraokeSingAlongText.message(.highFidelityOutput) ?? String(localized: "karaoke_unavailable_high_fidelity"))
            }
        }
        .onChange(of: quickSing.isCapturingOrStarting) { _, active in
            if active && showsVocalSlider {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { showsVocalSlider = false }
            }
        }
        .onDisappear {
            hideSliderTask?.cancel()
            hideNoteTask?.cancel()
            if dragStartVocal != nil || isScrubbingVocal {
                dragStartVocal = nil
                isScrubbingVocal = false
                overscrollStretch = 0
                carouselControlEditing(false)
            }
        }
    }

    // MARK: - Single Persistent Morphing Liquid Glass Sing Control

    private func singMorphingLiquidControl(
        availability: KaraokeSingAlongAvailability,
        isAvailable: Bool,
        isActionable: Bool,
        isActive: Bool,
        isRecording: Bool,
        isExpanded: Bool,
        isHoldEnabled: Bool
    ) -> some View {
        let level = currentVocalLevel
        let width: CGFloat = isExpanded ? (isScrubbingVocal ? 52 : 46) : 44
        let height: CGFloat = isExpanded
            ? CGFloat(NowPlayingLyricsQuickControlsPolicy.expandedSliderHeight) + (isScrubbingVocal ? 6 : 0)
            : 44
        let stretchRatio = CGFloat(abs(overscrollStretch) / 14.0)
        let scaleX: CGFloat = isExpanded && !reduceMotion ? 1.0 - stretchRatio * 0.055 : 1.0
        let scaleY: CGFloat = isExpanded && !reduceMotion ? 1.0 + stretchRatio * 0.085 : 1.0
        let scaleAnchor: UnitPoint = overscrollStretch >= 0 ? .bottom : .top
        let glassStyle: LyricsNativeGlassStyle = if isExpanded {
            .clearInteractive
        } else if isActive {
            .regularTinted(isRecording ? .mint.opacity(0.30) : .white.opacity(0.28))
        } else {
            .clearInteractive
        }
        let shape = Capsule(style: .continuous)

        return ZStack(alignment: .bottom) {
            if isExpanded {
                Color.white.opacity(0.08)
                Rectangle()
                    .fill(Color.white.opacity(isScrubbingVocal ? 0.88 : 0.76))
                    .frame(height: max(0, height * CGFloat(level)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            singControlIconOverlay(isExpanded: isExpanded, isActive: isActive, isRecording: isRecording, level: level, capsuleHeight: height)
        }
        .frame(width: width, height: height, alignment: .bottom)
        .clipShape(shape)
        .modifier(LyricsNativeLiquidGlassModifier(style: glassStyle, shape: shape))
        .overlay {
            if !isExpanded, let progress = preparationProgress {
                Circle()
                    .trim(from: 0, to: max(0.08, min(1, progress)))
                    .stroke(LinearGradient(colors: [LyricsSparklePalette.champagneGlow, .white], startPoint: .topLeading, endPoint: .bottomTrailing),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(1.5)
            }
        }
        .lyricsGlassID("lyrics.quick.sing", in: glassNamespace)
        .scaleEffect(x: scaleX, y: scaleY, anchor: scaleAnchor)
        .opacity(isActionable || isRecording ? 1 : 0.48)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.78), value: isExpanded)
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.76), value: isScrubbingVocal)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.74), value: overscrollStretch == 0)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { singCapsuleGlobalFrame = $0 }
        .modifier(LyricsQuickMicGestureModifier(
            isExpanded: isExpanded, isHoldEnabled: isHoldEnabled,
            onTap: { handleMicTap(availability: availability) },
            onScrubBegan: { beginMicVocalScrub(initialTranslationY: $0, globalLocationY: $1, startedExpanded: $2, availability: availability) },
            onScrubChanged: { updateMicVocalScrub(translationY: $0, globalLocationY: $1) },
            onScrubEnded: { endMicVocalScrub() },
            onHoldBegan: { beginHoldToSing() },
            onHoldDrag: { onInteraction?(); quickSing.updateHoldDrag(translationY: $0) },
            onHoldEnded: { endHoldToSing(isAvailable: isAvailable, availability: availability) }
        ))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityLabel(Text(isExpanded ? "sing_along_level_title" : "sing_along_title"))
        .accessibilityValue(Text(verbatim: "\(Int((level * 100).rounded()))%"))
        .accessibilityHint(Text("sing_along_hold_to_sing_hint"))
        .accessibilityAction { handleMicTap(availability: availability) }
        .accessibilityAdjustableAction { applyVocalLevel(currentVocalLevel + ($0 == .increment ? 0.1 : -0.1), rawUnclamped: nil) }
        .accessibilityAction(named: Text("sing_along_hold_to_sing")) { quickSing.beginHold(for: player, startLocked: true) }
        .accessibilityIdentifier(isExpanded ? "lyrics.quick.karaokeSlider" : "lyrics.quick.karaoke")
    }

    @ViewBuilder
    private func singControlIconOverlay(
        isExpanded: Bool,
        isActive: Bool,
        isRecording: Bool,
        level: Double,
        capsuleHeight: CGFloat
    ) -> some View {
        if isExpanded {
            let fillHeight = max(0, capsuleHeight * CGFloat(level))
            let muted = level <= 0.02
            ZStack(alignment: .bottom) {
                sliderBottomGlyph(muted: muted, darkInk: false)
                    .frame(height: 44)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                sliderBottomGlyph(muted: muted, darkInk: true)
                    .frame(height: 44)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .mask(alignment: .bottom) { Rectangle().frame(height: fillHeight) }
            }
            .allowsHitTesting(false)
        } else {
            LyricsSparkleMicIcon(
                isActive: isActive,
                isRecording: isRecording,
                foreground: foreground,
                accent: isRecording ? .mint : accent
            )
            .frame(width: 44, height: 44)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func sliderBottomGlyph(muted: Bool, darkInk: Bool) -> some View {
        let ink: Color = darkInk ? LyricsSparklePalette.obsidianGlyph : .white
        if muted {
            Image(systemName: "speaker.slash.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ink)
        } else {
            ZStack {
                Image(systemName: "mic.fill")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(ink)
                FourPointStarShape(innerRatio: 0.24)
                    .fill(darkInk ? LyricsSparklePalette.obsidianGlyph.opacity(0.82) : LyricsSparklePalette.champagneGlow)
                    .frame(width: 7.5, height: 7.5)
                    .offset(x: 9.5, y: -9)
            }
        }
    }

    private func beginHoldToSing() {
        onInteraction?()
        hideSliderTask?.cancel()
        withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) { showsVocalSlider = false }
        carouselControlEditing(true)
        quickSing.beginHold(for: player, startLocked: false)
    }

    private func endHoldToSing(isAvailable: Bool, availability: KaraokeSingAlongAvailability) {
        let wasBriefHold: Bool = switch quickSing.phase {
        case .starting(false): true
        case .singing(false, false): !KaraokeQuickSingPolicy.shouldSettleTake(duration: quickSing.elapsedSeconds)
        default: false
        }
        quickSing.endHold()
        carouselControlEditing(false)
        guard wasBriefHold else { return }
        switch KaraokeSingAlongPolicy.controlTap(
            isEnabled: singAlong.isEnabled, model: singAlong.modelStatus, availability: availability
        ) {
        case .toggle where isAvailable:
            if !singAlong.isEnabled { singAlong.setEnabled(true) }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) { showsVocalSlider = true }
            scheduleAutoCollapseSlider()
        case .confirmModelDownload:
            pendingPrompt = .modelDownload
        case .explain(.highFidelityOutput):
            pendingPrompt = .effectsOutput
        default:
            break
        }
    }

    private func handleMicTap(availability: KaraokeSingAlongAvailability) {
        onInteraction?()
        let action = NowPlayingLyricsQuickControlsPolicy.tapDecision(
            isQuickSingActive: quickSing.isCapturingOrStarting, isSingAlongEnabled: singAlong.isEnabled,
            isSliderExpanded: showsVocalSlider, model: singAlong.modelStatus,
            availability: availability, phase: singAlong.phase
        )
        switch action {
        case .finishQuickSing:
            PMHaptics.playbackModeToggled()
            quickSing.finish()
        case .confirmModelDownload:
            PMHaptics.playbackModeToggled()
            pendingPrompt = .modelDownload
        case .promptEffectsOutput:
            PMHaptics.playbackModeToggled()
            pendingPrompt = .effectsOutput
        case .retrySeparation:
            PMHaptics.playbackModeToggled()
            singAlong.retry()
            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) { showsVocalSlider = true }
            scheduleAutoCollapseSlider()
        case .presentUnavailable(let reason):
            presentStatusNote(KaraokeSingAlongText.message(reason))
        case .enableAndExpandSlider:
            PMHaptics.playbackModeToggled()
            singAlong.setEnabled(true)
            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) { showsVocalSlider = true }
            scheduleAutoCollapseSlider()
        case .expandSlider:
            PMHaptics.playbackModeToggled()
            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) { showsVocalSlider = true }
            scheduleAutoCollapseSlider()
        case .collapseAndDisable:
            PMHaptics.playbackModeToggled()
            hideSliderTask?.cancel()
            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) { showsVocalSlider = false }
            singAlong.setEnabled(false)
        }
    }

    private func beginMicVocalScrub(
        initialTranslationY: Double,
        globalLocationY: Double,
        startedExpanded: Bool,
        availability: KaraokeSingAlongAvailability
    ) -> Bool {
        onInteraction?()
        let decision = NowPlayingLyricsQuickControlsPolicy.scrubStartDecision(
            isSingAlongEnabled: singAlong.isEnabled, currentMix: singAlong.mix,
            initialTranslationY: initialTranslationY, model: singAlong.modelStatus, availability: availability
        )
        switch decision {
        case .beginScrub(let startLevel, let autoEnableImmediately):
            isScrubbingVocal = true
            scrubUsedExpandedTrack = startedExpanded
            dragStartVocal = startLevel
            lastEndpointDetent = nil
            carouselControlEditing(true)
            hideSliderTask?.cancel()
            if autoEnableImmediately && !singAlong.isEnabled {
                singAlong.setEnabled(true)
                singAlong.setMix(NowPlayingLyricsQuickControlsPolicy.vocalMix(forNormalizedLevel: startLevel, currentMix: singAlong.mix))
            }
            if !showsVocalSlider {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) { showsVocalSlider = true }
            }
            if startedExpanded {
                updateMicVocalScrub(translationY: initialTranslationY, globalLocationY: globalLocationY)
            }
            return true
        case .confirmModelDownload:
            PMHaptics.playbackModeToggled()
            pendingPrompt = .modelDownload
            return false
        case .promptEffectsOutput:
            PMHaptics.playbackModeToggled()
            pendingPrompt = .effectsOutput
            return false
        case .presentUnavailable(let reason):
            presentStatusNote(KaraokeSingAlongText.message(reason))
            return false
        }
    }

    private func updateMicVocalScrub(translationY: Double, globalLocationY: Double) {
        guard isScrubbingVocal else { return }
        onInteraction?()
        let unclamped: Double
        if scrubUsedExpandedTrack, singCapsuleGlobalFrame.height > 60 {
            let localY = globalLocationY - Double(singCapsuleGlobalFrame.minY)
            unclamped = NowPlayingLyricsQuickControlsPolicy.unclampedTrackLevel(
                locationY: localY,
                trackHeight: Double(singCapsuleGlobalFrame.height)
            )
        } else {
            unclamped = NowPlayingLyricsQuickControlsPolicy.unclampedDraggedVocalLevel(
                startingAt: dragStartVocal ?? currentVocalLevel,
                translationY: translationY,
                trackHeight: NowPlayingLyricsQuickControlsPolicy.expandedSliderHeight
            )
        }
        applyVocalLevel(min(1, max(0, unclamped)), rawUnclamped: unclamped)
    }

    private func endMicVocalScrub() {
        guard isScrubbingVocal || dragStartVocal != nil else { return }
        isScrubbingVocal = false
        scrubUsedExpandedTrack = false
        dragStartVocal = nil
        lastEndpointDetent = nil
        overscrollStretch = 0
        carouselControlEditing(false)
        scheduleAutoCollapseSlider()
    }

    private func applyVocalLevel(_ rawLevel: Double, rawUnclamped: Double?) {
        let clamped = rawLevel.isFinite ? min(1, max(0, rawLevel)) : currentVocalLevel
        let nextMix = NowPlayingLyricsQuickControlsPolicy.vocalMix(forNormalizedLevel: clamped, currentMix: singAlong.mix)
        if NowPlayingLyricsQuickControlsPolicy.shouldAutoEnableSingAlong(forNormalizedLevel: clamped), !singAlong.isEnabled {
            singAlong.setEnabled(true)
        }
        singAlong.setMix(nextMix)
        if let rawUnclamped {
            overscrollStretch = NowPlayingLyricsQuickControlsPolicy.rubberBandOverscroll(unclampedLevel: rawUnclamped)
        }
        if clamped <= 0.005 {
            if lastEndpointDetent != 0 { lastEndpointDetent = 0; PMHaptics.albumFlowDetent() }
        } else if clamped >= 0.995 {
            if lastEndpointDetent != 1 { lastEndpointDetent = 1; PMHaptics.albumFlowDetent() }
        } else {
            lastEndpointDetent = nil
        }
    }

    private func scheduleAutoCollapseSlider() {
        hideSliderTask?.cancel()
        hideSliderTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(3200))
            guard !Task.isCancelled, !isScrubbingVocal, dragStartVocal == nil else { return }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) { showsVocalSlider = false }
        }
    }

    private func presentStatusNote(_ message: String?) {
        guard let message, !message.isEmpty else { return }
        hideNoteTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) { statusNote = message }
        hideNoteTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { statusNote = nil }
        }
    }
}

// MARK: - Unified Mic Gesture (Tap / Morphing Vocal Scrub / Hold-to-Sing)

private struct LyricsQuickMicGestureModifier: ViewModifier {
    let isExpanded: Bool
    let isHoldEnabled: Bool
    let onTap: () -> Void
    let onScrubBegan: (Double, Double, Bool) -> Bool
    let onScrubChanged: (Double, Double) -> Void
    let onScrubEnded: () -> Void
    let onHoldBegan: () -> Void
    let onHoldDrag: (Double) -> Void
    let onHoldEnded: () -> Void

    private enum Mode { case idle, pressing, scrubbingVocal, holdingQuickSing, driftedAway }

    @GestureState private var isFingerDown = false
    @State private var mode: Mode = .idle
    @State private var startedExpanded = false
    @State private var holdTimerTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($isFingerDown) { _, state, _ in state = true }
                    .onChanged { value in
                        let dx = Double(value.translation.width)
                        let dy = Double(value.translation.height)
                        let globalY = Double(value.location.y)
                        if mode == .idle {
                            mode = .pressing
                            startedExpanded = isExpanded
                            if isHoldEnabled && !startedExpanded { scheduleHoldTimer() }
                        }
                        switch mode {
                        case .pressing:
                            let scrubThreshold: Double = startedExpanded ? 4 : 8
                            if abs(dy) >= scrubThreshold, abs(dy) >= abs(dx) {
                                holdTimerTask?.cancel()
                                holdTimerTask = nil
                                if onScrubBegan(dy, globalY, startedExpanded) {
                                    mode = .scrubbingVocal
                                    onScrubChanged(dy, globalY)
                                } else {
                                    mode = .driftedAway
                                }
                            } else if hypot(dx, dy) > KaraokeQuickSingPolicy.maxPreHoldDrift {
                                holdTimerTask?.cancel()
                                holdTimerTask = nil
                                mode = .driftedAway
                            }
                        case .scrubbingVocal:
                            onScrubChanged(dy, globalY)
                        case .holdingQuickSing:
                            onHoldDrag(dy)
                        case .idle, .driftedAway:
                            break
                        }
                    }
                    .onEnded { _ in finishTouch(wasCancelled: false) }
            )
            .onChange(of: isFingerDown) { _, down in
                if !down, mode != .idle { finishTouch(wasCancelled: true) }
            }
            .onDisappear {
                if mode != .idle { finishTouch(wasCancelled: true) }
                else { holdTimerTask?.cancel(); holdTimerTask = nil }
            }
    }

    private func scheduleHoldTimer() {
        holdTimerTask?.cancel()
        holdTimerTask = Task { @MainActor in
            try? await Task.sleep(for: KaraokeQuickSingPolicy.holdActivationDelay)
            guard !Task.isCancelled, mode == .pressing else { return }
            mode = .holdingQuickSing
            PMHaptics.playbackModeToggled()
            onHoldBegan()
        }
    }

    private func finishTouch(wasCancelled: Bool) {
        holdTimerTask?.cancel()
        holdTimerTask = nil
        let previous = mode
        mode = .idle
        startedExpanded = false
        switch previous {
        case .pressing: if !wasCancelled { onTap() }
        case .scrubbingVocal: onScrubEnded()
        case .holdingQuickSing: onHoldEnded()
        case .idle, .driftedAway: break
        }
    }
}

// MARK: - Native iOS 26 Liquid Glass Wrappers

private struct LyricsGlassContainerStack<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 12) {
                VStack(alignment: .trailing, spacing: 10) {
                    content()
                }
            }
        } else {
            VStack(alignment: .trailing, spacing: 10) {
                content()
            }
        }
    }
}

private enum LyricsNativeGlassStyle {
    case clearInteractive
    case regularTinted(Color)
    case regularNote
}

private struct LyricsNativeLiquidGlassModifier<S: InsettableShape>: ViewModifier {
    let style: LyricsNativeGlassStyle
    let shape: S

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            switch style {
            case .clearInteractive:
                content.glassEffect(.clear.interactive(), in: shape).contentShape(shape)
            case .regularTinted(let tint):
                content.glassEffect(.regular.tint(tint).interactive(), in: shape).contentShape(shape)
            case .regularNote:
                content.glassEffect(.regular, in: shape).contentShape(shape)
            }
        } else {
            content
                .background {
                    shape.fill(.ultraThinMaterial)
                    if case .regularTinted(let tint) = style { shape.fill(tint) }
                }
                .overlay { shape.strokeBorder(.white.opacity(0.24), lineWidth: 0.7) }
                .contentShape(shape)
        }
    }
}

private extension View {
    @ViewBuilder
    func lyricsGlassID(_ id: String, in namespace: Namespace.ID) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }
}

// MARK: - Dual-State Sparkle ("Bulinbulin") Mic Icon

private enum LyricsSparklePalette {
    static let champagneGlow = Color(red: 1.0, green: 0.94, blue: 0.76)
    static let warmWhite = Color(red: 1.0, green: 0.97, blue: 0.89)
    static let starIce = Color(red: 0.92, green: 0.97, blue: 1.0)
    static let obsidianGlyph = Color(red: 0.09, green: 0.10, blue: 0.15)
}

/// Sharp concave 4-point diamond star vector for crisp jewel-like sparkle glints.
private struct FourPointStarShape: Shape {
    var innerRatio: CGFloat = 0.24

    func path(in rect: CGRect) -> Path {
        let midX = rect.midX, midY = rect.midY
        let cx = rect.width * 0.5 * innerRatio, cy = rect.height * 0.5 * innerRatio
        var path = Path()
        path.move(to: CGPoint(x: midX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: midY), control: CGPoint(x: midX + cx, y: midY - cy))
        path.addQuadCurve(to: CGPoint(x: midX, y: rect.maxY), control: CGPoint(x: midX + cx, y: midY + cy))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: midY), control: CGPoint(x: midX - cx, y: midY + cy))
        path.addQuadCurve(to: CGPoint(x: midX, y: rect.minY), control: CGPoint(x: midX - cx, y: midY - cy))
        path.closeSubpath()
        return path
    }
}

private struct LyricsSparkleConstellation: View {
    let accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            stars(twinkle: false)
        } else {
            PhaseAnimator([false, true]) { twinkle in
                stars(twinkle: twinkle)
            } animation: { _ in
                .easeInOut(duration: 1.55)
            }
        }
    }

    private func stars(twinkle: Bool) -> some View {
        ZStack {
            FourPointStarShape(innerRatio: 0.22)
                .fill(LinearGradient(colors: [.white, LyricsSparklePalette.champagneGlow], startPoint: .top, endPoint: .bottom))
                .frame(width: 10, height: 10)
                .shadow(color: LyricsSparklePalette.champagneGlow.opacity(0.85), radius: 3)
                .scaleEffect(twinkle ? 1.16 : 0.82)
                .opacity(twinkle ? 1.0 : 0.72)
                .offset(x: 11.5, y: -11)

            FourPointStarShape(innerRatio: 0.25)
                .fill(LyricsSparklePalette.starIce)
                .frame(width: 6.5, height: 6.5)
                .shadow(color: accent.opacity(0.65), radius: 2.5)
                .scaleEffect(twinkle ? 0.76 : 1.18)
                .opacity(twinkle ? 0.60 : 0.96)
                .offset(x: -11, y: -8.5)

            FourPointStarShape(innerRatio: 0.26)
                .fill(.white)
                .frame(width: 5.5, height: 5.5)
                .shadow(color: LyricsSparklePalette.champagneGlow.opacity(0.75), radius: 2)
                .scaleEffect(twinkle ? 1.12 : 0.70)
                .opacity(twinkle ? 0.94 : 0.52)
                .offset(x: 10.5, y: 9.5)
        }
        .allowsHitTesting(false)
    }
}

private struct LyricsSparkleMicIcon: View {
    let isActive: Bool
    let isRecording: Bool
    let foreground: Color
    let accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if isActive {
                LyricsSparkleConstellation(accent: accent)
                Image(systemName: isRecording ? "mic.and.signal.meter.fill" : "mic.fill")
                    .font(.system(size: isRecording ? 17 : 18, weight: .bold))
                    .foregroundStyle(LinearGradient(colors: [.white, LyricsSparklePalette.warmWhite], startPoint: .top, endPoint: .bottom))
                    .shadow(color: .black.opacity(0.24), radius: 2.5, y: 0.8)
                    .transition(.scale(scale: 0.75).combined(with: .opacity))
            } else {
                Image(systemName: "mic")
                    .font(.system(size: 16.5, weight: .regular))
                    .foregroundStyle(foreground.opacity(0.92))
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                FourPointStarShape(innerRatio: 0.26)
                    .stroke(foreground.opacity(0.55), lineWidth: 0.9)
                    .frame(width: 6.5, height: 6.5)
                    .offset(x: 8.5, y: -8.5)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.74), value: isActive)
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.78), value: isRecording)
    }
}
#endif
