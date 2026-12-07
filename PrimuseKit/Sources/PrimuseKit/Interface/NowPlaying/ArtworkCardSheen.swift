import Foundation

/// 柔光卡片边缘的流光:一小段柔和的白光顺时针沿卡片边缘滑过一圈,开头淡入、结尾淡出,然后停一会儿再来。
/// 绘制层都是同一个画法:一张锥形渐变(高光在渐变正中,两头透明)围着卡片中心转,用边缘那一圈做蒙版。
/// 只有渐变在转,蒙版和渐变本身不重画;UIKit 宿主用 Core Animation 关键帧(`keyframes`),
/// SwiftUI 与 Mac 用限帧的时间线按 `frame(elapsed:)` 取值,两边取的是同一条曲线。
public struct ArtworkCardSheenSpec: Equatable, Sendable {
    /// 高光最亮处的不透明度(白色)。
    public var peakOpacity: Double
    /// 高光从透明到透明占一圈的多少(0…1)。
    public var arc: Double
    /// 一轮多少秒:滑过一圈,再停一会儿。
    public var period: Double
    /// 一轮里滑动占多少,剩下的时间看不见。
    public var travelFraction: Double
    /// 滑动的开头、结尾各用一轮里的多少来淡入、淡出。
    public var fadeFraction: Double
    /// 出发时渐变转了多少圈。渐变不转(0)时高光在左边正中,顺时针为正;1/8 圈是左上角。
    public var startTurn: Double
    /// 慢慢滑动用不着 120Hz:每秒最多画多少帧。
    public var framesPerSecond: Int
    /// 落到卡片位、开始播放后过多久才开始(不和飞行、浮起叠在一起)。
    public var startDelay: Double

    public init(
        peakOpacity: Double,
        arc: Double = 0.16,
        period: Double = 14,
        travelFraction: Double = 0.65,
        fadeFraction: Double = 0.1,
        startTurn: Double = 0.125,
        framesPerSecond: Int = 30,
        startDelay: Double = 0.5
    ) {
        self.peakOpacity = peakOpacity
        self.arc = arc
        self.period = period
        self.travelFraction = travelFraction
        self.fadeFraction = fadeFraction
        self.startTurn = startTurn
        self.framesPerSecond = framesPerSecond
        self.startDelay = startDelay
    }

    /// 一轮里的某一刻:渐变转了多少圈,整道光多亮(0…1,再乘色标里的不透明度)。
    public struct Frame: Equatable, Sendable {
        public var turn: Double
        public var opacity: Double

        public init(turn: Double, opacity: Double) {
            self.turn = turn
            self.opacity = opacity
        }
    }

    /// 锥形渐变的一个色标:位置(0…1,一圈)与白色的不透明度。
    public struct Stop: Equatable, Sendable {
        public var location: Double
        public var opacity: Double

        public init(location: Double, opacity: Double) {
            self.location = location
            self.opacity = opacity
        }
    }

    /// 一轮的关键帧:时刻(0…1)、转了多少圈、多亮,给 Core Animation 线性插值用。
    public struct Keyframes: Equatable, Sendable {
        public var keyTimes: [Double]
        public var turns: [Double]
        public var opacities: [Double]
    }

    private var travel: Double { min(max(travelFraction.isFinite ? travelFraction : 1, 0.05), 1) }
    private var fade: Double { min(max(fadeFraction.isFinite ? fadeFraction : 0, 0), travel / 2) }

    /// 从开始滑动算起第 `elapsed` 秒的样子。还没到开始的时候(负数)看不见、停在出发点。
    public func frame(elapsed: Double) -> Frame {
        guard elapsed.isFinite, elapsed >= 0, period > 0 else { return Frame(turn: startTurn, opacity: 0) }
        return frame(phase: elapsed.truncatingRemainder(dividingBy: period) / period)
    }

    /// 一轮里 `phase`(0…1)处的样子。滑动时匀速转一圈,停歇时停在转完一圈的位置(和出发点是同一个角度)。
    public func frame(phase: Double) -> Frame {
        let phase = min(max(phase.isFinite ? phase : 0, 0), 1)
        guard phase < travel else { return Frame(turn: startTurn + 1, opacity: 0) }
        let turn = startTurn + phase / travel
        guard fade > 0 else { return Frame(turn: turn, opacity: 1) }
        let ramp = min(phase / fade, (travel - phase) / fade, 1)
        return Frame(turn: turn, opacity: ramp * ramp * (3 - 2 * ramp))
    }

    /// 锥形渐变的色标:高光在 0.5(渐变不转时的左边正中),往两边按 smoothstep 淡到透明,其余一圈透明。
    public var stops: [Stop] {
        let half = min(max(arc.isFinite ? arc : 0, 0.01), 0.9) / 2
        let peak = min(max(peakOpacity.isFinite ? peakOpacity : 0, 0), 1)
        var stops = [Stop(location: 0, opacity: 0)]
        for step in -4...4 {
            let t = 1 - Double(abs(step)) / 4
            stops.append(Stop(location: 0.5 + Double(step) / 4 * half, opacity: peak * t * t * (3 - 2 * t)))
        }
        stops.append(Stop(location: 1, opacity: 0))
        return stops
    }

    /// 把一轮均匀取 `samples` 段,再加上淡入结束、淡出开始、滑动结束这几个拐点,线性插值时和 `frame(phase:)` 对得上。
    public func keyframes(samples: Int = 60) -> Keyframes {
        let count = max(samples, 2)
        var times = Set((0...count).map { Double($0) / Double(count) })
        times.formUnion([fade, travel - fade, travel].filter { $0 > 0 && $0 < 1 })
        var keyTimes: [Double] = []
        var turns: [Double] = []
        var opacities: [Double] = []
        for time in times.sorted() {
            let sample = self.frame(phase: time)
            keyTimes.append(time)
            turns.append(sample.turn)
            opacities.append(sample.opacity)
        }
        return Keyframes(keyTimes: keyTimes, turns: turns, opacities: opacities)
    }
}
