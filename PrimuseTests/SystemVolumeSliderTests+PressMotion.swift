import PrimuseKit
import QuartzCore
import UIKit
import XCTest
@testable import Primuse

/// 音量条按下变粗、松手收回的每一帧。
extension SystemVolumeSliderTests {
    /// 照着那段弹簧自己的参数一帧一帧画出来量：松手只会越来越小，按下只会越来越大，
    /// 动画的最后一帧和停下来的画面一个像素都不差。
    func testEveryFrameMovesStraightToTheSettledPicture() throws {
        let looks: [(name: String, style: PlayerVolumeTrackStyle)] = [
            ("system", .system),
            ("capsule", .matching(.forProgressStyle(.standard))),
            ("dot", .matching(.forProgressStyle(.dot))),
            ("wave", .matching(.forProgressStyle(.wave)))
        ]
        for look in looks {
            for thickness in [PlayerTrackThickness.thin, .standard] {
                let style = look.style.applyingThickness(thickness)
                let (view, slider, coordinator) = control(0.5, style: style, reduceMotion: false)
                let layer = try XCTUnwrap(view.trackView.layer as? SystemVolumeTrackLayer)
                for scale: CGFloat in [2, 3] {
                    for event: UIControl.Event in [.touchDown, .touchUpInside] {
                        let label = "\(look.name) \(thickness.rawValue) @\(Int(scale))x \(event == .touchDown ? "press" : "release")"
                        slider.sendActions(for: event)
                        // 系统这时报来音量，重新布局不能打断这段弹簧。
                        coordinator.synchronizeSlider()
                        let spring = try XCTUnwrap(
                            layer.animation(forKey: #keyPath(SystemVolumeTrackLayer.expansion)) as? CASpringAnimation, label
                        )
                        layer.removeAllAnimations()
                        let target = layer.expansion
                        let settled = try picture(of: view.trackView, hasKnob: style.knobDiameter != nil, scale: scale)

                        let times = Array(stride(from: 0, to: spring.duration, by: 1.0 / 60)) + [spring.duration]
                        let frames: [Picture] = try times.map { time in
                            layer.expansion = spring.expansion(at: time)
                            return try picture(of: view.trackView, hasKnob: style.knobDiameter != nil, scale: scale)
                        }
                        layer.expansion = target

                        for (index, (earlier, later)) in zip(frames, frames.dropFirst()).enumerated() {
                            for (before, after) in zip(earlier.heights, later.heights) {
                                // 空轨道只有 0.18 的不透明度，8 位取整就能差出百分之几个像素；从前那一跳是整整一个像素。
                                XCTAssertTrue(
                                    event == .touchDown ? after >= before - 0.1 : after <= before + 0.1,
                                    "\(label), frame \(index + 1): \(before) px -> \(after) px"
                                )
                            }
                        }
                        XCTAssertTrue(frames.last?.pixels == settled.pixels, "\(label): last frame differs from the settled picture")
                    }
                }
            }
        }
    }

    /// 开了「减弱动态效果」没有动画，松手当场就是平时的样子。
    func testReducedMotionReturnsToTheRestingPictureAtOnce() throws {
        let (view, slider, _) = control(0.5, style: .matching(.forProgressStyle(.dot)), reduceMotion: true)
        let resting = try pixels(of: render(view.trackView, scale: 3))
        for end: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel] {
            slider.sendActions(for: .touchDown)
            XCTAssertTrue(try pixels(of: render(view.trackView, scale: 3)) != resting)
            slider.sendActions(for: end)
            XCTAssertNil(view.trackView.layer.animation(forKey: #keyPath(SystemVolumeTrackLayer.expansion)))
            XCTAssertTrue(try pixels(of: render(view.trackView, scale: 3)) == resting)
        }
    }

    private struct Picture {
        let pixels: [UInt8]
        /// 空轨道、填充段、圆钮正中那几列各涂了多少个像素高，半透明的边按比例算。
        let heights: [Double]
    }

    /// `control` 摆出来的音量条宽 300 点，音量在一半：填充段在左，圆钮在正中，空轨道在右。
    private func picture(of view: UIView, hasKnob: Bool, scale: CGFloat) throws -> Picture {
        view.setNeedsDisplay()
        let bytes = try pixels(of: render(view, scale: scale))
        let rowLength = Int(300 * scale) * 4
        let heights = ([225, 75] + (hasKnob ? [150] : [])).map { x -> Double in
            let column = stride(from: Int(CGFloat(x) * scale) * 4 + 3, to: bytes.count, by: rowLength).map { Double(bytes[$0]) }
            return column.reduce(0, +) / max(1, column.max() ?? 1)
        }
        return Picture(pixels: bytes, heights: heights)
    }
}

private extension CASpringAnimation {
    /// 这段弹簧在第 `time` 秒的值，从它自己的质量、劲度、阻尼算出来。
    func expansion(at time: Double) -> CGFloat {
        let from = (fromValue as? NSNumber)?.doubleValue ?? 0
        let to = (toValue as? NSNumber)?.doubleValue ?? 0
        let speed: Double = sqrt(Double(stiffness) / Double(mass))
        let ratio: Double = Double(damping) / (2 * Double(mass) * speed)
        let decay: Double = exp(-ratio * speed * time)
        var remaining: Double = decay * (1 + speed * time)
        if ratio < 1 {
            let swing: Double = speed * sqrt(1 - ratio * ratio)
            let phase: Double = swing * time
            remaining = decay * (cos(phase) + ratio * speed / swing * sin(phase))
        }
        return CGFloat(to + (from - to) * remaining)
    }
}
