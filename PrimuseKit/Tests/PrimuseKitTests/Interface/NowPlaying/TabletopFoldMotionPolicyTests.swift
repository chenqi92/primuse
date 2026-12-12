import Foundation
import Testing
@testable import PrimuseKit

@Suite("桌面半折的铰链动效")
struct TabletopFoldMotionPolicyTests {
    private typealias Policy = TabletopFoldMotionPolicy

    @Test("没学到读数时按 180 是摊平、角度越小越合；死区以内是平,离摊平 75° 到了桌面")
    func defaultMapping() {
        let calibration = Policy.Calibration()
        #expect(Policy.foldAmount(angle: 180, calibration: calibration) == 0)
        #expect(Policy.foldAmount(angle: 180 - Policy.flatDeadZone, calibration: calibration) == 0)
        #expect(Policy.foldAmount(angle: 105, calibration: calibration) == 1)
        #expect(Policy.foldAmount(angle: 60, calibration: calibration) == 1)
        let middle = Policy.foldAmount(angle: 140, calibration: calibration)
        #expect(middle > 0 && middle < 1)
        // 越合折叠量越大。
        var previous = -1.0
        for angle in stride(from: 180.0, through: 90, by: -2) {
            let amount = Policy.foldAmount(angle: angle, calibration: calibration)
            #expect(amount >= previous)
            previous = amount
        }
        #expect(Policy.foldAmount(angle: .nan, calibration: calibration) == 0)
    }

    @Test("按读数学方向:完全打开报 0、合上报 180 时反过来算")
    func learnsTheDirection() {
        var calibration = Policy.Calibration()
        calibration.learn(status: .fullyOpen, angle: 0)
        calibration.learn(status: .closed, angle: 180)
        #expect(calibration.flatAngle == 0)
        #expect(calibration.closingSign == 1)
        #expect(Policy.foldAmount(angle: 0, calibration: calibration) == 0)
        #expect(Policy.foldAmount(angle: 75, calibration: calibration) == 1)
        #expect(Policy.foldAmount(angle: -10, calibration: calibration) == 0)
        // 半开的读数不改标定。
        calibration.learn(status: .partiallyOpen, angle: 120)
        #expect(calibration.flatAngle == 0)
    }

    @Test("读数过滤:状态变了一定发,角度变太少或隔得太近的丢掉")
    func readingFilter() {
        var filter = Policy.ReadingFilter()
        // `accepts` 会改过滤器自己,先取结果再比(`#expect` 里不能调改值的方法)。
        let decisions = [
            filter.accepts(angle: 180, status: .fullyOpen, at: 0),
            filter.accepts(angle: 179.9, status: .partiallyOpen, at: 0.001),
            filter.accepts(angle: 179.7, status: .partiallyOpen, at: 0.1),
            filter.accepts(angle: 170, status: .partiallyOpen, at: 0.01),
            filter.accepts(angle: 170, status: .partiallyOpen, at: 0.2),
            filter.accepts(angle: .nan, status: .partiallyOpen, at: 1),
        ]
        #expect(decisions == [true, true, false, false, true, false])
    }

    @Test("手稳着时的抖动不算在动,离上次变了 2° 以上才算")
    func motionGate() {
        var gate = Policy.MotionGate()
        let moves = [180.0, 179, 177.5, 176, 175, 175.5, .nan].map { gate.registers(angle: $0) }
        #expect(moves == [false, false, true, false, true, false, false])
    }

    @Test("姿态两端和停手后都回到原样,中间最大,而且连续")
    func poseIsABellThatSettles() {
        #expect(Policy.pose(amount: 0, energy: 1) == .rest)
        #expect(Policy.pose(amount: 1, energy: 1) == .rest)
        #expect(Policy.pose(amount: 0.5, energy: 0) == .rest)
        let peak = Policy.pose(amount: 0.5, energy: 1)
        #expect(abs(peak.tilt + Policy.maximumTilt) < 0.000_001)
        #expect(abs(peak.sink - Policy.maximumSink) < 0.000_001)
        #expect(abs(peak.lyricsSink - Policy.maximumSink * Policy.lyricsSinkFraction) < 0.000_001)
        #expect(abs(peak.scale - (1 - Policy.maximumShrink)) < 0.000_001)
        #expect(abs(peak.shadowOpacity - Policy.shadowMaximumOpacity) < 0.000_001)
        // 版式切换那一刻折叠量不变,姿态就不变;折叠量一点点变,姿态也只一点点变。
        var previous = Policy.pose(amount: 0, energy: 1)
        for step in 1...200 {
            let pose = Policy.pose(amount: Double(step) / 200, energy: 1)
            #expect(abs(pose.tilt - previous.tilt) < 0.2)
            #expect(abs(pose.sink - previous.sink) < 0.3)
            #expect(pose.tilt <= 0 && pose.scale <= 1 && pose.sink >= 0)
            previous = pose
        }
        #expect(Policy.pose(amount: .nan, energy: .infinity) == .rest)
    }

    @Test("减弱动态效果、低电量、发热、不是内屏竖握、播放页没露着时不动")
    func enabledConditions() {
        let on = Policy.Conditions(isFoldableCanvas: true, isVisible: true, reduceMotion: false, isLowPower: false, isHot: false)
        #expect(Policy.isEnabled(on))
        var off = on
        off.reduceMotion = true
        #expect(!Policy.isEnabled(off))
        off = on
        off.isLowPower = true
        #expect(!Policy.isEnabled(off))
        off = on
        off.isHot = true
        #expect(!Policy.isEnabled(off))
        off = on
        off.isFoldableCanvas = false
        #expect(!Policy.isEnabled(off))
        off = on
        off.isVisible = false
        #expect(!Policy.isEnabled(off))
    }

    @Test("调试扫角度:一来一回,过阈值才模拟折痕")
    func debugSweep() throws {
        #expect(Policy.DebugSweep(specification: nil) == nil)
        #expect(Policy.DebugSweep(specification: "0") == nil)
        #expect(Policy.DebugSweep(specification: "bogus") == nil)
        let standard = try #require(Policy.DebugSweep(specification: "1"))
        #expect(standard == Policy.DebugSweep())
        #expect(standard.angle(at: 0) == 180)
        #expect(standard.angle(at: standard.duration) == 95)
        #expect(standard.angle(at: standard.duration + standard.hold / 2) == 95)
        #expect(standard.angle(at: standard.cycleDuration - 0.01) == 180)
        let halfway = standard.angle(at: standard.duration / 2)
        #expect(halfway < 180 && halfway > 95)
        #expect(standard.status(at: 180) == .fullyOpen)
        #expect(standard.status(at: 150) == .partiallyOpen)
        #expect(standard.foldsCanvas(at: 160))
        #expect(!standard.foldsCanvas(at: 175))
        #expect(!standard.isFinished(at: 1_000))

        let custom = try #require(Policy.DebugSweep(specification: "from=170, to=100,dur=2,hold=0.5,rate=10,count=3,fold=150"))
        #expect(custom.from == 170 && custom.to == 100 && custom.duration == 2 && custom.hold == 0.5)
        #expect(custom.rate == 10 && custom.count == 3 && custom.foldAt == 150)
        #expect(abs(custom.interval - 0.1) < 0.000_001)
        #expect(!custom.isFinished(at: 3 * custom.cycleDuration - 0.1))
        #expect(custom.isFinished(at: 3 * custom.cycleDuration))
    }
}
