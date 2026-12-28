import PrimuseKit
import SwiftUI

enum NowPlayingLyricsQuickControlsPolicy {
    static let sliderHeight: Double = 152

    /// 将垂直滑块比例（0 = 0% 纯伴奏，1 = 100% 原唱）映射为伴唱混音。
    static func vocalMix(
        forNormalizedLevel level: Double,
        currentMix: KaraokeSingAlongMix
    ) -> KaraokeSingAlongMix {
        let clamped = level.isFinite ? min(1, max(0, level)) : currentMix.vocal
        return KaraokeSingAlongMix(vocal: clamped, backing: currentMix.backing)
    }

    /// 根据垂直拖动位移计算新的人声比例（向上拖增加人声，向下拖降低人声）。
    static func draggedVocalLevel(
        startingAt startLevel: Double,
        translationY: Double,
        trackHeight: Double = sliderHeight
    ) -> Double {
        let safeStart = startLevel.isFinite ? min(1, max(0, startLevel)) : 1
        let height = max(1, trackHeight)
        return min(1, max(0, safeStart - translationY / height))
    }

    static func shouldAutoEnableSingAlong(forNormalizedLevel level: Double) -> Bool {
        level.isFinite && level < 0.99
    }

    struct TranslationToggleOutcome: Equatable, Sendable {
        let isEnabled: Bool
        let showsBundled: Bool
        let requestsSystemPreparation: Bool
    }

    /// 歌词页「翻译气泡」轻点切换：当前显示任意译文（机翻或自带译文）时关闭；未显示时开启并授权系统翻译准备。
    static func nextTranslationState(
        isEnabled: Bool,
        showsBundled: Bool,
        hasBundledTranslation: Bool
    ) -> TranslationToggleOutcome {
        let currentlyShowing = isEnabled || (hasBundledTranslation && showsBundled)
        if currentlyShowing {
            return TranslationToggleOutcome(
                isEnabled: false,
                showsBundled: hasBundledTranslation ? false : showsBundled,
                requestsSystemPreparation: false
            )
        }
        return TranslationToggleOutcome(
            isEnabled: true,
            showsBundled: true,
            requestsSystemPreparation: true
        )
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
                    .background(.ultraThinMaterial, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("transcript_read_fullscreen"))
            .modifier(NowPlayingControlDragCancellation())
        }
    }
}

