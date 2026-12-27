import Foundation

/// Pure policy for deciding whether high-frequency Now Playing visuals may run.
/// Audio playback and its background bookkeeping are deliberately outside this policy.
public struct NowPlayingVisualActivityPolicy: Equatable, Sendable {
    public let isSceneActive: Bool
    public let isPlaying: Bool
    public let usesRealtimeSpectrum: Bool
    public let reduceMotion: Bool

    public init(
        isSceneActive: Bool,
        isPlaying: Bool,
        usesRealtimeSpectrum: Bool,
        reduceMotion: Bool
    ) {
        self.isSceneActive = isSceneActive
        self.isPlaying = isPlaying
        self.usesRealtimeSpectrum = usesRealtimeSpectrum
        self.reduceMotion = reduceMotion
    }

    public var shouldRunVisualizer: Bool {
        isSceneActive && isPlaying && usesRealtimeSpectrum
    }

    public var shouldRunStageClock: Bool {
        isSceneActive && isPlaying
    }

    public var shouldAnimateStage: Bool {
        shouldRunStageClock && !reduceMotion
    }

    public var shouldPollLyrics: Bool {
        isSceneActive && isPlaying
    }

    public var shouldRunWordTimeline: Bool {
        shouldPollLyrics && !reduceMotion
    }
}

/// 歌词滚动与行预览的前后台衔接策略（REQ-533 / MSG-211）：
/// - 前台与过渡态（`.active`、App Switcher / 控制中心 / 锁屏解锁与切回过渡的 `.inactive`）保持实时滚动与逐字扫光；
/// - 真正退入 `.background` 且仍在播放音频时，关闭帧率级渲染时钟，仅按下一句/间奏边界定时静默对齐当前行，
///   并在 `willEnterForeground` 首帧同步无动画归位，避免切回或解锁时先看到旧歌词再跳变。
public enum NowPlayingLyricsBackgroundSyncPolicy {
    public static func isSceneActiveForLyrics(
        isSceneForeground: Bool,
        isPlayerDormant: Bool
    ) -> Bool {
        isSceneForeground && !isPlayerDormant
    }

    public static func shouldTrackLinesInBackground(
        isLyricsSceneActive: Bool,
        isFollowingPlayback: Bool,
        isPlaying: Bool,
        hasSynchronizedLyrics: Bool
    ) -> Bool {
        !isLyricsSceneActive && isFollowingPlayback && isPlaying && hasSynchronizedLyrics
    }

    /// 计算后台播放时距离下一次行或间奏目标变化的睡眠秒数；已到曲末无后续变化时返回 `nil`。
    public static func nextBackgroundWakeDelay(
        in lyrics: [LyricLine],
        at playbackTime: TimeInterval,
        lookahead: TimeInterval,
        showsInterludes: Bool = true,
        playbackRate: Double = 1.0,
        minimumDelay: TimeInterval = 0.25
    ) -> TimeInterval? {
        guard playbackTime.isFinite, !lyrics.isEmpty else { return nil }
        let effectiveLookahead = max(0, lookahead)
        let targetTime = playbackTime + effectiveLookahead
        let tolerance = LyricPlaybackPositionPolicy.sameRowTolerance

        var earliestTarget: TimeInterval?
        func consider(_ candidate: TimeInterval) {
            guard candidate.isFinite, candidate > targetTime + tolerance else { return }
            if let current = earliestTarget {
                if candidate < current { earliestTarget = candidate }
            } else {
                earliestTarget = candidate
            }
        }

        for line in lyrics where line.isSynchronized {
            if line.timestamp > targetTime + tolerance {
                consider(line.timestamp)
                break
            }
        }

        if showsInterludes {
            if let activeIndex = LyricPlaybackPositionPolicy.activeLineIndex(
                in: lyrics,
                at: playbackTime,
                lookahead: effectiveLookahead
            ) {
                if let window = LyricPlaybackPositionPolicy.interludeWindow(afterLine: activeIndex, in: lyrics) {
                    consider(window.activation)
                    consider(window.nextLineStart)
                }
            } else if let intro = LyricPlaybackPositionPolicy.introWindow(in: lyrics) {
                consider(intro.activation)
                consider(intro.nextLineStart)
            }
        }

        guard let nextTarget = earliestTarget else { return nil }
        let rate = playbackRate.isFinite && playbackRate > 0 ? max(playbackRate, 0.25) : 1.0
        let wallWait = (nextTarget - targetTime) / rate + 0.02
        return max(minimumDelay, wallWait)
    }
}

