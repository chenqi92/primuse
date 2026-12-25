#if os(macOS)
import Foundation
import PrimuseKit
import SwiftUI

/// O(1) 沉浸歌词观察标识：替代整份 `[LyricLine]` 的 O(N) `hashValue`。
struct MacImmersiveLyricObservationIdentity: Hashable, Sendable {
    let songID: String?
    let lyricsRevision: UInt
    let lyricsCount: Int
    let firstLineID: String?
    let lastLineID: String?
    let isRenderingActive: Bool
    let isPlaying: Bool

    init(
        songID: String?,
        lyricsRevision: UInt,
        lyrics: [LyricLine],
        isRenderingActive: Bool,
        isPlaying: Bool
    ) {
        self.songID = songID
        self.lyricsRevision = lyricsRevision
        self.lyricsCount = lyrics.count
        self.firstLineID = lyrics.first?.id
        self.lastLineID = lyrics.last?.id
        self.isRenderingActive = isRenderingActive
        self.isPlaying = isPlaying
    }
}

/// 沉浸窗口可见性切换时的后台计时调度策略。
enum MacImmersiveVisibilityPowerAction: Equatable, Sendable {
    case cancelAllTasks
    case restartRestDriftOnly
    case scheduleChromeAndLowPower
    case waitForStageReady

    static func resolve(
        visible: Bool,
        isStageReady: Bool,
        isLowPower: Bool
    ) -> MacImmersiveVisibilityPowerAction {
        guard visible else { return .cancelAllTasks }
        if isLowPower { return .restartRestDriftOnly }
        return isStageReady ? .scheduleChromeAndLowPower : .waitForStageReady
    }
}

/// 避免同一次 Esc 按键同时命中永久 `.cancelAction` 兜底按钮与 `.onExitCommand` 造成双重触发。
@MainActor
final class MacImmersiveEscapeGate {
    private var lastHandledUptime: TimeInterval = -.infinity
    private let cooldown: TimeInterval

    init(cooldown: TimeInterval = 0.05) {
        self.cooldown = cooldown
    }

    func claim(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard now - lastHandledUptime >= cooldown else { return false }
        lastHandledUptime = now
        return true
    }
}

/// 隔离 `player.currentTime` 的沉浸进度行，供 5 种沉浸控制栏复用，
/// 防止显示控件时每 0.5 秒触发整个 `MacImmersivePlayerView` 舞台重算。
@MainActor
struct MacImmersiveProgressRow: View {
    enum Style {
        case stacked
        case inlineSpectrum(fontSize: CGFloat, spacing: CGFloat)
        case inlineShowcase(fontSize: CGFloat, spacing: CGFloat, minScrubberWidth: CGFloat)
    }

    let style: Style
    let accent: Color
    let ink: Color
    let onScrubbingChange: @MainActor (Bool) -> Void
    let onInteraction: @MainActor () -> Void

    @Environment(AudioPlayerService.self) private var player
    @State private var previewTime: TimeInterval?
    @State private var reportedScrubbing = false

