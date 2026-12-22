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
        knob(expansion: isActive ? 1 : 0, reduceMotion: reduceMotion)
    }

    fileprivate func knob(expansion: CGFloat, reduceMotion: Bool) -> CGFloat? {
        knobDiameter.map { $0 + (reduceMotion ? min(knobGrowth, 2) : knobGrowth) * expansion }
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
            spring.duration = spring.settlingDuration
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
    var trackAppearance: (height: CGFloat, knob: CGFloat?, opacity: Double) {
        let expansion = (layer as? SystemVolumeTrackLayer)?.displayedExpansion ?? (isActive ? 1 : 0)
        let activeHeight = style.height(isActive: true, reduceMotion: reduceMotion)
        let height = style.restingHeight + (activeHeight - style.restingHeight) * expansion
        let knob = style.knob(expansion: expansion, reduceMotion: reduceMotion)
        let resting = PlayerTrackOpacityPolicy.restingOpacity(stored: storedFillOpacity, usesIncreasedContrast: usesIncreasedContrast)
        let active = PlayerTrackOpacityPolicy.activeOpacity(stored: storedFillOpacity, usesIncreasedContrast: usesIncreasedContrast)
        return (height, knob, resting + (active - resting) * min(1, max(0, Double(expansion))))
    }
}
#endif