/// Controls the decorative, cover-driven color field used by the standard
/// Now Playing screen. It is deliberately separate from playback so a paused,
/// hidden, or thermally constrained app never keeps a decorative timeline
/// alive. Low Power Mode only slows it down (`PlayerBackdropPowerPolicy`).
public struct NowPlayingAmbientMotionPolicy: Equatable, Sendable {
    public let hasArtworkPalette: Bool
    public let isAmbientVisible: Bool
    public let isVisible: Bool
    public let isSceneActive: Bool
    public let isPlaying: Bool
    public let reduceMotion: Bool
    public let isLowPowerModeEnabled: Bool
    public let thermalCondition: ArtworkThermalCondition
    public let paletteVibrancy: Double

    public init(
        hasArtworkPalette: Bool,
        isAmbientVisible: Bool,
        isVisible: Bool,
        isSceneActive: Bool,
        isPlaying: Bool,
        reduceMotion: Bool,
        isLowPowerModeEnabled: Bool,
        thermalCondition: ArtworkThermalCondition,
        paletteVibrancy: Double
    ) {
        self.hasArtworkPalette = hasArtworkPalette
        self.isAmbientVisible = isAmbientVisible
        self.isVisible = isVisible
        self.isSceneActive = isSceneActive
        self.isPlaying = isPlaying
        self.reduceMotion = reduceMotion
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        self.thermalCondition = thermalCondition
        self.paletteVibrancy = min(max(paletteVibrancy, 0), 1)
    }

    public var shouldAnimate: Bool {
        hasArtworkPalette
            && isAmbientVisible
            && isVisible
            && isSceneActive
            && isPlaying
            && !reduceMotion
            && powerCondition.permitsAnimation
    }

    /// The field moves slowly enough that 8–12 updates per second remain
    /// visually continuous while avoiding another display-rate render loop.
    public var minimumInterval: TimeInterval? {
        guard shouldAnimate else { return nil }
        return powerCondition == .fair ? 1.0 / 8.0 : 1.0 / 12.0
    }

    private var powerCondition: ArtworkThermalCondition {
        PlayerBackdropPowerPolicy.condition(thermal: thermalCondition, isLowPowerModeEnabled: isLowPowerModeEnabled)
    }

    public var cycleDuration: TimeInterval {
        30 - 6 * paletteVibrancy
    }

    /// Normalized center displacement. Muted covers stay almost still while
    /// vivid palettes can travel up to roughly 3.4% of the viewport.
    public var motionAmplitude: Double {
        guard hasArtworkPalette, isAmbientVisible, !reduceMotion else { return 0 }
        return 0.018 + 0.016 * paletteVibrancy
    }
}

public struct NowPlayingAmbientDarkOverlay: Equatable, Sendable {
    public let topOpacity: Double
    public let middleOpacity: Double
    public let bottomOpacity: Double

    public init(topOpacity: Double, middleOpacity: Double, bottomOpacity: Double) {
        self.topOpacity = topOpacity
        self.middleOpacity = middleOpacity
        self.bottomOpacity = bottomOpacity
    }
}

/// Keeps white player chrome legible over the brightest possible overlap of
/// the two artwork-driven color fields. The estimate is intentionally
/// conservative: both fields are treated as if their brightest centers meet.
public enum NowPlayingAmbientLegibilityPolicy {
    public static func darkOverlay(
        paletteLuminance: Double,
        primaryOpacity: Double,
        secondaryOpacity: Double,
        usesIncreasedContrast: Bool
    ) -> NowPlayingAmbientDarkOverlay {
        let luminance = clamp(paletteLuminance)
        let primary = clamp(primaryOpacity)
        let secondary = clamp(secondaryOpacity)
        let baseLuminance = 0.012
        let afterPrimary = baseLuminance * (1 - primary) + luminance * primary
        let estimatedFieldLuminance = afterPrimary * (1 - secondary) + luminance * secondary
        // Secondary labels use 72%-opaque white. Keeping the field at or
        // below these bounds preserves at least 4.5:1 contrast in the normal
        // mode and gives Increased Contrast a visibly stronger margin.
        let targetLuminance = usesIncreasedContrast ? 0.06 : 0.125
        let requiredOpacity = estimatedFieldLuminance > targetLuminance
            ? 1 - targetLuminance / estimatedFieldLuminance
            : 0

        let floors = usesIncreasedContrast
            ? (top: 0.32, middle: 0.38, bottom: 0.46)
            : (top: 0.18, middle: 0.22, bottom: 0.28)
        return NowPlayingAmbientDarkOverlay(
            topOpacity: max(floors.top, requiredOpacity),
            middleOpacity: max(floors.middle, requiredOpacity),
            bottomOpacity: max(floors.bottom, requiredOpacity)
        )
    }

