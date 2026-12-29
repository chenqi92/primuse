import Foundation

/// 唱盘模式与立体黑胶舞台的唱臂落针、转盘启停惯性与切歌换盘纯规则。
public enum TurntableChoreographyPolicy {
    /// 普通与沉浸唱盘一圈视觉周期（秒），兼顾彩胶纹理辨识度与长时间观看舒适度。
    public static let visualSpinPeriod: Double = 20.0
    /// 起播或新歌落针后角速度从 0 匀加速到满速的时长（秒）。
    public static let spinUpDuration: Double = 0.46
    /// 暂停后转盘惯性缓停的时长（秒）。
    public static let spinDownDuration: Double = 0.54
    /// 切歌时唱臂抬起避让新旧唱片进出的持续时长（秒）。
    public static let trackSwitchArmLiftDuration: Double = 0.30
    /// 换盘动画整体时长（秒），保持连切跟手不拖沓。
    public static let discSwapDuration: Double = 0.36
    /// 手动拨动唱臂时，「停靠右侧臂架（暂停）」与「落入唱片音槽（播放）」的分界角度（度）。
    public static let parkedThresholdDegrees: Double = 11.5

    /// 手动拨动唱臂松手后的动作结论。
    public enum TonearmDragAction: Equatable, Sendable {
        /// 挪到右侧臂架旁：抬针归位并暂停播放。
        case parkAndPause
        /// 拨入黑胶盘面：落针并开始/继续播放。
        case dropAndPlay
    }

    /// 唱臂绕右上支点顺时针旋入盘面的角度（度）：
    /// - `0°`：停靠在右侧臂架；
    /// - `11°`：切歌抬针悬停在唱片外缘上方，让开换盘通道；
    /// - `21° ... 31°`：播放中从外圈引导槽随播放进度缓慢移向内圈音槽。
    public static func tonearmAngleDegrees(
        isPlaying: Bool,
        isLiftedForSwitch: Bool,
        playbackProgress: Double
    ) -> Double {
        if isLiftedForSwitch {
            return 11.0
        }
        guard isPlaying else {
            return 0.0
        }
        let clamped = playbackProgress.isFinite ? min(max(playbackProgress, 0), 1) : 0
        return 21.0 + clamped * 10.0
    }

    /// 唱针离盘高度归一化值 `0...1`：`0` 表示落针贴合音槽，`1` 表示完全抬起（投射阴影拉开距离并柔化）。
    public static func stylusLiftFraction(
        isPlaying: Bool,
        isLiftedForSwitch: Bool,
        isDraggingTonearm: Bool = false
    ) -> Double {
        (isDraggingTonearm || isLiftedForSwitch || !isPlaying) ? 1.0 : 0.0
    }

    /// 将手动拖拽角度约束在臂架外侧微弹区与内圈限位之间（`-2° ... 32.5°`）。
    public static func clampedDragAngleDegrees(_ rawDegrees: Double) -> Double {
        guard rawDegrees.isFinite else { return 0 }
        if rawDegrees < 0 {
            return max(-2.0, rawDegrees * 0.35)
        }
        if rawDegrees > 31.0 {
            return min(32.5, 31.0 + (rawDegrees - 31.0) * 0.35)
        }
        return rawDegrees
    }

    /// 根据起手时的唱臂角与手指绕右上支点的位移，计算跟手无跳变的实时唱臂角（度）。
    /// 向右挪动减小角度（朝 `0°` 臂架收拢），向左拨动增大角度（朝 `21°...31°` 盘面旋入）。
    public static func dragAngleDegrees(
        startArmAngle: Double,
        pivotX: Double,
        pivotY: Double,
        startX: Double,
        startY: Double,
        currentX: Double,
        currentY: Double,
        canvasSide: Double
    ) -> Double {
        let side = max(canvasSide, 1)
        let minLeverY = side * 0.22
        let startAngleRad = atan2(-(startX - pivotX), max(minLeverY, startY - pivotY))
        let currentAngleRad = atan2(-(currentX - pivotX), max(minLeverY, currentY - pivotY))
        let visualDeltaDegrees = (currentAngleRad - startAngleRad) * 180.0 / .pi
        // 视觉旋转角为 `angleDegrees * 0.72`，换算回逻辑唱臂角保持指尖 1:1 跟手。
        let raw = startArmAngle + visualDeltaDegrees / 0.72
        return clampedDragAngleDegrees(raw)
    }

    /// 根据松手角度与水平甩动速度（向右为正、向左为负，pt/s）判定归位暂停或落针续播。
    public static func resolveTonearmDrag(
        releaseAngleDegrees: Double,
        horizontalVelocity: Double = 0
    ) -> TonearmDragAction {
        let velocityBias = horizontalVelocity.isFinite ? min(max(horizontalVelocity, -900), 900) * 0.014 : 0
        let projectedAngle = releaseAngleDegrees - velocityBias
        return projectedAngle < parkedThresholdDegrees ? .parkAndPause : .dropAndPlay
    }