#if os(iOS)
extension View {
    func nowPlayingLyricsQuickControlsOverlay(
        isVisible: Bool,
        hasBundledTranslation: Bool,
        foreground: Color,
        accent: Color,
        trailingPadding: CGFloat = 14,
        bottomPadding: CGFloat = 16,
        onInteraction: (() -> Void)? = nil
    ) -> some View {
        overlay(alignment: .bottomTrailing) {
            if isVisible {
                NowPlayingLyricsQuickControls(
                    hasBundledTranslation: hasBundledTranslation,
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

/// 歌词界面浮动快捷控件：对话气泡翻译开关 + 带小星星麦克风（轻点/上下滑动实时调节人声音量）。
struct NowPlayingLyricsQuickControls: View {
    let hasBundledTranslation: Bool
    let foreground: Color
    let accent: Color
    var onInteraction: (() -> Void)? = nil

    @Environment(AudioPlayerService.self) private var player
    @Environment(\.nowPlayingCarouselControlEditing) private var carouselControlEditing

    @State private var showsVocalSlider = false
    @State private var dragStartVocal: Double?
    @State private var unavailableNote: String?
    @State private var hideSliderTask: Task<Void, Never>?
    @State private var hideNoteTask: Task<Void, Never>?

    private var singAlong: KaraokeSingAlong { .shared }
    private var translation: LyricsTranslationSettingsStore { .shared }

    private var isTranslationActive: Bool {
        translation.isEnabled || (hasBundledTranslation && translation.showsBundledTranslations)
    }

    private var currentVocalLevel: Double {
        singAlong.isEnabled ? singAlong.mix.vocal : 1.0
    }

    var body: some View {
        let availability = KaraokeSingAlong.availability(of: player)
        let isKaraokeAvailable = !availability.keepsOriginalVocal
        VStack(alignment: .trailing, spacing: 10) {
            if let unavailableNote {
                Text(verbatim: unavailableNote)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(foreground)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }

            if showsVocalSlider && isKaraokeAvailable {
                verticalVocalSlider
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottom)))
            }

            VStack(spacing: 10) {
                karaokeStarMicButton(availability: availability, isAvailable: isKaraokeAvailable)
                translationBubbleButton
            }
        }
        .modifier(NowPlayingControlDragCancellation())
        .onDisappear {
            hideSliderTask?.cancel()
            hideNoteTask?.cancel()
            if dragStartVocal != nil {
                dragStartVocal = nil
                carouselControlEditing(false)
            }
        }
    }

    // MARK: - Karaoke Star-Mic + Vertical Vocal Slider

    private func karaokeStarMicButton(
        availability: KaraokeSingAlongAvailability,
        isAvailable: Bool
    ) -> some View {
        let isActive = singAlong.isEnabled && isAvailable
        return Button {
            onInteraction?()
            guard isAvailable else {
                presentUnavailableNote(KaraokeSingAlongText.message(availability))
                return
            }
            PMHaptics.playbackModeToggled()
            if !singAlong.isEnabled {
                singAlong.setEnabled(true)
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                    showsVocalSlider = true
                }
                scheduleAutoCollapseSlider()
            } else if showsVocalSlider {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                    showsVocalSlider = false
                }
                singAlong.setEnabled(false)
            } else {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                    showsVocalSlider = true
                }
                scheduleAutoCollapseSlider()
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "music.mic")
                    .font(.system(size: 16, weight: .semibold))
                Image(systemName: "sparkle")
                    .font(.system(size: 8.5, weight: .bold))
                    .offset(x: 4, y: -4)
            }
            .foregroundStyle(isActive ? accent : foreground)
            .frame(width: 40, height: 40)
            .background(.ultraThinMaterial, in: Circle())
            .overlay {
                if isActive {
                    Circle().strokeBorder(accent.opacity(0.65), lineWidth: 1.2)
                }
            }
            .opacity(isAvailable ? 1 : 0.45)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            DragGesture(minimumDistance: 8)
                .onChanged { value in
                    guard isAvailable else { return }
                    guard abs(value.translation.height) >= abs(value.translation.width) else { return }
                    onInteraction?()
                    if dragStartVocal == nil {
                        dragStartVocal = currentVocalLevel
                        carouselControlEditing(true)
                        hideSliderTask?.cancel()
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                            showsVocalSlider = true
                        }
                    }
                    let nextLevel = NowPlayingLyricsQuickControlsPolicy.draggedVocalLevel(
                        startingAt: dragStartVocal ?? currentVocalLevel,
                        translationY: value.translation.height
                    )
                    applyVocalLevel(nextLevel)
                }
                .onEnded { _ in
                    guard dragStartVocal != nil else { return }
                    dragStartVocal = nil
                    carouselControlEditing(false)
                    scheduleAutoCollapseSlider()
                }
        )
        .accessibilityLabel(Text("sing_along_title"))
        .accessibilityValue(Text(verbatim: "\(Int((currentVocalLevel * 100).rounded()))%"))
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier("lyrics.quick.karaoke")
    }

    private var verticalVocalSlider: some View {
        let level = currentVocalLevel
        let trackHeight = CGFloat(NowPlayingLyricsQuickControlsPolicy.sliderHeight)
        return VStack(spacing: 6) {
            Text(verbatim: "\(Int((level * 100).rounded()))%")
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(foreground)
                .lineLimit(1)

            GeometryReader { geo in
                let height = max(1, geo.size.height)
                let fillHeight = height * CGFloat(level)
                ZStack(alignment: .bottom) {
                    Capsule()
                        .fill(foreground.opacity(0.18))
                    Capsule()
                        .fill(accent)
                        .frame(height: max(6, fillHeight))
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            onInteraction?()
                            if dragStartVocal == nil {
                                dragStartVocal = currentVocalLevel
                                carouselControlEditing(true)
                                hideSliderTask?.cancel()
                            }
                            let normalized = 1.0 - Double(value.location.y / height)
                            applyVocalLevel(normalized)
                        }
                        .onEnded { _ in
                            dragStartVocal = nil
                            carouselControlEditing(false)
                            scheduleAutoCollapseSlider()
                        }
                )
            }
            .frame(width: 12, height: trackHeight)

            Image(systemName: level <= 0.02 ? "speaker.slash.fill" : "music.mic")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(foreground.opacity(0.85))
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .frame(width: 40)
        .background(.ultraThinMaterial, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("sing_along_level_title"))
        .accessibilityValue(Text(verbatim: "\(Int((level * 100).rounded()))%"))
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.1 : -0.1
            applyVocalLevel(currentVocalLevel + step)
        }
        .accessibilityIdentifier("lyrics.quick.karaokeSlider")
    }

    private func applyVocalLevel(_ rawLevel: Double) {
        let clamped = rawLevel.isFinite ? min(1, max(0, rawLevel)) : currentVocalLevel
        let nextMix = NowPlayingLyricsQuickControlsPolicy.vocalMix(
            forNormalizedLevel: clamped,
            currentMix: singAlong.mix
        )
        if NowPlayingLyricsQuickControlsPolicy.shouldAutoEnableSingAlong(forNormalizedLevel: clamped),
           !singAlong.isEnabled {
            singAlong.setEnabled(true)
        }
        singAlong.setMix(nextMix)
    }

    private func scheduleAutoCollapseSlider() {
        hideSliderTask?.cancel()
        hideSliderTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, dragStartVocal == nil else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                showsVocalSlider = false
            }
        }
    }

    private func presentUnavailableNote(_ message: String?) {
        guard let message, !message.isEmpty else { return }
        hideNoteTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) {
            unavailableNote = message
        }
        hideNoteTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                unavailableNote = nil
            }
        }
    }

    // MARK: - Translation Dialogue Bubble

    private var translationBubbleButton: some View {
        let active = isTranslationActive
        return Button {
            onInteraction?()
            PMHaptics.playbackModeToggled()
            let next = NowPlayingLyricsQuickControlsPolicy.nextTranslationState(
                isEnabled: translation.isEnabled,
                showsBundled: translation.showsBundledTranslations,
                hasBundledTranslation: hasBundledTranslation
            )
            if next.requestsSystemPreparation {
                translation.requestSystemTranslationPreparation()
            }
            translation.isEnabled = next.isEnabled
            if translation.showsBundledTranslations != next.showsBundled {
                translation.showsBundledTranslations = next.showsBundled
            }
        } label: {
            Image(systemName: active ? "bubble.left.and.text.bubble.right.fill" : "bubble.left.and.text.bubble.right")
                .font(.system(size: 15.5, weight: .semibold))
                .foregroundStyle(active ? accent : foreground)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .overlay {
                    if active {
                        Circle().strokeBorder(accent.opacity(0.65), lineWidth: 1.2)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            ForEach(LyricsTranslationSettingsStore.availableTargetLanguages, id: \.code) { item in
                Button {
                    onInteraction?()
                    translation.targetLanguageCode = item.code
                    translation.requestSystemTranslationPreparation()
                    translation.isEnabled = true
                } label: {
                    if translation.targetLanguageCode == item.code {
                        Label(LocalizedStringKey(item.displayKey), systemImage: "checkmark")
                    } else {
                        Text(LocalizedStringKey(item.displayKey))
                    }
                }
            }
        }
        .accessibilityLabel(Text("lyrics_translation_section"))
        .accessibilityValue(Text(active ? "a11y_value_on" : "a11y_value_off"))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("lyrics.quick.translation")
    }
}
#endif