    private static func clamp(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}

/// 浅色播放页背景几层的浓淡:两团封面色的不透明度,和压在上面那层白色的上下两端。
public struct NowPlayingLightAmbientLevels: Equatable, Sendable {
    public let primaryOpacity: Double
    public let secondaryOpacity: Double
    public let overlayTopOpacity: Double
    public let overlayBottomOpacity: Double

    public init(
        primaryOpacity: Double,
        secondaryOpacity: Double,
        overlayTopOpacity: Double,
        overlayBottomOpacity: Double
    ) {
        self.primaryOpacity = primaryOpacity
        self.secondaryOpacity = secondaryOpacity
        self.overlayTopOpacity = overlayTopOpacity
        self.overlayBottomOpacity = overlayBottomOpacity
    }

    func interpolated(to end: NowPlayingLightAmbientLevels, progress: Double) -> NowPlayingLightAmbientLevels {
        let t = min(max(progress, 0), 1)
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * t }
        return NowPlayingLightAmbientLevels(
            primaryOpacity: mix(primaryOpacity, end.primaryOpacity),
            secondaryOpacity: mix(secondaryOpacity, end.secondaryOpacity),
            overlayTopOpacity: mix(overlayTopOpacity, end.overlayTopOpacity),
            overlayBottomOpacity: mix(overlayBottomOpacity, end.overlayBottomOpacity)
        )
    }
}

/// 浅色播放页的「氛围强度」调过默认值以后,背景往封面颜色上靠到多浓(#69)。
///
/// 默认值以下照旧;往上走时封面色加浓、白色罩层变薄,拉满时接近封面本身的颜色。
/// 浅色外观的字是深色的,封面色太深时背景不能跟着变深:估算有字的地方最暗能到多少,
/// 加浓到那里还压得住深色字为止,而且不会比默认强度时更暗。
///
/// 估算按画法里几团颜色的摆位来:主色在左上、副色在右下、暗色在中间,各自从中心往外淡。
/// 歌名、歌词所在的那一片最多吃到主色的八成、副色的不到一半、暗色的四分之三;
/// 都按中心叠在一起算的话,偏红偏深的封面一点都加不浓,滑杆往上拉看不出变化。
public enum NowPlayingLightAmbientPolicy {
    /// 背景底色(0.94 的浅灰)在 sRGB 编码下的亮度。
    static let baseLuma = 0.945
    /// 中间那团暗色是主色压暗到 0.65 的版本,不透明度是第二团的 0.42 倍(和画法一致)。
    static let darkFieldBrightness = 0.65
    static let darkFieldOpacityRatio = 0.42
    /// 有字的那一片最多吃到的比例(主色、副色、暗色)。
    static let primaryReach = 0.8
    static let secondaryReach = 0.45
    static let darkFieldReach = 0.75

