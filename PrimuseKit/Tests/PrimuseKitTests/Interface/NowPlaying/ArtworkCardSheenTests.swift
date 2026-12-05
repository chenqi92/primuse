import Testing
@testable import PrimuseKit

@Suite("Artwork card edge sheen")
struct ArtworkCardSheenTests {
    private let spec = ArtworkCardSoftLookSpec.spec(isLight: false).sheen

    @Test("A cycle fades in, travels one clockwise lap, fades out and rests unseen")
    func cycleShape() {
        let travel = spec.travelFraction
        // 出发时看不见,停在出发点。
        #expect(spec.frame(phase: 0) == .init(turn: spec.startTurn, opacity: 0))
        // 淡入结束到淡出开始之间全亮,匀速转。
        let middle = spec.frame(phase: travel / 2)
        #expect(middle.opacity == 1)
        #expect(abs(middle.turn - (spec.startTurn + 0.5)) < 0.000_1)
        // 滑完一圈:转了整整一圈、看不见;停歇时一直停在那里(和出发点同一个角度)。
        #expect(spec.frame(phase: travel) == .init(turn: spec.startTurn + 1, opacity: 0))
        #expect(spec.frame(phase: (travel + 1) / 2) == .init(turn: spec.startTurn + 1, opacity: 0))
        #expect(spec.frame(phase: 1) == .init(turn: spec.startTurn + 1, opacity: 0))
        // 滑动时只往前转,亮度先升后降。
        var previous = spec.frame(phase: 0)
        var peaked = false
        for step in 1...200 {
            let phase = travel * Double(step) / 200
            let current = spec.frame(phase: phase)
            #expect(current.turn >= previous.turn)
            #expect(current.opacity >= 0 && current.opacity <= 1)
            if current.opacity < previous.opacity { peaked = true }
            if peaked { #expect(current.opacity <= previous.opacity) }
            previous = current
        }
        #expect(peaked)
    }

    @Test("Elapsed time wraps into cycles and nothing shows before the start")
    func elapsedWraps() {
        #expect(spec.frame(elapsed: -1).opacity == 0)
        #expect(spec.frame(elapsed: .nan).opacity == 0)
        #expect(spec.frame(elapsed: .infinity).opacity == 0)
        let inFirst = spec.frame(elapsed: spec.period * 0.3)
        let inThird = spec.frame(elapsed: spec.period * 2.3)
        #expect(abs(inFirst.turn - inThird.turn) < 0.000_1)
        #expect(abs(inFirst.opacity - inThird.opacity) < 0.000_1)
    }

    @Test("The sweep is slow and capped well below the display rate")
    func pacing() {
        #expect(spec.period >= 10)
        // 滑一圈至少六七秒,中间停几秒。
        #expect(spec.period * spec.travelFraction >= 6)
        #expect(spec.period * (1 - spec.travelFraction) >= 3)
        #expect(spec.framesPerSecond > 0 && spec.framesPerSecond <= 30)
        // 从左上角出发。
        #expect(spec.startTurn == 0.125)
    }

    @Test("The gradient holds one soft, narrow highlight and is clear elsewhere")
    func stops() {
        let stops = spec.stops
        #expect(stops.first == .init(location: 0, opacity: 0))
        #expect(stops.last == .init(location: 1, opacity: 0))
        #expect(zip(stops, stops.dropFirst()).allSatisfy { $0.location <= $1.location })
        let brightest = stops.max { $0.opacity < $1.opacity }
        #expect(brightest?.location == 0.5)
        #expect(brightest?.opacity == spec.peakOpacity)
        // 左右对称,亮的那一段不超过一圈的 arc。
        let lit = stops.filter { $0.opacity > 0 }
        #expect((lit.map(\.location).max() ?? 0) - (lit.map(\.location).min() ?? 1) < spec.arc)
        for stop in lit {
            let mirror = stops.first { abs($0.location - (1 - stop.location)) < 0.000_1 }
            #expect(mirror.map { abs($0.opacity - stop.opacity) < 0.000_1 } == true)
        }
        #expect(spec.arc <= 0.2)
    }

    @Test("Core Animation keyframes follow the same curve as the SwiftUI timeline")
    func keyframesMatchFrames() {
        let keyframes = spec.keyframes()
        #expect(keyframes.keyTimes.first == 0)
        #expect(keyframes.keyTimes.last == 1)
        #expect(keyframes.keyTimes.count == keyframes.turns.count)
        #expect(keyframes.keyTimes.count == keyframes.opacities.count)
        #expect(zip(keyframes.keyTimes, keyframes.keyTimes.dropFirst()).allSatisfy { $0 < $1 })
        // 拐点都在里面:淡入结束、淡出开始、滑动结束。
        for corner in [spec.fadeFraction, spec.travelFraction - spec.fadeFraction, spec.travelFraction] {
            #expect(keyframes.keyTimes.contains { abs($0 - corner) < 0.000_001 })
        }
        // 关键帧之间线性插值,和逐帧算出来的差得很少。
        for step in 0...997 {
            let phase = Double(step) / 997
            let index = max(0, (keyframes.keyTimes.lastIndex { $0 <= phase } ?? 0))
            let next = min(index + 1, keyframes.keyTimes.count - 1)
            let span = keyframes.keyTimes[next] - keyframes.keyTimes[index]
            let t = span > 0 ? (phase - keyframes.keyTimes[index]) / span : 0
            let turn = keyframes.turns[index] + (keyframes.turns[next] - keyframes.turns[index]) * t
            let opacity = keyframes.opacities[index] + (keyframes.opacities[next] - keyframes.opacities[index]) * t
            let exact = spec.frame(phase: phase)
            #expect(abs(turn - exact.turn) < 0.001)
            #expect(abs(opacity - exact.opacity) < 0.03)
        }
        // 一轮首尾差整整一圈,重复时看不出接缝,而且两头都看不见。
        #expect(abs((keyframes.turns.last ?? 0) - (keyframes.turns.first ?? 0) - 1) < 0.000_1)
        #expect(keyframes.opacities.first == 0)
        #expect(keyframes.opacities.last == 0)
    }

    @Test("Odd settings stay inside their ranges")
    func clamping() {
        let odd = ArtworkCardSheenSpec(peakOpacity: 3, arc: .nan, period: 10, travelFraction: 2, fadeFraction: 0.9)
        #expect(odd.stops.allSatisfy { $0.opacity >= 0 && $0.opacity <= 1 })
        let half = odd.frame(phase: 0.5)
        #expect(half.opacity == 1)
        #expect(odd.frame(phase: 0).opacity == 0)
        let none = ArtworkCardSheenSpec(peakOpacity: 0.5, period: 0)
        #expect(none.frame(elapsed: 3).opacity == 0)
    }
}
