#if os(macOS)
import SwiftUI
import PrimuseKit

struct MacMiniWordLyricLine: View {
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
            activeStyle: lyricsColors.style(
                defaultColor: .primary,
                isActive: isActive,
                opacity: isActive ? 1 : 0.72,
                layoutDirection: layoutDirection
            ),
            inactiveColor: .secondary.opacity(isActive ? 0.55 : 0.42),
            writingDirection: writingDirection,
            timeAt: { date in player.interpolatedTime(at: date) },
            fixedTime: Self.resolvedFixedTime(
                isActive: isActive,
                isPlaying: player.isPlaying,
                currentTime: { player.currentTime }
            ),
            isPlaybackActive: isActive && player.isPlaying,
            isAnimationEnabled: isActive,
            isolatesAnimatedProgressFromLayout: true,
            deactivationTime: line.voice == .secondary ? line.endTime : nil
        )
    }

    static func resolvedFixedTime(
        isActive: Bool,
        isPlaying: Bool,
        currentTime: () -> TimeInterval
    ) -> TimeInterval? {
        guard isActive, !isPlaying else { return nil }
        return currentTime()
    }
}

struct MacMiniBackgroundLyricLine: View {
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
                .foregroundStyle(lyricsColors.style(
                    defaultColor: isActive ? .primary : .secondary,
                    isActive: isActive,
                    layoutDirection: layoutDirection
                ))
                .opacity(isActive ? 1 : 0.55)
                .multilineTextAlignment(.center)
                .environment(\.layoutDirection, layoutDirection)
        }
    }
}

struct MacMiniPlayerTimeObserver: View {
    @Environment(AudioPlayerService.self) private var player
    let onTimeChange: (TimeInterval) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: player.currentTime) { _, time in onTimeChange(time) }
    }
}

struct MacMiniPlayerProgress: View {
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
                    MacMiniScrubberLine(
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
private struct MacMiniScrubberLine: View {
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

extension MacMiniPlayerView {
    static func isLyricsPipelineActive(bottomMode: BottomMode, isLiveRadio: Bool) -> Bool {
        bottomMode == .lyrics && !isLiveRadio
    }
}

struct MacMiniAmbientBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    let accentColor: Color
    let darkAccent: Color
    let ambientStrength: Double

    var body: some View {
        PMColor.bgDeep
            .overlay(
                LinearGradient(
                    colors: [
                        accentColor.opacity((colorScheme == .dark ? 0.28 : 0.18) * ambientStrength),
                        .clear,
                        darkAccent.opacity((colorScheme == .dark ? 0.22 : 0.12) * ambientStrength),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
    }
}

struct MacMiniQueueEmptyState: View {
    var body: some View {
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
}
#endif
