import Foundation
import Testing
@testable import PrimuseKit

/// 松手后音量条一路收细，停在平时的大小。从前每一帧都取整，弹簧收过头的那一丝让整条少画一个像素，
/// 动画结束再跳回来，看着是缩小以后最后又放大一下。
@Suite("音量条按住变粗、松手收回")
struct VolumeTrackGeometryTests {
    typealias Extent = VolumeTrackGeometry.Extent

    struct Style: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let height: Extent
        let knob: Extent?
    }

    /// 播放页会用到的每一种画法，乘上设置里的四档粗细，开和不开「减弱动态效果」。
    static let styles: [Style] = {
        let looks: [(name: String, resting: Double, active: Double, knob: Double?, growth: Double)] = [
            ("系统", 4, 7, 9, 4), ("胶囊", 5, 10, nil, 0), ("波浪", 4, 8, nil, 0), ("圆点", 3, 6, 9, 4),
            ("有声书", 2, 5, 9, 5), ("有声书波浪", 3, 6, nil, 0)
        ]
        return looks.flatMap { look in
            [0.7, 1, 1.4, 1.8].flatMap { thickness in
                [false, true].map { reduceMotion in
                    let resting = look.resting * thickness
                    let active = SliderScrubFeedbackPolicy.activeHeight(
                        resting: resting, active: look.active * thickness, reduceMotion: reduceMotion
                    )
                    return Style(
                        testDescription: "\(look.name) ×\(thickness)\(reduceMotion ? " 减弱动态效果" : "")",
                        height: Extent(resting: resting, active: active),
                        knob: look.knob.map { Extent(resting: $0, active: $0 + (reduceMotion ? min(look.growth, 2) : look.growth)) }
                    )
                }
            }
        }
    }()

    static let scales: [CGFloat] = [1, 2, 3]

    /// 音量条那条弹簧（0.3 秒、回弹 0.2）离目标还差多少：1 是刚松手，0 是到位，负数是冲过了头。
    static func remaining(at time: Double) -> CGFloat {
        let speed: Double = 2 * .pi / 0.3
        let phase: Double = speed * 0.6 * time
        let decay: Double = exp(-0.8 * speed * time)
        let remaining: Double = decay * (cos(phase) + 0.8 / 0.6 * sin(phase))
        return CGFloat(remaining)
    }

    /// 120 赫兹的屏幕上，0.3 秒里的每一帧。
    static let frames = (0...36).map { remaining(at: Double($0) / 120) }

    /// 一帧里量到的大小：空轨道和填充段的粗细、波浪的线宽、圆钮的宽和高。
    static func sizes(
        _ style: Style,
        expansion: CGFloat,
        scale: CGFloat,
        start: CGPoint = CGPoint(x: 24, y: 24),
        filled: CGFloat = 100,
        isMirrored: Bool = false
    ) -> [CGFloat] {
        let geometry = VolumeTrackGeometry(start: start, isMirrored: isMirrored, expansion: expansion, scale: scale)
        let knob = style.knob.map { geometry.knob(at: filled, diameter: $0) }
        return [
            geometry.bar(from: 0, to: 240, height: style.height).height,
            geometry.bar(from: 0, to: filled, height: style.height).height,
            geometry.size(style.height)
        ] + (knob.map { [$0.width, $0.height] } ?? [])
    }

    /// 每一样都只往一个方向变。
    static func isSteady(_ frames: [[CGFloat]], shrinking: Bool) -> Bool {
        zip(frames, frames.dropFirst()).allSatisfy { earlier, later in
            zip(earlier, later).allSatisfy { shrinking ? $1 <= $0 + 1e-9 : $1 >= $0 - 1e-9 }
        }
    }

    @Test("松手到停下只会变小，最后一帧就是平时的大小", arguments: styles)
    func releaseShrinksStraightToRest(_ style: Style) {
        #expect(Self.frames.contains { $0 < -0.01 }, "弹簧要真的收过头，这条测试才有意义")
        for scale in Self.scales {
            for isMirrored in [false, true] {
                let drawn = Self.frames.map { Self.sizes(style, expansion: $0, scale: scale, isMirrored: isMirrored) }
                #expect(Self.isSteady(drawn, shrinking: true), "\(scale) 倍")
                #expect(drawn.first == Self.sizes(style, expansion: 1, scale: scale, isMirrored: isMirrored))
                #expect(drawn.last == Self.sizes(style, expansion: 0, scale: scale, isMirrored: isMirrored))
            }
        }
    }

    @Test("按住到撑开只会变大，最后一帧就是按住的大小", arguments: styles)
    func pressGrowsStraightToFullSize(_ style: Style) {
        for scale in Self.scales {
            let drawn = Self.frames.map { Self.sizes(style, expansion: 1 - $0, scale: scale) }
            #expect(Self.isSteady(drawn, shrinking: false), "\(scale) 倍")
            #expect(drawn.first == Self.sizes(style, expansion: 0, scale: scale))
            #expect(drawn.last == Self.sizes(style, expansion: 1, scale: scale))
        }
    }

    @Test("细线圆点在 3 倍屏上停下来是 9 个和 27 个像素，收回途中不会更小")
    func dotNeverLosesAPixel() {
        let line = Extent(resting: 3, active: 6)
        let dot = Extent(resting: 9, active: 13)
        let drawn = Self.frames.map { expansion in
            let geometry = VolumeTrackGeometry(start: CGPoint(x: 24, y: 24), isMirrored: false, expansion: expansion, scale: 3)
            return (line: geometry.bar(from: 0, to: 240, height: line).height * 3, dot: geometry.knob(at: 100, diameter: dot).height * 3)
        }
        #expect(abs(drawn.map(\.line).min()! - 9) < 1e-9)
        #expect(abs(drawn.map(\.dot).min()! - 27) < 1e-9)
        #expect(abs(drawn[0].line - 18) < 1e-9)
        #expect(abs(drawn[0].dot - 39) < 1e-9)
    }

    @Test("连着按几下，每次都从画面上的大小接着走，最后停在平时的大小", arguments: styles)
    func repeatedTouches(_ style: Style) {
        for scale in Self.scales {
            let resting = Self.sizes(style, expansion: 0, scale: scale)
            var expansion: CGFloat = 0
            var previous = resting
            for (isPressed, frames) in [(true, 6), (false, 9), (true, 14), (false, 30), (true, 3), (false, 2), (true, 36), (false, 36)] {
                let from = expansion
                let target: CGFloat = isPressed ? 1 : 0
                var leg = [previous]
                for frame in 0...frames {
                    expansion = target + (from - target) * Self.remaining(at: Double(frame) / 120)
                    leg.append(Self.sizes(style, expansion: expansion, scale: scale))
                }
                #expect(zip(leg[0], leg[1]).allSatisfy { abs($0 - $1) < 1e-9 }, "接手时不跳")
                #expect(Self.isSteady(leg, shrinking: !isPressed), "\(scale) 倍")
                previous = leg[leg.count - 1]
            }
            #expect(previous == resting)
        }
    }

    @Test("收回途中音量在变，圆钮挪位置但始终是正圆，大小照样一路收到底", arguments: styles)
    func volumeChangesWhileShrinking(_ style: Style) {
        for scale in Self.scales {
            // 音量走系统的 16 档。后两条轨道的长度、起点带着三分之一点，圆钮的边常常正好碰上半个像素，
            // 直接取整会让 27 个像素的圆钮忽而 26、忽而 28 个像素宽。
            for (start, length) in [(24.0, 240.0), (36 + 1.0 / 3, 240), (12, 218 + 2.0 / 3)] {
                let origin = CGPoint(x: start, y: 24)
                let drawn = Self.frames.enumerated().map { index, expansion in
                    Self.sizes(style, expansion: expansion, scale: scale, start: origin, filled: CGFloat(length) * CGFloat(index % 17) / 16)
                }
                let resting = Self.sizes(style, expansion: 0, scale: scale, start: origin)
                #expect(Self.isSteady(drawn, shrinking: true), "\(scale) 倍，长 \(length)")
                #expect(zip(drawn[drawn.count - 1], resting).allSatisfy { abs($0 - $1) < 1e-9 })
                if style.knob != nil {
                    #expect(drawn.allSatisfy { abs($0[3] - $0[4]) < 1e-9 }, "\(scale) 倍，长 \(length)")
                }
            }
        }
    }

    @Test("停下来的两头边缘都落在像素上，两头之间按比例过渡、不取整", arguments: styles)
    func onlyTheSettledSizesAreAligned(_ style: Style) {
        for scale in Self.scales {
            for isMirrored in [false, true] {
                let start = CGPoint(x: 36 + 1.0 / 3, y: 24)
                func rects(_ expansion: CGFloat) -> [CGRect] {
                    let geometry = VolumeTrackGeometry(start: start, isMirrored: isMirrored, expansion: expansion, scale: scale)
                    return [geometry.bar(from: 0, to: 100, height: style.height)]
                        + (style.knob.map { [geometry.knob(at: 100, diameter: $0)] } ?? [])
                }
                let resting = rects(0), active = rects(1)
                for rect in resting + active {
                    let across = [rect.minX, rect.maxX].map { (start.x + (isMirrored ? -$0 : $0)) * scale }
                    let along = [rect.minY, rect.maxY].map { (start.y + $0) * scale }
                    #expect((across + along).allSatisfy { abs($0 - $0.rounded()) < 1e-6 }, "\(scale) 倍")
                }
                for progress: CGFloat in [0.2, 0.5, 0.9] {
                    for (index, rect) in rects(progress).enumerated() {
                        let expected = resting[index].height + (active[index].height - resting[index].height) * progress
                        #expect(abs(rect.height - expected) < 1e-9)
                    }
                }
            }
        }
    }

    @Test("圆钮经过视图零点时保持正圆，左右填充都不多出一个像素")
    func knobAcrossZero() {
        let dot = Extent(resting: 9, active: 13)
        for scale in Self.scales {
            for mirrored in [false, true] {
                for startX: CGFloat in [0, 1 / 3, -1 / 3] {
                    let start = CGPoint(x: startX, y: 18)
                    for expansion: CGFloat in [0, 0.375, 1] {
                        let geometry = VolumeTrackGeometry(start: start, isMirrored: mirrored, expansion: expansion, scale: scale)
                        let expected = (9 + 4 * expansion) * scale
                        for x: CGFloat in [0, 1 / 3, 0.5, 2, 4, 5] {
                            let knob = geometry.knob(at: x, diameter: dot)
                            #expect(abs(knob.width * scale - expected) < 1e-9)
                            #expect(abs(knob.height * scale - expected) < 1e-9)
                        }
                    }
                }
            }
        }
    }

    @Test("负半像素与正半像素同向对齐，离开半像素后仍取最近的边")
    func pixelTies() {
        let geometry = VolumeTrackGeometry(start: CGPoint(x: 0, y: 18), isMirrored: false, expansion: 0, scale: 3)
        let knob = geometry.knob(at: 0, diameter: Extent(resting: 9, active: 13))
        #expect(abs(knob.minX * 3 + 13) < 1e-9)
        #expect(abs(knob.maxX * 3 - 14) < 1e-9)
        let height = Extent(resting: 4, active: 7)
        let bar = geometry.bar(from: -1.51 / 3, to: 1.49 / 3, height: height)
        #expect(abs(bar.minX * 3 + 2) < 1e-9)
        #expect(abs(bar.maxX * 3 - 1) < 1e-9)
    }

    @Test("无效区间不反向填充，非法坐标不画圆钮")
    func invalidPositionsDoNotDraw() {
        let height = Extent(resting: 4, active: 8)
        let geometry = VolumeTrackGeometry(start: .zero, isMirrored: true, expansion: 0.5, scale: 3)
        #expect(geometry.bar(from: 9, to: 2, height: height) == .zero)
        #expect(geometry.bar(from: 9, to: 9, height: height).isEmpty)
        #expect(geometry.bar(from: -.greatestFiniteMagnitude, to: .greatestFiniteMagnitude, height: height).isEmpty)
        #expect(geometry.bar(from: 0, to: .greatestFiniteMagnitude, height: height).isEmpty)
        for invalid: CGFloat in [.nan, .infinity, -.infinity] {
            #expect(geometry.knob(at: invalid, diameter: height).isEmpty)
            #expect(geometry.bar(from: invalid, to: 10, height: height).isEmpty)
            #expect(geometry.bar(from: 0, to: invalid, height: height).isEmpty)
        }
    }

    @Test("异常的比例和弹簧值按静止状态绘制，波浪线宽不受无效尺寸污染")
    func invalidMetrics() {
        for invalid: CGFloat in [.nan, .infinity, -.infinity] {
            let geometry = VolumeTrackGeometry(start: CGPoint(x: invalid, y: 18), isMirrored: false, expansion: invalid, scale: invalid)
            let height = Extent(resting: 4, active: invalid)
            #expect(geometry.progress == 0)
            #expect(geometry.size(height) == 4)
            #expect(geometry.bar(from: 0, to: 9.4, height: height) == CGRect(x: 0, y: -2, width: 9, height: 4))
            #expect(geometry.size(Extent(resting: invalid, active: 8)) == 0)
        }
        let halfway = VolumeTrackGeometry(start: .zero, isMirrored: false, expansion: 0.5, scale: 3)
        #expect(halfway.size(Extent(resting: -2, active: 8)) == 4)
    }

    @Test("弹簧给出不是数的值、比例还没拿到时按平时的样子画")
    func unusableInputFallsBackToRest() {
        let extent = Extent(resting: 4, active: 8)
        let geometry = VolumeTrackGeometry(start: .zero, isMirrored: false, expansion: .nan, scale: 0)
        #expect(geometry.progress == 0)
        #expect(geometry.bar(from: 0, to: 10, height: extent) == CGRect(x: 0, y: -2, width: 10, height: 4))
    }
}
