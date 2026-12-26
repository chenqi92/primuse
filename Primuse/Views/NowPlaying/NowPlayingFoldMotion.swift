import PrimuseKit
import QuartzCore
import SwiftUI

// iPhone Duo 内屏竖握，从摊平折到桌面半折（或反过来）途中播放页的立体动效（`TabletopFoldMotionPolicy`）：
// 铰链读数换成折叠量和「手在动」的活跃度，只喂给几个很小的姿态修饰符和下半屏上的影子，从不改版面。
// 版面照旧在系统报出折痕的那一刻离散地换（`NowPlayingView.playerArrangement`），换的那一下由锚点飞行接上。

/// 折叠动效的状态。只有姿态修饰符和影子读这两个值：读数到来时只有它们重算，变换逐帧插值，整页不跟着重算。
@MainActor @Observable
final class NowPlayingFoldMotion {
    /// 折叠量，0 摊平，1 到了桌面。
    var amount = 0.0
    var displayAngle = 90.0
    /// 活跃度，手在动时是 1，停手后落回 0。
    var energy = 0.0
    /// 调试扫角度（`PRIMUSE_DEBUG_HINGE_SWEEP`）时模拟系统报出折痕。正式构建里一直是假。
    var debugFoldsCanvas = false
    @ObservationIgnored var calibration = TabletopFoldMotionPolicy.Calibration()
    @ObservationIgnored var filter = TabletopFoldMotionPolicy.ReadingFilter()
    @ObservationIgnored var motionGate = TabletopFoldMotionPolicy.MotionGate()
    @ObservationIgnored var isEnabled = false
    @ObservationIgnored var settleTask: Task<Void, Never>?
    #if DEBUG
    @ObservationIgnored var lastLogged = 0.0
    #endif

    init() {}
}

extension NowPlayingFoldMotion {
    nonisolated static var now: Double { ProcessInfo.processInfo.systemUptime }

    /// 一次铰链读数。动效关着时只学标定；合上时回到原样（换屏的整屏归位归 `pmScreenChangeTransition`）。
    func receive(status: TabletopFoldMotionPolicy.HingeStatus, angle: Double, at time: Double = NowPlayingFoldMotion.now) {
        calibration.learn(status: status, angle: angle)
        if status == .partiallyOpen, angle.isFinite {
            let degrees = 180 - calibration.foldedDegrees(at: angle)
            if abs(displayAngle - degrees) >= 0.5 { displayAngle = degrees }
        } else if status != .partiallyOpen {
            displayAngle = 90
        }
        guard isEnabled else { return }
        guard status != .closed else {
            reset()
            return
        }
        guard filter.accepts(angle: angle, status: status, at: time) else { return }
        let amount = TabletopFoldMotionPolicy.foldAmount(angle: angle, calibration: calibration)
        withAnimation(.interactiveSpring(response: TabletopFoldMotionPolicy.readingResponse, dampingFraction: TabletopFoldMotionPolicy.readingDamping)) {
            self.amount = amount
        }
        // 手真的在动(不是拿稳时的抖动)才提起活跃度,停手 `idleDelay` 以后落回 0。
        if motionGate.registers(angle: angle) {
            if energy < 1 {
                withAnimation(.easeOut(duration: TabletopFoldMotionPolicy.energyRise)) { energy = 1 }
            }
            scheduleSettle()
        }
        #if DEBUG
        if time - lastLogged >= 0.1 {
            lastLogged = time
            plog("🪟 fold θ=\(String(format: "%.1f", angle))° u=\(String(format: "%.2f", amount)) \(status.rawValue)")
        }
        #endif
    }

    /// 停手 `idleDelay` 以后活跃度慢慢落回 0：装饰量都乘着它，画面回到版面本身。
    private func scheduleSettle() {
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(TabletopFoldMotionPolicy.idleDelay))
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: TabletopFoldMotionPolicy.energyDecay)) { self.energy = 0 }
            #if DEBUG
            plog("🪟 fold settle u=\(String(format: "%.2f", self.amount))")
            #endif
        }
    }

    /// 开关动效（减弱动态效果、低电量、发热、离开内屏竖握、播放页收起时关）。关掉时立刻回到原样。
    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if !enabled { reset() }
    }

    /// 不带动画地回到原样：换了屏、合上、动效关掉时，不和别的过渡叠在一起。
    func reset() {
        settleTask?.cancel()
        settleTask = nil
        filter = TabletopFoldMotionPolicy.ReadingFilter()
        motionGate = TabletopFoldMotionPolicy.MotionGate()
        guard amount != 0 || energy != 0 else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            amount = 0
            energy = 0
        }
    }
}