    /// - Parameters:
    ///   - atDefault: 默认强度下这几层的取值。
    ///   - vivid: 拉满时想要的取值。
    ///   - strength: 用户设的强度(0…1)。
    ///   - defaultStrength: 默认强度。
    ///   - primaryLuma: 主色在 sRGB 编码下的亮度(0…1)。
    ///   - secondaryLuma: 副色在 sRGB 编码下的亮度(0…1)。
    ///   - usesIncreasedContrast: 「增强对比度」打开时下限更高。
    public static func levels(
        atDefault: NowPlayingLightAmbientLevels,
        vivid: NowPlayingLightAmbientLevels,
        strength: Double,
        defaultStrength: Double,
        primaryLuma: Double,
        secondaryLuma: Double,
        usesIncreasedContrast: Bool
    ) -> NowPlayingLightAmbientLevels {
        guard strength > defaultStrength, defaultStrength < 1 else { return atDefault }
        let progress = min((strength - defaultStrength) / (1 - defaultStrength), 1)
        let lumas = (primary: min(max(primaryLuma, 0), 1), secondary: min(max(secondaryLuma, 0), 1))
        let floor = min(
            minimumLuma(usesIncreasedContrast: usesIncreasedContrast),
            darkestLuma(atDefault, primaryLuma: lumas.primary, secondaryLuma: lumas.secondary)
        )
        let full = atDefault.interpolated(to: vivid, progress: progress)
        if darkestLuma(full, primaryLuma: lumas.primary, secondaryLuma: lumas.secondary) >= floor { return full }

        // 最暗处随加浓的程度单调变暗,二分找出刚好压得住的那一档。
        var low = 0.0
        var high = 1.0
        for _ in 0..<24 {
            let middle = (low + high) / 2
            let candidate = atDefault.interpolated(to: vivid, progress: progress * middle)
            if darkestLuma(candidate, primaryLuma: lumas.primary, secondaryLuma: lumas.secondary) >= floor {
                low = middle
            } else {
                high = middle
            }
        }
        return atDefault.interpolated(to: vivid, progress: progress * low)
    }

    /// 最暗处至少要有的亮度:深灰色的次要文字在上面仍有大约 4.5:1。
    public static func minimumLuma(usesIncreasedContrast: Bool) -> Double {
        usesIncreasedContrast ? 0.66 : 0.58
    }

    /// 有字那一片最暗的地方:按各团颜色能伸到那里的比例叠上去,再盖上白色罩层较薄的下端。
    static func darkestLuma(
        _ levels: NowPlayingLightAmbientLevels,
        primaryLuma: Double,
        secondaryLuma: Double
    ) -> Double {
        let primary = min(max(levels.primaryOpacity, 0), 1) * primaryReach
        let secondaryOpacity = min(max(levels.secondaryOpacity, 0), 1)
        let secondary = secondaryOpacity * secondaryReach
        let dark = min(secondaryOpacity * darkFieldOpacityRatio, 1) * darkFieldReach
        let wash = min(max(levels.overlayBottomOpacity, 0), 1)
        var luma = baseLuma * (1 - primary) + primaryLuma * primary
        luma = luma * (1 - secondary) + secondaryLuma * secondary
        luma = luma * (1 - dark) + primaryLuma * darkFieldBrightness * dark
        return luma * (1 - wash) + wash
    }
}

/// 播放页和全屏歌词共用字内填充进度，上浮与柔光仍各自计算。
public enum LyricSyllableSweepPolicy {
    public static func progress(
        for syllable: LyricSyllable,
        nextSyllableStart: TimeInterval? = nil,
        at time: TimeInterval,
        completingBy handover: TimeInterval? = nil
    ) -> Double {
        let end = LyricSyllablePlaybackTimingPolicy.effectiveEnd(
            for: syllable, nextSyllableStart: nextSyllableStart
        )
        return progress(from: syllable.start, to: end, at: time, lookahead: 0.10, completingBy: handover)
    }

    static func progress(
        from start: TimeInterval,
        to end: TimeInterval,
        at time: TimeInterval,
        lookahead: TimeInterval = 0,
        completingBy handover: TimeInterval? = nil
    ) -> Double {
        guard start.isFinite, end.isFinite, time.isFinite else { return 0 }
        guard end > start else { return time < start ? 0 : 1 }
        // 半秒以内保留快字的预热和缓出，随后逐渐减弱。一秒起整段匀速，避免尾音只剩几个像素可扫。
        let easing = min(1, max(0, (1 - (end - start)) / 0.5))
        let sweepStart = start - lookahead * easing
        guard time > sweepStart else { return 0 }
        var sweepEnd = end
        if let handover, sweepStart < handover, handover < end {
            sweepEnd = max(sweepStart + 0.05, handover)
        }
        guard time < sweepEnd else { return 1 }
        let fraction = (time - sweepStart) / (sweepEnd - sweepStart)
        return fraction + easing * fraction * (1 - fraction)
    }
}