    /// 判定触点是否落在唱臂可拨动走廊（万向节基座、右侧胶囊臂架、旋转后的臂管与唱头壳热区），
    /// 盘面其余 ~78% 区域返回 `false`，保证点击唱片进歌词与横滑切歌互不抢手势。
    public static func tonearmHitCorridorContains(
        pointX: Double,
        pointY: Double,
        canvasSide: Double,
        angleDegrees: Double
    ) -> Bool {
        let s = max(canvasSide, 1)
        guard pointX >= 0, pointX <= s * 1.06, pointY >= 0, pointY <= s else { return false }

        let pivotX = s * 0.892
        let pivotY = s * 0.195

        // 1. 右侧磨砂胶囊臂架与配重支座固定热区（位于圆形唱片右上方外侧，不遮挡盘面主体）
        let restMinX = pivotX - s * 0.105
        let restMaxX = pivotX + s * 0.105
        let restMinY = pivotY - s * 0.115
        let restMaxY = pivotY + s * 0.245
        if pointX >= restMinX, pointX <= restMaxX, pointY >= restMinY, pointY <= restMaxY {
            return true
        }

        // 2. 旋转后的臂管至唱头壳线段走廊（带适合手指捏持指托的胶囊半径）
        let theta = (angleDegrees * 0.72) * .pi / 180.0
        let cosT = cos(theta)
        let sinT = sin(theta)
        let localEndX = -s * 0.103
        let localEndY = s * 0.577
        let headX = pivotX + localEndX * cosT - localEndY * sinT
        let headY = pivotY + localEndX * sinT + localEndY * cosT

        let dist = distanceFromPointToSegment(
            px: pointX, py: pointY,
            ax: pivotX, ay: pivotY,
            bx: headX, by: headY
        )
        return dist <= max(24.0, s * 0.092)
    }

    private static func distanceFromPointToSegment(
        px: Double, py: Double,
        ax: Double, ay: Double,
        bx: Double, by: Double
    ) -> Double {
        let abx = bx - ax
        let aby = by - ay
        let lenSq = abx * abx + aby * aby
        guard lenSq > 0.0001 else {
            return hypot(px - ax, py - ay)
        }
        let t = min(max(((px - ax) * abx + (py - ay) * aby) / lenSq, 0), 1)
        let projX = ax + t * abx
        let projY = ay + t * aby
        return hypot(px - projX, py - projY)
    }

    /// 单个唱片层在换歌动画中的几何姿态。
    /// - Parameters:
    ///   - signedProgress: `0` 为停稳在转盘中心；`0 -> 1` 为旧唱片退场；`-1 -> 0` 为新唱片入场。
    ///   - direction: 主动上一首/下一首的方向；`nil` 表示自然播完或从列表直接点播。
    ///   - platterDiameter: 转盘直径，用于换算水平滑移距离。
    public struct DiscSwapPose: Equatable, Sendable {
        public let offsetX: Double
        public let offsetY: Double
        public let scale: Double
        public let opacity: Double

        public init(offsetX: Double, offsetY: Double, scale: Double, opacity: Double) {
            self.offsetX = offsetX
            self.offsetY = offsetY
            self.scale = scale
            self.opacity = opacity
        }
    }

    public static func discSwapPose(
        signedProgress: Double,
        direction: ArtworkSwapDirection?,
        platterDiameter: Double
    ) -> DiscSwapPose {
        guard signedProgress.isFinite else {
            return DiscSwapPose(offsetX: 0, offsetY: 0, scale: 1, opacity: 1)
        }
        let p = min(max(signedProgress, -1), 1)
        let absP = abs(p)
        guard absP > 0.0001 else {
            return DiscSwapPose(offsetX: 0, offsetY: 0, scale: 1, opacity: 1)
        }

        let travel = max(1, platterDiameter) * 0.92
        if let direction {
            // 下一首：旧盘向左退场(-travel)，新盘从右入场(+travel)；上一首相反。
            let forwardSign: Double = direction == .forward ? 1.0 : -1.0
            let offsetX: Double = if p > 0 {
                -forwardSign * travel * easeInOut(p)
            } else {
                forwardSign * travel * easeInOut(-p)
            }
            // 进出盘瞬间微微抬起离开转盘中轴，落盘时归零贴合。
            let liftY = -max(4, platterDiameter * 0.035) * sin(absP * .pi)
            let scale = 1.0 - 0.075 * absP
            let opacity = p < 0
                ? min(1, (1 + p) * 1.45)
                : max(0, 1 - pow(p, 1.35))
            return DiscSwapPose(offsetX: offsetX, offsetY: liftY, scale: scale, opacity: opacity)
        } else {
            // 自然播完或列表点选：旧盘微缩淡出，新盘从微抬状态柔顺落盘就位。
            let offsetY = p < 0 ? -max(6, platterDiameter * 0.045) * (-p) : max(4, platterDiameter * 0.025) * p
            let scale = p < 0 ? (0.93 + 0.07 * (1 + p)) : (1.0 - 0.05 * p)
            let opacity = TrackSwitchTransitionPolicy.crossfadeLayerOpacity(signedProgress: p)
            return DiscSwapPose(offsetX: 0, offsetY: offsetY, scale: scale, opacity: opacity)
        }
    }

    /// 连续积分旋转角（度）：支持起播匀加速与暂停惯性缓停，不因状态切换跳回 0°。
    public static func integratedAngleDegrees(
        previousAngle: Double,
        deltaSeconds: Double,
        speedMultiplier: Double,
        period: Double = visualSpinPeriod
    ) -> Double {
        guard deltaSeconds.isFinite, deltaSeconds > 0,
              speedMultiplier.isFinite, speedMultiplier > 0,
              period > 0.1 else {
            return normalizedDegrees(previousAngle)
        }
        let clampedDelta = min(deltaSeconds, 0.25)
        let angularVelocity = 360.0 / period
        return normalizedDegrees(previousAngle + clampedDelta * angularVelocity * min(max(speedMultiplier, 0), 1.5))
    }

    public static func normalizedDegrees(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        let rem = degrees.truncatingRemainder(dividingBy: 360)
        return rem < 0 ? rem + 360 : rem
    }

    private static func easeInOut(_ t: Double) -> Double {
        let x = min(max(t, 0), 1)
        return x * x * (3 - 2 * x)
    }
}