/// 播放页里一个零尺寸的视图：按条件开关动效、读铰链（iOS 27.1 起）、调试时合成读数，喂给 `NowPlayingFoldMotion`；
/// 顺带把这一刻的折叠姿态交给播放页（键怎么开合副栏要看它）。
struct NowPlayingFoldMotionDriver: View {
    let motion: NowPlayingFoldMotion
    /// 内屏竖握的 iPhone 画布，而且播放页露着。
    let isEligible: Bool
    let canvasSize: CGSize
    let posture: NowPlayingFoldPosture
    let onPostureChange: (NowPlayingFoldPosture) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermalState = ProcessInfo.processInfo.thermalState

    var body: some View {
        let enabled = TabletopFoldMotionPolicy.isEnabled(.init(
            isFoldableCanvas: isEligible,
            isVisible: true,
            reduceMotion: reduceMotion,
            isLowPower: isLowPower,
            isHot: thermalState == .serious || thermalState == .critical
        ))
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: enabled, initial: true) { _, enabled in motion.setEnabled(enabled) }
            // 换了屏（合上、展开）时不带动画地回到原样，整屏归位独占画面。
            .onChange(of: canvasSize) { motion.reset() }
            .onChange(of: posture, initial: true) { _, posture in onPostureChange(posture) }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name.NSProcessInfoPowerStateDidChange).receive(on: DispatchQueue.main)) { _ in
                isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
            .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification).receive(on: DispatchQueue.main)) { _ in
                thermalState = ProcessInfo.processInfo.thermalState
            }
            .onDisappear { motion.setEnabled(false) }
            .modifier(NowPlayingHingeReadings(motion: motion))
            #if DEBUG
            .task { await runDebugSweep() }
            #endif
    }

    #if DEBUG
    /// `PRIMUSE_DEBUG_HINGE_SWEEP`：合成一来一回的读数走和真读数同一条路，过阈值时模拟折痕；
    /// 每一遍记一行最长一帧与超出帧预算的总和（iOS）。
    private func runDebugSweep() async {
        let environment = ProcessInfo.processInfo.environment
        guard let sweep = TabletopFoldMotionPolicy.DebugSweep(specification: environment["PRIMUSE_DEBUG_HINGE_SWEEP"]) else { return }
        plog("🪟 fold sweep start \(sweep.from)°→\(sweep.to)° dur=\(sweep.duration)s hold=\(sweep.hold)s rate=\(sweep.rate)Hz fold≤\(sweep.foldAt)°")
        let start = NowPlayingFoldMotion.now
        var cycle = -1
        #if os(iOS)
        var probe: DebugFrameGapProbe?
        #endif
        while !Task.isCancelled {
            let elapsed = NowPlayingFoldMotion.now - start
            if sweep.isFinished(at: elapsed) { break }
            let current = Int(elapsed / sweep.cycleDuration)
            if current != cycle {
                #if os(iOS)
                if let probe {
                    let frames = probe.finishDetailed()
                    plog("🧪 fold sweep \(cycle) worst=\(frames.worst)ms over=\(frames.over)ms cpu=\(frames.mainCPU)ms")
                }
                let next = DebugFrameGapProbe()
                next.start()
                probe = next
                #endif
                cycle = current
            }
            let angle = sweep.angle(at: elapsed)
            let folds = sweep.foldsCanvas(at: angle)
            if motion.debugFoldsCanvas != folds { motion.debugFoldsCanvas = folds }
            motion.receive(status: sweep.status(at: angle), angle: angle)
            try? await Task.sleep(for: .seconds(sweep.interval))
        }
        motion.debugFoldsCanvas = false
        plog("🪟 fold sweep end")
    }
    #endif
}

/// iOS 27.1 起读铰链（`onHingeChange`，写法同 `PMHingeObservation`）。Xcode 27.0 构建与 iOS 27.1 以前原样返回。
private struct NowPlayingHingeReadings: ViewModifier {
    let motion: NowPlayingFoldMotion

