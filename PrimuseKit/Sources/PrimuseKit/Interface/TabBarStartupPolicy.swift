import Foundation

/// 底部标签栏与系统迷你播放条在冷启动期间的稳定状态规则。
///
/// 在 iOS 26+ 液态玻璃标签栏上，当可见标签少于 4 个且系统底部附件（`tabViewBottomAccessory`）
/// 处于关闭状态时，标签栏会收缩为紧凑的短胶囊；等异步播放会话恢复完毕、底部附件再开启时，
/// 标签栏会被拉伸为全宽长胶囊，造成冷启动瞬间「短 → 长」跳变。
///
/// 若磁盘上已有持久化的播放会话且启动恢复尚未结束，冷启动首帧即保持底部附件占位开启，
/// 避免标签栏宽度和折叠策略在启动中途翻跳。
public enum TabBarStartupPolicy {
    /// 少于该数量时，无底部附件的液态玻璃标签栏呈紧凑短胶囊形态。
    public static let compactTabCountThreshold = 4

    /// iOS 26.1+ 系统底部附件（`tabViewBottomAccessory`）的挂载状态。
    public enum SystemBottomAccessoryState: Equatable, Sendable {
        case hidden
        case restoringPlaceholder
        case live

        public var isEnabled: Bool { self != .hidden }
        public var isInteractive: Bool { self == .live }
    }

    /// 当前标签数量是否属于紧凑短标签栏形态。
    public static func isCompactTabLayout(visibleTabCount: Int) -> Bool {
        visibleTabCount > 0 && visibleTabCount < compactTabCountThreshold
    }

    /// 同步探查磁盘上是否存在上次保存的播放会话文件（仅做存在性检查，不读内容）。
    public static func hasPersistedSession(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// 计算系统底部附件此刻的状态。
    /// - Parameters:
    ///   - hasLivePlayback: 当前已有真实在播/待续曲目（本机播放器或 Apple Music）。
    ///   - restorePhase: 仅判定启动占位时读取，避免播放或暂停写回会话时刷新整个标签页。
    ///   - hasPersistedSession: 启动时磁盘上是否存在上次保存的播放会话。
    ///   - isSafeModeActive: 启动安全模式是否生效（安全模式会跳过恢复）。
    ///   - isSuppressedByOverlay: 批量选择或 CarPlay 编辑器是否正在占用底部区域。
    public static func systemBottomAccessoryState(
        hasLivePlayback: Bool,
        restorePhase: @autoclosure () -> PlaybackSessionRestoreLifecycle.Phase,
        hasPersistedSession: @autoclosure () -> Bool,
        isSafeModeActive: Bool,
        isSuppressedByOverlay: Bool
    ) -> SystemBottomAccessoryState {
        if isSuppressedByOverlay { return .hidden }
        if hasLivePlayback { return .live }
        guard !isSafeModeActive, hasPersistedSession() else { return .hidden }
        switch restorePhase() {
        case .pending, .restoring:
            return .restoringPlaceholder
        case .superseded, .completed:
            return .hidden
        }
    }

    /// 决定 `tabBarMinimizeBehavior` 是否采用 `.onScrollDown`。
    /// 与 `systemBottomAccessoryState.isEnabled` 同源，避免恢复完成时策略跟着翻转。
    public static func minimizesTabBarOnScroll(
        accessoryState: SystemBottomAccessoryState,
        pinsMiniPlayer: Bool,
        carPlayEditorActive: Bool
    ) -> Bool {
        accessoryState.isEnabled && !pinsMiniPlayer && !carPlayEditorActive
    }
}

/// 首页顶部功能栏在首尾（`0` 与 `count - 1`）之间循环切换时的穿屏指示几何策略。
///
/// 普通相邻或非首尾切换保持单个指示体平滑移动；当项目数不少于 3 且在首尾之间跨界滑动或切换时，
/// 指示体在展开的环形坐标上取最短跨界步长（`0 -> count - 1` 为 `-1`，`count - 1 -> 0` 为 `+1`），
/// 并在跨界区间内同时给出「向近端边缘滑出」与「从对侧远端边缘滑入」两个位置，配合水平裁剪实现两侧穿屏进出。
public enum HomeFilterWrapIndicatorPolicy {
    public struct State: Equatable, Sendable {
        public let anchor: Int
        public let phase: Double
        public let isWrapping: Bool

        public init(anchor: Int, phase: Double, isWrapping: Bool) {
            self.anchor = anchor
            self.phase = phase
            self.isWrapping = isWrapping
        }
    }

