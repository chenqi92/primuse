import PrimuseKit
import SwiftUI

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
}
