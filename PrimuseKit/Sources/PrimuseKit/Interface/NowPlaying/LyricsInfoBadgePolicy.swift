import Foundation

/// 歌词顶栏只读属性微标要展示的内容（逐字/模拟逐字 + 歌词来源）。
public struct LyricsInfoBadgeState: Equatable, Sendable {
    public enum TimingKind: Equatable, Sendable {
        case wordLevel
        case simulatedWord
    }

    public static let empty = LyricsInfoBadgeState(timing: nil, source: nil)

    public let timing: TimingKind?
    public let source: LyricsSourceBadge?

    public init(timing: TimingKind?, source: LyricsSourceBadge?) {
        self.timing = timing
        self.source = source
    }

    public var isEmpty: Bool {
        timing == nil && source == nil
    }

    public static func resolve(
        hasWordLevelLyrics: Bool,
        usesSimulatedWordTiming: Bool,
        showsLyricsSource: Bool,
        isSpokenWord: Bool,
        source: LyricsSourceBadge?
    ) -> LyricsInfoBadgeState {
        let timing: TimingKind?
        if usesSimulatedWordTiming {
            timing = .simulatedWord
        } else if hasWordLevelLyrics {
            timing = .wordLevel
        } else {
            timing = nil
        }
        let visibleSource = (showsLyricsSource && !isSpokenWord) ? source : nil
        return LyricsInfoBadgeState(timing: timing, source: visibleSource)
    }

    public static func resolve(
        lines: [LyricLine],
        hasWordLevelLyrics: Bool? = nil,
        usesSimulatedWordTiming: Bool,
        showsLyricsSource: Bool,
        isSpokenWord: Bool
    ) -> LyricsInfoBadgeState {
        guard !lines.isEmpty else { return .empty }
        let wordLevel = hasWordLevelLyrics ?? lines.contains(where: \.containsWordLevelContent)
        let resolvedSource = (showsLyricsSource && !isSpokenWord) ? LyricsSourceBadge.resolve(lines) : nil
        return resolve(
            hasWordLevelLyrics: wordLevel,
            usesSimulatedWordTiming: usesSimulatedWordTiming,
            showsLyricsSource: showsLyricsSource,
            isSpokenWord: isSpokenWord,
            source: resolvedSource
        )
    }
}

/// 歌词顶栏只读微标的按需浮现、静默淡出与滚动渐隐让位规则。
public enum LyricsInfoBadgeVisibilityPolicy {
    /// 切歌、歌词加载完成或交互结束后的保持可见时长（秒）。
    public static let transientVisibleDuration: TimeInterval = 3.5

    /// 鼠标连续移动触发唤醒的最小位移（点），静止停放不阻止自动淡出。
    public static let pointerMovementWakeThreshold: Double = 2.0

    public static func shouldStayPinnedOpen(
        isHoldingInteraction: Bool,
        assistiveTechnologyEnabled: Bool
    ) -> Bool {
        isHoldingInteraction || assistiveTechnologyEnabled
    }

    public static func isVisible(
        badgeState: LyricsInfoBadgeState,
        isPinnedOpen: Bool,
        activeWakeToken: UInt64,
        dismissedWakeToken: UInt64?
    ) -> Bool {
        guard !badgeState.isEmpty else { return false }
        if isPinnedOpen { return true }
        return dismissedWakeToken != activeWakeToken
    }

    public static func shouldWakeForPointerDelta(dx: Double, dy: Double) -> Bool {
        guard dx.isFinite, dy.isFinite else { return false }
        let threshold = pointerMovementWakeThreshold
        return (dx * dx + dy * dy) >= (threshold * threshold)
    }

    /// 顶部固定栏有可见项时，歌词滚动遮罩顶部需要完全透明让出的安全高度。
    public static func topClearHeight(
        hasVisibleBadges: Bool,
        hasVisibleControls: Bool,
        reservedRowHeight: Double
    ) -> Double {
        guard reservedRowHeight.isFinite, reservedRowHeight > 0 else { return 0 }
        return (hasVisibleBadges || hasVisibleControls) ? reservedRowHeight : 0
    }
}