    func body(content: Content) -> some View {
        #if os(iOS) && canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            content.onHingeChange { _, context in
                guard let hinge = context.hinge else { return }
                let reading = PMHingeReading(hinge)
                motion.receive(status: reading.status, angle: reading.degrees)
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// 折叠动效里一块东西的姿态：近景（封面、MV 画面、书封、台标）以底边为轴往后仰、略缩、往折痕沉；
/// 中景（歌词那一栏）只沉一半。只在这一层读 `NowPlayingFoldMotion`，变换逐帧插值。
struct NowPlayingFoldPose: ViewModifier {
    enum Role {
        case near
        case lyrics
    }

    let motion: NowPlayingFoldMotion
    var role: Role = .near
    /// 后仰的轴（这一层自己的坐标）：封面层整页大小时给封面底边的中点；nil 是这一块自己的底边。
    var axis: CGPoint?

    func body(content: Content) -> some View {
        content.modifier(NowPlayingFoldPoseEffect(
            amount: motion.amount,
            energy: motion.energy,
            axis: axis ?? .zero,
            usesOwnBottom: axis == nil,
            role: role
        ))
    }
}

/// 姿态的投影变换。插值的是折叠量、活跃度与轴，姿态每一帧现算（钟形在插值途中也是对的）。
struct NowPlayingFoldPoseEffect: GeometryEffect {
    var amount: Double
    var energy: Double
    var axis: CGPoint
    let usesOwnBottom: Bool
    let role: NowPlayingFoldPose.Role

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, CGPoint.AnimatableData> {
        get { AnimatablePair(AnimatablePair(amount, energy), axis.animatableData) }
        set {
            amount = newValue.first.first
            energy = newValue.first.second
            axis.animatableData = newValue.second
        }
    }

    nonisolated func effectValue(size: CGSize) -> ProjectionTransform {
        let pose = TabletopFoldMotionPolicy.pose(amount: amount, energy: energy)
        guard pose != .rest else { return ProjectionTransform() }
        switch role {
        case .lyrics:
            return ProjectionTransform(CGAffineTransform(translationX: 0, y: CGFloat(pose.lyricsSink)))
        case .near:
            let pivot = usesOwnBottom ? CGPoint(x: size.width / 2, y: size.height) : axis
            return ProjectionTransform(Self.transform(pose: pose, pivot: pivot))
        }
    }

    /// 绕 `pivot` 那条横线：先缩，再往后仰（上沿离人远，透视下变窄），再往折痕方向沉 `sink`。
    nonisolated static func transform(pose: TabletopFoldMotionPolicy.Pose, pivot: CGPoint) -> CATransform3D {
        var perspective = CATransform3DIdentity
        perspective.m34 = -1 / CGFloat(TabletopFoldMotionPolicy.perspectiveDistance)
        let scale = CGFloat(pose.scale)
        var transform = CATransform3DMakeTranslation(-pivot.x, -pivot.y, 0)
        transform = CATransform3DConcat(transform, CATransform3DMakeScale(scale, scale, 1))
        transform = CATransform3DConcat(transform, CATransform3DMakeRotation(CGFloat(-pose.tilt * .pi / 180), 1, 0, 0))
        transform = CATransform3DConcat(transform, perspective)
        return CATransform3DConcat(transform, CATransform3DMakeTranslation(pivot.x, pivot.y + CGFloat(pose.sink), 0))
    }
}

/// 桌面半折时封面投在下半屏上的影子：一块柔边的椭圆渐变（不做模糊），浓淡和长短跟着姿态走，停稳后看不见。
struct NowPlayingFoldShadow: View {
    let motion: NowPlayingFoldMotion
    let width: CGFloat

    var body: some View {
        Ellipse()
            .fill(EllipticalGradient(colors: [.black.opacity(0.9), .black.opacity(0)], center: .center))
            .frame(width: width, height: CGFloat(TabletopFoldMotionPolicy.shadowRestHeight + TabletopFoldMotionPolicy.shadowGrowth))
            .modifier(NowPlayingFoldShadowEffect(amount: motion.amount, energy: motion.energy))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct NowPlayingFoldShadowEffect: ViewModifier, Animatable {
    var amount: Double
    var energy: Double

    nonisolated var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(amount, energy) }
        set {
            amount = newValue.first
            energy = newValue.second
        }
    }

    func body(content: Content) -> some View {
        let pose = TabletopFoldMotionPolicy.pose(amount: amount, energy: energy)
        content
            .scaleEffect(
                x: 1,
                y: CGFloat(pose.shadowHeight / (TabletopFoldMotionPolicy.shadowRestHeight + TabletopFoldMotionPolicy.shadowGrowth)),
                anchor: .top
            )
            .opacity(pose.shadowOpacity)
    }
}