    var body: some View {
        Group {
            switch style {
            case .stacked:
                VStack(spacing: 0) {
                    ProgressSlider(
                        value: player.currentTime,
                        total: player.duration,
                        interactionID: player.currentSong?.id,
                        fillTint: accent,
                        onPreview: { value in
                            previewTime = value
                            updateScrubbing(value != nil)
                            onInteraction()
                        },
                        onSeek: { target in
                            previewTime = nil
                            updateScrubbing(false)
                            onInteraction()
                            player.seek(to: target)
                        }
                    )
                    HStack {
                        Text((previewTime ?? player.currentTime).formattedDuration)
                        Spacer()
                        Text(player.duration.formattedDuration)
                    }
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(ink.opacity(0.45))
                }
            case .inlineSpectrum(let fontSize, let spacing):
                HStack(spacing: spacing) {
                    Text((previewTime ?? player.currentTime).formattedDuration)
                        .font(.system(size: fontSize, design: .monospaced))
                        .foregroundStyle(ink.opacity(0.48))
                    MacImmersiveScrubber(
                        accent: accent,
                        ink: ink,
                        onPreview: { value in
                            previewTime = value
                            updateScrubbing(value != nil)
                            onInteraction()
                        },
                        onSeek: { fraction in
                            previewTime = nil
                            updateScrubbing(false)
                            onInteraction()
                            player.seek(to: fraction * player.duration)
                        }
                    )
                    Text(player.duration.formattedDuration)
                        .font(.system(size: fontSize, design: .monospaced))
                        .foregroundStyle(ink.opacity(0.48))
                }
            case .inlineShowcase(let fontSize, let spacing, let minScrubberWidth):
                HStack(spacing: spacing) {
                    Text((previewTime ?? player.currentTime).formattedDuration)
                        .font(.system(size: fontSize, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(ink.opacity(0.52))
                    MacImmersiveScrubber(
                        accent: accent,
                        ink: ink,
                        onPreview: { value in
                            previewTime = value
                            updateScrubbing(value != nil)
                            onInteraction()
                        },
                        onSeek: { fraction in
                            previewTime = nil
                            updateScrubbing(false)
                            onInteraction()
                            player.seek(to: fraction * player.duration)
                        }
                    )
                    .frame(minWidth: minScrubberWidth)
                    Text(player.duration.formattedDuration)
                        .font(.system(size: fontSize, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(ink.opacity(0.52))
                }
            }
        }
        .onChange(of: player.currentSong?.id) { _, _ in
            previewTime = nil
            updateScrubbing(false)
        }
        .onDisappear {
            previewTime = nil
            updateScrubbing(false)
        }
    }

    private func updateScrubbing(_ scrubbing: Bool) {
        guard reportedScrubbing != scrubbing else { return }
        reportedScrubbing = scrubbing
        onScrubbingChange(scrubbing)
    }
}

/// 可点击 / 拖动定位的进度条。松手时把 0...1 比例回调出去做 seek。
@MainActor
struct MacImmersiveScrubber: View {
    let accent: Color
    /// 轨道与滑块描边的颜色：浅色画面上换成深色墨，不然白轨道看不见。
    var ink: Color = ImmersiveStagePalette.text
    var onPreview: (@MainActor (TimeInterval?) -> Void)? = nil
    let onSeek: @MainActor (Double) -> Void

    @Environment(AudioPlayerService.self) private var player
    @State private var dragFraction: Double?

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let fraction = dragFraction ?? playbackFraction
            let fillWidth = width * fraction

            ZStack(alignment: .leading) {
                Capsule().fill(ink.opacity(0.18)).frame(height: 4)
                Capsule().fill(accent).frame(width: max(4, fillWidth), height: 4)
                Circle()
                    .fill(.white)
                    .overlay { Circle().strokeBorder(ink.opacity(0.22), lineWidth: 0.75) }
                    .frame(width: 12, height: 12)
                    .shadow(color: accent.opacity(0.4), radius: 6)
                    .offset(x: min(max(0, fillWidth - 6), width - 12))
            }
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let next = min(1, max(0, value.location.x / width))
                        dragFraction = next
                        onPreview?(next * player.duration)
                    }
                    .onEnded { value in
                        let fraction = min(1, max(0, value.location.x / width))
                        dragFraction = nil
                        onPreview?(nil)
                        onSeek(fraction)
                    }
            )
        }
        .frame(height: 16)
        .allowsHitTesting(player.duration > 0)
        .onChange(of: player.currentSong?.id) { _, _ in
            if dragFraction != nil {
                dragFraction = nil
                onPreview?(nil)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("desktop_lyrics_island_progress"))
        .accessibilityValue(Text(verbatim: "\(player.currentTime.formattedDuration) / \(player.duration.formattedDuration)"))
        .accessibilityAdjustableAction { direction in
            guard player.duration > 0 else { return }
            let delta: TimeInterval = direction == .increment ? 10 : -10
            let target = min(player.duration, max(0, player.currentTime + delta))
            onSeek(target / player.duration)
        }
    }

    private var playbackFraction: Double {
        guard player.duration > 0 else { return 0 }
        return min(1, max(0, player.currentTime / player.duration))
    }
}

/// 仅在暂停且沉浸舞台可见时挂载，监听拖动进度条或方向键跳转引起的 `currentTime` 变化以刷新歌词。
@MainActor
struct MacImmersivePausedLyricObserver: View {
    @Environment(AudioPlayerService.self) private var player
    let onTimeChange: @MainActor () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: player.currentTime) { _, _ in
                onTimeChange()
            }
    }
}

/// 封面流两侧跟着播放队列走。只在这一层读队列的几个修订号，队列变了才叫一次刷新，
/// 沉浸页本身不因为队列里的每次改动重算。
@MainActor
struct MacImmersiveQueueObserver: View {
    @Environment(AudioPlayerService.self) private var player
    let onChange: @MainActor () -> Void

    private var revision: [Int] {
        [
            player.queueGeneration,
            player.queueEntries.count,
            player.currentIndex,
            player.shuffleEnabled ? 1 : 0,
            player.shufflePosition,
        ]
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: revision) { _, _ in onChange() }
    }
}

/// Scopes the large library array observation to an inert zero-size child.
/// Metadata-only publications no longer invalidate the full immersive root.
@MainActor
struct MacImmersiveLibraryCountObserver: View {
    @Environment(MusicLibrary.self) private var library
    let onCountChange: @MainActor () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: libraryCountToken) { _, _ in onCountChange() }
    }

    /// 曲库首数变了就变:目录可读时跟目录的成员修订号,否则用曲库总首数。
    private var libraryCountToken: String {
        if let host = library.catalogHost, host.revisions.isReadable {
            return "catalog-\(host.revisions.membership)"
        }
        return "count-\(library.totalSongCount)"
    }
}
#endif
