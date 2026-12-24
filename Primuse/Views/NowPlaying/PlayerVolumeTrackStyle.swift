import PrimuseKit
import SwiftUI
#if os(iOS)
import QuartzCore
import UIKit
#endif

/// 播放页音量条的画法。系统样式是细轨道加圆钮;选了「跟进度条一致」时照进度条那一种画(#338)。
/// 两种都是按住就加粗、圆钮放大,松手、取消后收回,开始拖和拖到一头各轻震一次(看板 PRIM-45)。
struct PlayerVolumeTrackStyle: Equatable {
    var restingHeight: CGFloat
    var activeHeight: CGFloat
    /// nil 时不画圆钮(胶囊条、波浪)。
    var knobDiameter: CGFloat?
    var knobGrowth: CGFloat = 6
    /// 填充那一段画成静止的波浪(音量没有「正在播」,不流动)。
    var isWave = false
    var glows = false
    /// 没填充那一段的颜色;nil 时按明暗外观取(有声书那套版式用自己的)。
    var trackColor: Color? = nil

    /// 一直以来的系统样式:4 点的细轨道、9 点的圆钮(按住大 4 点)。
    static let system = PlayerVolumeTrackStyle(restingHeight: 4, activeHeight: 7, knobDiameter: 9, knobGrowth: 4)

    /// 和这条进度条同一种画法:粗细、圆点、波浪、发光、底色都照抄。
    static func matching(_ track: ProgressSlider.TrackStyle) -> PlayerVolumeTrackStyle {
        PlayerVolumeTrackStyle(
            restingHeight: track.restingHeight,
            activeHeight: track.draggingHeight,
            knobDiameter: track.knobDiameter,
            knobGrowth: track.knobGrowth,
            isWave: track.isWave,
            glows: track.glows,
            trackColor: track.trackColor
        )
    }

    func applyingThickness(_ thickness: PlayerTrackThickness) -> Self {
        var result = self
        result.restingHeight *= thickness.scale
        result.activeHeight *= thickness.scale
        return result
    }

    func height(isActive: Bool, reduceMotion: Bool) -> CGFloat {
        guard isActive else { return restingHeight }
        return CGFloat(SliderScrubFeedbackPolicy.activeHeight(
            resting: Double(restingHeight),
            active: Double(activeHeight),
            reduceMotion: reduceMotion
        ))
    }

    func knob(isActive: Bool, reduceMotion: Bool) -> CGFloat? {
        guard let knobDiameter else { return nil }
        guard isActive else { return knobDiameter }
        return knobDiameter + (reduceMotion ? min(knobGrowth, 2) : knobGrowth)
    }

    /// 轨道平时和按住时的粗细。
    func heightExtent(reduceMotion: Bool) -> VolumeTrackGeometry.Extent {
        .init(resting: restingHeight, active: height(isActive: true, reduceMotion: reduceMotion))
    }

    /// 圆钮平时和按住时的大小；不画圆钮的样式是 nil。
    func knobExtent(reduceMotion: Bool) -> VolumeTrackGeometry.Extent? {
        guard let resting = knobDiameter, let active = knob(isActive: true, reduceMotion: reduceMotion) else { return nil }
        return .init(resting: resting, active: active)
    }
}

#if os(iOS)
/// 只插值按压程度。轨道和圆钮每次按最新音量一起画，松手时不会留下上一幅图里的圆钮。
final class SystemVolumeTrackLayer: CALayer {
    @NSManaged var expansion: CGFloat
    private static let expansionKey = #keyPath(SystemVolumeTrackLayer.expansion)

    override class func needsDisplay(forKey key: String) -> Bool {
        key == expansionKey || super.needsDisplay(forKey: key)
    }

    func setActive(_ active: Bool, animated: Bool, reduceMotion: Bool) {
        let key = Self.expansionKey
        let target: CGFloat = active ? 1 : 0
        // 拖动中的数值回调和系统滑块重新布局都不能重新启动或截断弹簧。
        guard expansion != target else {
            if reduceMotion, animation(forKey: key) != nil { removeAnimation(forKey: key) }
            return
        }
        let current = displayedExpansion
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        expansion = target
        if animated, !reduceMotion, current != target {
            let spring = CASpringAnimation(perceptualDuration: 0.3, bounce: 0.2)
            spring.keyPath = key
            spring.fromValue = current
            spring.toValue = target
            // 和进度条同一条弹簧。0.2 秒到位，再往后是冲过头又晃回来的一丝，`VolumeTrackGeometry` 不画它；
            // 赶在 0.45 秒晃回来之前收住，最后一帧就是停下来的样子。
            spring.duration = 0.3
            add(spring, forKey: key)
        } else {
            removeAnimation(forKey: key)
        }
        CATransaction.commit()
    }

    var displayedExpansion: CGFloat {
        guard animation(forKey: Self.expansionKey) != nil else { return expansion }
        return presentation()?.expansion ?? expansion
    }
}

extension SystemVolumeTrackView {
    /// 这一帧按到什么程度、各部分画多大。
    func trackGeometry(start: CGPoint, isMirrored: Bool) -> VolumeTrackGeometry {
        VolumeTrackGeometry(
            start: start,
            isMirrored: isMirrored,
            expansion: (layer as? SystemVolumeTrackLayer)?.displayedExpansion ?? (isActive ? 1 : 0),
            scale: contentScaleFactor
        )
    }

    func fillOpacity(at progress: CGFloat) -> Double {
        let resting = PlayerTrackOpacityPolicy.restingOpacity(stored: storedFillOpacity, usesIncreasedContrast: usesIncreasedContrast)
        let active = PlayerTrackOpacityPolicy.activeOpacity(stored: storedFillOpacity, usesIncreasedContrast: usesIncreasedContrast)
        return resting + (active - resting) * Double(progress)
    }
}
#endif