    public static func isWrapTransition(from: Int, to: Int, count: Int) -> Bool {
        guard count >= 3 else { return false }
        return (from == 0 && to == count - 1) || (from == count - 1 && to == 0)
    }

    public static func stepDelta(from: Int, to: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        if isWrapTransition(from: from, to: to, count: count) {
            return from == 0 ? -1 : 1
        }
        return to - from
    }

    public static func positiveModulo(_ value: Int, _ modulus: Int) -> Int {
        guard modulus > 0 else { return 0 }
        let remainder = value % modulus
        return remainder >= 0 ? remainder : remainder + modulus
    }

    public static func resolve(
        previousIndex: Int?,
        previousAnchor: Int,
        previousWrapping: Bool,
        selectedIndex: Int,
        targetIndex: Int?,
        progress: Double,
        count: Int
    ) -> State {
        guard count > 0, (0..<count).contains(selectedIndex) else {
            return State(anchor: 0, phase: 0, isWrapping: false)
        }
        let clampedProgress = progress.isFinite ? min(max(progress, 0), 1) : 0
        let anchor: Int
        let selectionWrapped: Bool?
        if let previousIndex, previousIndex != selectedIndex, (0..<count).contains(previousIndex) {
            let delta = stepDelta(from: previousIndex, to: selectedIndex, count: count)
            anchor = previousAnchor + delta
            selectionWrapped = isWrapTransition(from: previousIndex, to: selectedIndex, count: count)
        } else if previousIndex == nil || positiveModulo(previousAnchor, count) != selectedIndex {
            anchor = selectedIndex
            selectionWrapped = false
        } else {
            anchor = previousAnchor
            selectionWrapped = nil
        }

        if let targetIndex, targetIndex != selectedIndex, (0..<count).contains(targetIndex), clampedProgress > 0 {
            let delta = stepDelta(from: selectedIndex, to: targetIndex, count: count)
            let wrapping = isWrapTransition(from: selectedIndex, to: targetIndex, count: count)
            return State(
                anchor: anchor,
                phase: Double(anchor) + Double(delta) * clampedProgress,
                isWrapping: wrapping
            )
        }

        return State(
            anchor: anchor,
            phase: Double(anchor),
            isWrapping: selectionWrapped ?? previousWrapping
        )
    }

    public static func visibleIndices(
        phase: Double,
        anchor: Int,
        count: Int,
        isWrapping: Bool
    ) -> [Double] {
        guard count > 0, phase.isFinite else { return [] }
        if !isWrapping || count < 3 {
            let canonicalAnchor = positiveModulo(anchor, count)
            let shift = Double(canonicalAnchor - anchor)
            return [phase + shift]
        }
        let span = Double(count)
        let wrapped = phase - floor(phase / span) * span
        let lastIndex = Double(count - 1)
        let epsilon = 1e-5
        if wrapped > lastIndex + epsilon && wrapped < span - epsilon {
            return [wrapped - span, wrapped]
        }
        if wrapped >= span - epsilon {
            return [0]
        }
        return [wrapped]
    }

    public static func centerX(
        index: Double,
        count: Int,
        totalWidth: Double,
        isRightToLeft: Bool = false
    ) -> Double {
        let x = (index + 0.5) * totalWidth / Double(max(count, 1))
        return isRightToLeft ? totalWidth - x : x
    }
}

/// 极简模式与分类栏顶栏下划线在跟手横滑、松手落位与点选切换期间的几何线性插值策略。
public enum MinimalSectionUnderlinePolicy {
    public static let minimumWidth: Double = 20
    public static let horizontalInset: Double = 14

    public struct Span: Equatable, Sendable {
        public let centerX: Double
        public let width: Double

        public init(centerX: Double, width: Double) {
            self.centerX = centerX
            self.width = width
        }
    }

    public static func span(itemMinX: Double, itemWidth: Double) -> Span? {
        guard itemMinX.isFinite, itemWidth.isFinite, itemWidth > 0 else { return nil }
        let width = min(itemWidth, max(minimumWidth, itemWidth - horizontalInset))
        return Span(centerX: itemMinX + itemWidth * 0.5, width: width)
    }

    public static func normalizedProgress(offset: Double, width: Double) -> Double {
        guard offset.isFinite, width.isFinite, width > 0 else { return 0 }
        return min(max(abs(offset) / width, 0), 1)
    }

    public static func interpolated(from: Span, to: Span?, progress: Double) -> Span {
        let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
        guard let to, clamped > 0 else { return from }
        return Span(
            centerX: from.centerX + (to.centerX - from.centerX) * clamped,
            width: from.width + (to.width - from.width) * clamped
        )
    }
}