/// 封面下逐字预览的单行排版与时间表。按正文分段以保留原空格，时钟只读预先算好的起止时间。
public struct NowPlayingLyricPreviewWordTiming: Equatable, Sendable {
    public static let lookahead: TimeInterval = 0.10
    public static let minimumWait: TimeInterval = 0.02

    public struct Word: Equatable, Sendable {
        public let text: String
        fileprivate let start: TimeInterval
        fileprivate let end: TimeInterval
        /// 重叠时，前一个长音可能比后一个短音更晚结束。
        fileprivate let latestEnd: TimeInterval

        public func progress(at time: TimeInterval) -> Double {
            LyricSyllableSweepPolicy.progress(
                from: start, to: end, at: time, lookahead: NowPlayingLyricPreviewWordTiming.lookahead
            )
        }
    }

    public let words: [Word]
    public let cjkLanguage: LyricsFontLanguage

    public init?(line: LyricLine) {
        guard let original = line.syllables, !original.isEmpty,
              line.text.contains(where: { !$0.isWhitespace }),
              original.allSatisfy({ $0.start.isFinite && $0.end.isFinite }) else { return nil }
        let syllables = LyricSyllableLayoutPolicy.layoutSyllables(original)
        let text = line.text
        var words: [Word] = []
        words.reserveCapacity(syllables.count)
        var cursor = text.startIndex
        for (index, syllable) in syllables.enumerated() {
            let first = cursor
            for character in syllable.text where !character.isWhitespace {
                while cursor < text.endIndex, text[cursor].isWhitespace { text.formIndex(after: &cursor) }
                guard cursor < text.endIndex, text[cursor] == character else { return nil }
                text.formIndex(after: &cursor)
            }
            while cursor < text.endIndex, text[cursor].isWhitespace { text.formIndex(after: &cursor) }
            guard cursor > first else { continue }
            let next = syllables.indices.contains(index + 1) ? syllables[index + 1].start : nil
            let start = max(words.last?.start ?? syllable.start, syllable.start)
            let end = start + LyricSyllablePlaybackTimingPolicy.effectiveDuration(for: syllable, nextSyllableStart: next)
            guard start.isFinite, end.isFinite else { return nil }
            words.append(Word(
                text: String(text[first..<cursor]), start: start, end: end,
                latestEnd: max(words.last?.latestEnd ?? end, end)
            ))
        }
        guard cursor == text.endIndex, !words.isEmpty else { return nil }
        self.words = words
        cjkLanguage = LyricsFontLanguage.cjkLanguage(in: text)
    }

    /// 只在有字正在扫光时运行绘制时钟。拖动以后直接二分查找，不追赶旧进度。
    public func isSweeping(at time: TimeInterval) -> Bool {
        let count = startedCount(at: time)
        return count > 0 && time < words[count - 1].latestEnd
    }

    public func startedCount(at time: TimeInterval) -> Int {
        var lower = 0
        var upper = words.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if words[middle].start - Self.lookahead <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    /// 最迟在下一次开唱或整段扫光结束时切换时钟，长间隔仍能跟随跳转和倍速。
    public func wait(at time: TimeInterval, maximum: TimeInterval) -> TimeInterval {
        guard time.isFinite else { return maximum }
        let count = startedCount(at: time)
        let next = count < words.count ? words[count].start - Self.lookahead : .infinity
        let end = count > 0 ? words[count - 1].latestEnd : -.infinity
        let change = end > time ? min(end, next) : next
        return min(max(change - time, Self.minimumWait), maximum)
    }
}

public enum KaraokeTimelineInvalidationScope: Equatable, Sendable {
    case none
    case progressMask
}

public struct KaraokeTimelineUpdatePlan: Equatable, Sendable {
    public let rendersSyllableProgress: Bool
    public let runsTimeline: Bool
    public let invalidationScope: KaraokeTimelineInvalidationScope
    /// 时间表的最短重画间隔; 走时间表时 nil 表示跟着屏幕刷新逐帧画。
    public let minimumInterval: TimeInterval?

    public init(
        rendersSyllableProgress: Bool,
        runsTimeline: Bool,
        invalidationScope: KaraokeTimelineInvalidationScope,
        minimumInterval: TimeInterval?
    ) {
        self.rendersSyllableProgress = rendersSyllableProgress
        self.runsTimeline = runsTimeline
        self.invalidationScope = invalidationScope
        self.minimumInterval = minimumInterval
    }
}

/// Keeps the playback clock out of lyric measurement and row placement.
/// A live line may invalidate its progress mask, while inactive and frozen
/// lines remain static snapshots.
///
/// 走时钟的只剩那一层进度遮罩, 所以活动行跟着屏幕刷新逐帧画: 压在每秒 30 帧时
/// 120Hz 的 Mac 上扫光一顿一顿地往前跳。
public enum KaraokeTimelineUpdatePolicy {
    public static func plan(
        isLineActive: Bool,
        isPlaybackActive: Bool,
        hasFixedPlaybackTime: Bool,
        reduceMotion: Bool
    ) -> KaraokeTimelineUpdatePlan {
        guard isLineActive else {
            return KaraokeTimelineUpdatePlan(
                rendersSyllableProgress: false,
                runsTimeline: false,
                invalidationScope: .none,
                minimumInterval: nil
            )
        }

        guard isPlaybackActive, !hasFixedPlaybackTime else {
            return KaraokeTimelineUpdatePlan(
                rendersSyllableProgress: true,
                runsTimeline: false,
                invalidationScope: .none,
                minimumInterval: nil
            )
        }

        return KaraokeTimelineUpdatePlan(
            rendersSyllableProgress: true,
            runsTimeline: true,
            invalidationScope: .progressMask,
            minimumInterval: reduceMotion ? 0.10 : nil
        )
    }
}

/// 前台歌词跟随的精确下一变化点调度：靠近换句、间奏、对唱声部收尾或和声起止边界时睡到准点（消除固定轮询滞后），
/// 平时以 `maximumDelay`（默认 0.25s）封顶以便拖动进度条或切换倍速后立即响应。
public enum LyricsForegroundSchedulePolicy {
    public static func nextWakeDelay(
        in lyrics: [LyricLine],
        at playbackTime: TimeInterval,
        lookahead: TimeInterval,
        showsInterludes: Bool = true,
        playbackRate: Double = 1.0,
        minimumDelay: TimeInterval = 0.016,
        maximumDelay: TimeInterval = 0.25
    ) -> TimeInterval {
        let ceiling = max(minimumDelay, maximumDelay)
        guard playbackTime.isFinite, !lyrics.isEmpty else { return ceiling }
        let effectiveLookahead = max(0, lookahead)
        let targetTime = playbackTime + effectiveLookahead
        let tolerance = LyricPlaybackPositionPolicy.sameRowTolerance

        var earliestPlaybackWake: TimeInterval?
        func considerPlaybackTime(_ candidate: TimeInterval) {
            guard candidate.isFinite, candidate > playbackTime + tolerance else { return }
            if let current = earliestPlaybackWake {
                if candidate < current { earliestPlaybackWake = candidate }
            } else {
                earliestPlaybackWake = candidate
            }
        }
        func considerLookaheadTarget(_ candidate: TimeInterval) {
            considerPlaybackTime(candidate - effectiveLookahead)
        }

        for line in lyrics where line.isSynchronized {
            if line.timestamp > targetTime + tolerance {
                considerLookaheadTarget(line.timestamp)
                break
            }
        }

        if let activeIndex = LyricPlaybackPositionPolicy.activeLineIndex(
            in: lyrics,
            at: playbackTime,
            lookahead: effectiveLookahead
        ) {
            if showsInterludes,
               let window = LyricPlaybackPositionPolicy.interludeWindow(afterLine: activeIndex, in: lyrics) {
                considerLookaheadTarget(window.activation)
                considerLookaheadTarget(window.nextLineStart)
            }
            let concurrent = LyricConcurrentVoicePolicy.rows(aroundFrontier: activeIndex, in: lyrics, at: playbackTime)
            for rowIndex in concurrent.rows where lyrics.indices.contains(rowIndex) {
                if let rowEnd = lyrics[rowIndex].endTime {
                    considerPlaybackTime(rowEnd)
                }
                if let bgs = lyrics[rowIndex].background {
                    for bg in bgs {
                        considerPlaybackTime(bg.timestamp - 0.10)
                        if let bgEnd = bg.endTime {
                            considerPlaybackTime(bgEnd)
                        }
                    }
                }
            }
        } else if showsInterludes, let intro = LyricPlaybackPositionPolicy.introWindow(in: lyrics) {
            considerLookaheadTarget(intro.activation)
            considerLookaheadTarget(intro.nextLineStart)
        }

        guard let nextPlaybackTime = earliestPlaybackWake else { return ceiling }
        let rate = playbackRate.isFinite && playbackRate > 0 ? max(playbackRate, 0.25) : 1.0
        let wallWait = (nextPlaybackTime - playbackTime) / rate + 0.004
        return min(max(minimumDelay, wallWait), ceiling)
    }
}

/// 单行逐字歌词的实时动画活跃窗判定：
/// 仅在字内扫光（含 0.10s 预热）、字级上浮/落回（`settleHold + settleDuration`）、柔光消散（`glowRelease`）或逐字波浪（`gentleRelease`）
/// 真正发生变化的区间内运行帧率级 `TimelineView`；首字开唱前与末字落稳后的长音/留白期暂停帧时钟，避免句末 60Hz 空转并允许 ProMotion 自然休眠。
public enum KaraokeLineMotionActivityPolicy {
    public static let prewarmMargin: TimeInterval = 0.18
    public static let minimumWait: TimeInterval = 0.016

    public struct State: Equatable, Sendable {
        public let isAnimating: Bool
        public let nextWakeDelay: TimeInterval?

        public init(isAnimating: Bool, nextWakeDelay: TimeInterval?) {
            self.isAnimating = isAnimating
            self.nextWakeDelay = nextWakeDelay
        }
    }

    public static func evaluate(
        syllables: [LyricSyllable],
        at playbackTime: TimeInterval,
        deactivationTime: TimeInterval? = nil,
        holdsCompletedFillOnDeactivation: Bool = false,
        showsLift: Bool = true,
        showsGlow: Bool = false,
        showsWave: Bool = false,
        maximumIdleWait: TimeInterval = 0.25
    ) -> State {
        guard !syllables.isEmpty, playbackTime.isFinite else {
            return State(isAnimating: false, nextWakeDelay: nil)
        }
        var earliestStart = TimeInterval.infinity
        for syllable in syllables where syllable.start.isFinite {
            earliestStart = min(earliestStart, syllable.start)
        }
        guard earliestStart.isFinite else {
            return State(isAnimating: false, nextWakeDelay: nil)
        }

        let motionStart = earliestStart - prewarmMargin
        if playbackTime < motionStart {
            let wait = min(max(motionStart - playbackTime, minimumWait), maximumIdleWait)
            return State(isAnimating: false, nextWakeDelay: wait)
        }

        if let deactivationTime, deactivationTime.isFinite, playbackTime >= deactivationTime {
            return State(isAnimating: false, nextWakeDelay: nil)
        }

        guard let sungEnd = LyricSyllableEmphasisPolicy.sungEnd(of: syllables), sungEnd.isFinite else {
            return State(isAnimating: true, nextWakeDelay: maximumIdleWait)
        }

        var tailSpan: TimeInterval = 0.02
        if showsLift {
            tailSpan = max(
                tailSpan,
                LyricSyllableEmphasisPolicy.settleHold + LyricSyllableEmphasisPolicy.settleDuration + 0.02
            )
        }
        if showsGlow {
            tailSpan = max(tailSpan, LyricSyllableEmphasisPolicy.glowRelease + 0.02)
        }
        if showsWave {
            tailSpan = max(tailSpan, LyricSyllableWavePolicy.gentleRelease + 0.02)
        }
        var motionEnd = sungEnd + tailSpan
        if let deactivationTime, deactivationTime.isFinite {
            motionEnd = min(motionEnd, deactivationTime)
        }

        if playbackTime < motionEnd {
            let remaining = min(max(motionEnd - playbackTime, minimumWait), maximumIdleWait)
            return State(isAnimating: true, nextWakeDelay: remaining)
        }

        if let deactivationTime, deactivationTime.isFinite,
           !holdsCompletedFillOnDeactivation,
           playbackTime < deactivationTime {
            let wait = min(max(deactivationTime - playbackTime + 0.004, minimumWait), maximumIdleWait)
            return State(isAnimating: false, nextWakeDelay: wait)
        }

        return State(isAnimating: false, nextWakeDelay: maximumIdleWait)
    }
}
