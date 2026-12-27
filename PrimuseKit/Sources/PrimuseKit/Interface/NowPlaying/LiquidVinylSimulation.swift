import Foundation
import simd

/// 屏幕当前界面朝向，用于把硬件加速度计/陀螺仪的设备坐标重力与线性加速度精确投影至圆盘屏幕坐标（`+x` 向右，`+y` 向下）。
public enum VinylScreenOrientation: Int, Sendable {
    case portrait = 0
    case portraitUpsideDown = 1
    case landscapeRight = 2
    case landscapeLeft = 3
}

/// 液态流光胶（`VinylPressingStyle.liquidCore`）单帧预计算流体参数包，直接映射至 Metal Uniforms。
public struct LiquidVinylFrameState: Equatable, Sendable {
    public struct DropletPack: Equatable, Sendable {
        public var d0: SIMD4<Float>
        public var d1: SIMD4<Float>
        public var d2: SIMD4<Float>
        public var d3: SIMD4<Float>
        public var d4: SIMD4<Float>
        public var d5: SIMD4<Float>
        public var d6: SIMD4<Float>
        public var d7: SIMD4<Float>

        public static let zero = Self(
            d0: .zero, d1: .zero, d2: .zero, d3: .zero,
            d4: .zero, d5: .zero, d6: .zero, d7: .zero
        )

        public var array: [SIMD4<Float>] {
            [d0, d1, d2, d3, d4, d5, d6, d7]
        }
    }

    /// `xy = poolDir`（主液池重力+离心平衡法向），`zw = tangentDir`（液面切向）。
    public var axes: SIMD4<Float>
    /// `x = amp1`, `y = amp2`, `z = wallCrestAmp`, `w = flatness`（`0` 为竖持/斜持重力聚拢，`0...0.86` 为平放桌面时的 360° 环形铺展度）。
    public var wave: SIMD4<Float>
    /// `x = phase1`, `y = phase2`, `z = phase3`, `w = bubbleDriftPhase`（无理数频比推进，永不重复）。
    public var phases: SIMD4<Float>
    /// 经非对称快攻慢放滤波后的连续低频包络（消除 25Hz 频谱离散跳变导致的画面顿挫）。
    public var smoothedBass: Float
    /// 8 颗具备独立随机生成、沿壁攀爬、重力失速脱离、跨腔滴落与重吸收生命周期的液滴（`xy=圆心, z=半径平方, w=双色偏置`）。
    public var droplets: DropletPack

    public static let idle = Self(
        axes: SIMD4<Float>(0, 1, 1, 0),
        wave: .zero,
        phases: .zero,
        smoothedBass: 0,
        droplets: .zero
    )
}

/// 液态流光夹层黑胶的非周期随机流体物理模拟器（纯值类型，CPU 每帧耗时 < 0.015ms，零堆分配）：
/// - 采用 Ornstein-Uhlenbeck 连续随机湍流力矩 + 启停惯性涌浪 + 无理数频率比（`1 : √2 : φ`）推进主液池晃动，彻底消除固定周期循环；
/// - 8 颗粘滞液滴各自按随机质量、随机壁面附着力、随机存活时长与双色浓度演化：轻质小液珠可随旋转越过 12 点钟顶弧滑落，重质大液团攀爬至半途失速脱离外沿、在重力牵引下横穿透明亚克力空腔滴回液池并重新随机生成；
/// - 对外部离散频谱低频做连续包络平滑与瞬态脉冲检测，既响应鼓点溅射，又绝不产生离散跳帧。
public struct LiquidVinylSimulation: Sendable {
    private struct Droplet: Sendable {
        var angle: Float
        var angularVelocity: Float
        var radius: Float
        var radialVelocity: Float
        var baseSize: Float
        var adhesion: Float
        var wobbleFreq: Float
        var wobblePhase: Float
        var tintBias: Float
        var age: Float
        var maxLifetime: Float
        var hasLeftPool: Bool
    }

    private static let twoPi: Float = .pi * 2.0
    private static let sqrt2: Float = 1.41421356
    private static let goldenRatio: Float = 1.61803399

    private var rngState: UInt64
    private var fastBass: Float = 0
    private var slowBass: Float = 0
    private var smoothedBass: Float = 0
    private var lastSpinVelocity: Float = 0

    private var sloshAngle: Float = 0
    private var sloshVelocity: Float = 0
    private var poolGravityAngle: Float = 0
    private var smoothedFlatness: Float = 0
    private var ouTurbulence: Float = 0
    private var ampWander1: Float = 0
    private var ampWander2: Float = 0

    private var phase1: Float = 0
    private var phase2: Float = 0
    private var phase3: Float = 0
    private var bubbleDrift: Float = 0
    private var nextSplashCountdown: Float = 0.85

    private var droplets: [Droplet] = []

    public init(randomSeed: UInt64 = UInt64.random(in: 1...UInt64.max)) {
        self.rngState = randomSeed == 0 ? 0x9E37_79B9_7F4A_7C15 : randomSeed
        reseed(self.rngState)
    }

    /// 切歌或首次起播时注入新随机种子，使每次播放的液滴群大小、粘滞度与波相组合完全不同。
    public mutating func reseed(_ seed: UInt64? = nil) {
        if let seed {
            rngState = seed == 0 ? 0xBF58_476D_1CE4_E5B9 : seed
        } else {
            rngState ^= UInt64.random(in: 1...UInt64.max)
            _ = nextUnit()
        }
        phase1 = nextRange(0, Self.twoPi)
        phase2 = nextRange(0, Self.twoPi)
        phase3 = nextRange(0, Self.twoPi)
        bubbleDrift = nextRange(0, 100.0)
        ouTurbulence = nextRange(-0.12, 0.12)
        sloshAngle = nextRange(-0.08, 0.08)
        sloshVelocity = nextRange(-0.18, 0.18)
        nextSplashCountdown = nextRange(0.45, 1.35)

        if droplets.count != 8 {
            droplets = Array(repeating: makeFreshDroplet(initialSpread: true, climbAngle: 0.42, impulse: 0), count: 8)
        }
        for idx in 0..<8 {
            var d = makeFreshDroplet(initialSpread: true, climbAngle: 0.42, impulse: 0)
            // 初始错开各液滴生命周期与角度，开场即呈现自然错落分布而非整齐列队。
            d.angle = nextRange(0.35, Self.twoPi - 0.35)
            d.age = d.maxLifetime * nextRange(0.12, 0.72)
            d.hasLeftPool = cosf(d.angle) < 0.25
            droplets[idx] = d
        }
    }

    /// 将 CoreMotion 设备坐标系下的向量（`+X` 机身右侧，`+Y` 机身听筒顶边）映射为当前界面朝向的圆盘屏幕向量（`+x` 屏幕向右，`+y` 屏幕向下）。
    public static func projectDeviceVectorToScreen(
        x: Double,
        y: Double,
        orientation: VinylScreenOrientation
    ) -> SIMD2<Float> {
        switch orientation {
        case .portrait:
            return SIMD2<Float>(Float(x), Float(-y))
        case .portraitUpsideDown:
            return SIMD2<Float>(Float(-x), Float(y))
        case .landscapeRight:
            // 听筒在左、原机身底边在右：屏幕向右为设备 -Y，屏幕向下为设备 -X
            return SIMD2<Float>(Float(-y), Float(-x))
        case .landscapeLeft:
            // 听筒在右、原机身底边在左：屏幕向右为设备 +Y，屏幕向下为设备 +X
            return SIMD2<Float>(Float(y), Float(x))
        }
    }

    public mutating func step(
        dt rawDt: Double,
        spinVelocity rawVel: Double,
        spinOmega rawOmega: Double,
        rawBass: Float,
        gravityScreen: SIMD2<Float> = SIMD2<Float>(0, 1),
        gravityZ: Float = 0,
        userAccelScreen: SIMD2<Float> = .zero
    ) -> LiquidVinylFrameState {
        let dt = Float(min(max(rawDt, 1.0 / 240.0), 0.05))
        let vel = min(max(Float(rawVel), 0), 1)
        let omega = max(Float(rawOmega), 0.4)
        let clampedBass = rawBass.isFinite ? min(max(rawBass, 0), 1) : 0

        // 0. 融合真机 360° 重力矢量与手部晃动达朗贝尔惯性力（加速向右甩时液体因惯性先向左涌动，停手瞬间反向拍击飞溅）
        let safeG = SIMD2<Float>(
            gravityScreen.x.isFinite ? gravityScreen.x : 0,
            gravityScreen.y.isFinite ? gravityScreen.y : 1
        )
        let safeAccel = SIMD2<Float>(
            userAccelScreen.x.isFinite ? min(max(userAccelScreen.x, -2.2), 2.2) : 0,
            userAccelScreen.y.isFinite ? min(max(userAccelScreen.y, -2.2), 2.2) : 0
        )
        let effG = safeG - safeAccel * 0.92
        let inPlaneMag = simd_length(effG)
        let shakeMag = simd_length(safeAccel)

        let rawFlatTarget: Float = (inPlaneMag < 0.30 && abs(gravityZ) > 0.80)
            ? min(0.86, max(0, (0.30 - inPlaneMag) * 3.0))
            : 0
        smoothedFlatness += (rawFlatTarget - smoothedFlatness) * (1.0 - expf(-dt * 5.2))

        var gravityAngImpulse: Float = 0
        if inPlaneMag > 0.06 {
            let targetGravAngle = atan2f(-effG.x, effG.y)
            let rawDiff = targetGravAngle - poolGravityAngle
            let shortestDiff = atan2f(sinf(rawDiff), cosf(rawDiff))
            let followStep = shortestDiff * min(1.0, dt * 8.6)
            let nextAng = poolGravityAngle + followStep
            poolGravityAngle = atan2f(sinf(nextAng), cosf(nextAng))
            gravityAngImpulse = shortestDiff
        }
        let gScale = min(max(inPlaneMag, 0.08), 1.45)

        // 1. 非对称低频包络滤波 + 鼓点瞬态提取（彻底消除 25Hz 离散频谱采样引起的跳帧）
        let fastAlpha = 1.0 - expf(-dt * 22.0)
        let slowAlpha = 1.0 - expf(-dt * 3.8)
        fastBass += (clampedBass - fastBass) * fastAlpha
        slowBass += (clampedBass - slowBass) * slowAlpha

        let smoothTau: Float = clampedBass > smoothedBass ? 18.0 : 5.2
        smoothedBass += (clampedBass - smoothedBass) * (1.0 - expf(-dt * smoothTau))
        let bassImpulse = max(0, fastBass - slowBass)

        // 2. Ornstein-Uhlenbeck 随机湍流 + 启停惯性激波 + 手机倾转/摇晃惯性力矩驱动的非周期主液池晃动
        let accel = (vel - lastSpinVelocity) / max(dt, 0.002)
        lastSpinVelocity = vel

        let sqrtDt = sqrtf(dt)
        ouTurbulence += (-ouTurbulence * 1.65) * dt + nextGaussianApprox() * 0.52 * sqrtDt
        ampWander1 += (-ampWander1 * 0.85) * dt + nextGaussianApprox() * 0.24 * sqrtDt
        ampWander2 += (-ampWander2 * 1.15) * dt + nextGaussianApprox() * 0.28 * sqrtDt

        let springK: Float = (3.8 + gScale * 1.4) + vel * 1.6
        let damping: Float = 1.75 + vel * 0.65
        let currentTangent = SIMD2<Float>(cosf(poolGravityAngle), sinf(poolGravityAngle))
        let shakeTorque = simd_dot(safeAccel, currentTangent) * 2.1 + gravityAngImpulse * 2.35
        let randomTorque = ouTurbulence * (0.35 + 0.85 * vel + min(shakeMag, 0.8) * 0.6)
            + accel * 0.16
            + shakeTorque
            + bassImpulse * nextRange(0.35, 1.15) * (nextUnit() > 0.32 ? 1.0 : -0.7)
        sloshVelocity += (-springK * sloshAngle - damping * sloshVelocity + randomTorque) * dt
        sloshAngle = min(max(sloshAngle + sloshVelocity * dt, -0.44), 0.44)

        let viscousClimb = vel * 0.64 * min(1.0, 0.32 + 0.68 * gScale)
        let climb = poolGravityAngle + viscousClimb + sloshAngle + smoothedBass * 0.085
        let pX = -sinf(climb)
        let pY = cosf(climb)
        let axes = SIMD4<Float>(pX, pY, pY, -pX)

        // 3. 无理数频率比（1 : √2 : φ）液面波相推进，叠加随机波幅游走与晃动激波，数学上永不闭合循环
        let motionBoost = min(shakeMag * 1.8 + abs(gravityAngImpulse) * 0.9, 1.6)
        let baseWaveSpeed: Float = 1.25 + vel * 2.35 + smoothedBass * 0.85 + motionBoost
        phase1 = (phase1 + dt * baseWaveSpeed * 1.0).truncatingRemainder(dividingBy: Self.twoPi * 64.0)
        phase2 = (phase2 + dt * baseWaveSpeed * Self.sqrt2 * (1.08 + 0.14 * ouTurbulence)).truncatingRemainder(dividingBy: Self.twoPi * 64.0)
        phase3 = (phase3 + dt * baseWaveSpeed * Self.goldenRatio * 0.62).truncatingRemainder(dividingBy: Self.twoPi * 64.0)
        bubbleDrift = (bubbleDrift + dt * (0.70 + vel * 1.55 + smoothedBass * 0.45 + motionBoost * 0.7)).truncatingRemainder(dividingBy: 512.0)

        let sloshExcite = min(0.045, abs(sloshAngle) * 0.09 + shakeMag * 0.035)
        let amp1 = max(0.016, 0.034 + 0.048 * vel + 0.020 * smoothedBass + sloshExcite + ampWander1 * 0.022)
        let amp2 = max(0.009, 0.016 + 0.025 * vel + 0.024 * bassImpulse + sloshExcite * 0.7 + ampWander2 * 0.016)
        let wallCrest = vel * (0.145 + 0.045 * max(0, ampWander1 + 0.3)) * (1.0 - smoothedFlatness * 0.55)

        // 4. 随机泊松时刻、鼓点瞬态或手部摇晃触发新液滴从波峰飞溅剥离
        let combinedImpulse = max(bassImpulse, min(shakeMag * 0.85, 0.95))
        nextSplashCountdown -= dt * (0.75 + vel * 0.85 + combinedImpulse * 4.2)
        var triggerSplash = false
        if nextSplashCountdown <= 0 || (combinedImpulse > 0.16 && nextUnit() < dt * 9.5) {
            triggerSplash = vel > 0.06 || abs(sloshVelocity) > 0.05 || shakeMag > 0.12
            nextSplashCountdown = nextRange(0.42, 2.05)
        }

        var splashCandidateIndex: Int?
        var oldestRatio: Float = -1

        // 5. 推进全部 8 颗独立液滴绕真实 360° 重力方向（poolGravityAngle）的攀爬、离心外甩、失速脱离与跨腔滴落物理
        for i in 0..<8 {
            var d = droplets[i]
            d.age += dt
            d.wobblePhase += dt * d.wobbleFreq

            let massFactor = 0.65 + (d.baseSize - 0.038) * 7.5
            let plateDrag = omega * vel * d.adhesion
            let relAngle = d.angle - poolGravityAngle - sloshAngle * 0.25
            let gravityTangential = gScale * (1.18 + 0.52 * massFactor) * sinf(relAngle)
            let dropDir = SIMD2<Float>(cosf(d.angle), sinf(d.angle))
            let shakeTangential = -simd_dot(safeAccel, dropDir) * 1.65
            let targetAngVel = plateDrag - gravityTangential + shakeTangential + ouTurbulence * 0.35
            d.angularVelocity += (targetAngVel - d.angularVelocity) * min(1.0, dt * 5.6)
            d.angle += d.angularVelocity * dt
            while d.angle >= Self.twoPi { d.angle -= Self.twoPi }
            while d.angle < 0 { d.angle += Self.twoPi }

            let centrifugal = vel * vel * d.radius * 0.82 + smoothedFlatness * 0.18
            let gravityRadial = gScale * cosf(d.angle - poolGravityAngle) * (0.42 + 0.34 * massFactor)
            let radialVec = SIMD2<Float>(-sinf(d.angle), cosf(d.angle))
            let shakeRadial = -simd_dot(safeAccel, radialVec) * 1.35
            let wanderRadial = sinf(d.wobblePhase) * 0.11
            d.radialVelocity += (centrifugal + gravityRadial + shakeRadial + wanderRadial - d.radialVelocity * 2.8) * dt
            d.radius += d.radialVelocity * dt

            if d.radius < 0.425 {
                d.radius = 0.425
                d.radialVelocity = max(0, d.radialVelocity * -0.25)
                let sideSign: Float = sinf(d.angle - poolGravityAngle) >= 0 ? -0.65 : 0.65
                d.angularVelocity += sideSign * dt * 4.0
            } else if d.radius > 0.885 {
                d.radius = 0.885
                d.radialVelocity = min(0, d.radialVelocity * -0.20)
            }

            let cx = -sinf(d.angle) * d.radius
            let cy = cosf(d.angle) * d.radius
            let poolDepth = (cx * pX + cy * pY) * (1.0 - smoothedFlatness)
            if poolDepth < -0.06 {
                d.hasLeftPool = true
            }

            let plungedBackIntoPool = d.hasLeftPool && d.age > 0.65 && poolDepth > 0.24
            if d.age >= d.maxLifetime || plungedBackIntoPool {
                d = makeFreshDroplet(
                    initialSpread: shakeMag > 0.24,
                    climbAngle: climb,
                    impulse: combinedImpulse
                )
            } else {
                let ratio = d.age / max(d.maxLifetime, 0.5)
                if ratio > oldestRatio {
                    oldestRatio = ratio
                    splashCandidateIndex = i
                }
            }
            droplets[i] = d
        }

        if triggerSplash, let idx = splashCandidateIndex, (oldestRatio > 0.45 || shakeMag > 0.22) {
            droplets[idx] = makeFreshDroplet(
                initialSpread: shakeMag > 0.24,
                climbAngle: climb,
                impulse: max(combinedImpulse, 0.20)
            )
        }

        return LiquidVinylFrameState(
            axes: axes,
            wave: SIMD4<Float>(amp1, amp2, wallCrest, smoothedFlatness),
            phases: SIMD4<Float>(phase1, phase2, phase3, bubbleDrift),
            smoothedBass: smoothedBass,
            droplets: packDroplets()
        )
    }

    private func packDroplets() -> LiquidVinylFrameState.DropletPack {
        func encode(_ index: Int) -> SIMD4<Float> {
            let d = droplets[index]
            let birthFade = min(1.0, d.age / 0.26)
            let deathFade = min(1.0, max(0.0, (d.maxLifetime - d.age) / 0.34))
            let envelope = birthFade * deathFade
            let stretch = 1.0 + 0.08 * sinf(d.wobblePhase * 1.3)
            let r = d.baseSize * envelope * stretch
            let cx = -sinf(d.angle) * d.radius
            let cy = cosf(d.angle) * d.radius
            return SIMD4<Float>(cx, cy, r * r, d.tintBias)
        }
        return LiquidVinylFrameState.DropletPack(
            d0: encode(0), d1: encode(1), d2: encode(2), d3: encode(3),
            d4: encode(4), d5: encode(5), d6: encode(6), d7: encode(7)
        )
    }

    private mutating func makeFreshDroplet(
        initialSpread: Bool,
        climbAngle: Float,
        impulse: Float
    ) -> Droplet {
        // 双峰尺寸分布：既有灵动飞溅的小液珠（0.038..0.062），也有饱满粘稠的大熔岩液团（0.072..0.114）
        let isLargeGlobule = nextUnit() < 0.44
        let baseSize = isLargeGlobule
            ? nextRange(0.074, 0.114)
            : nextRange(0.038, 0.064)
        let adhesion = isLargeGlobule
            ? nextRange(0.28, 0.62)
            : nextRange(0.54, 0.96)
        let spawnAngle = initialSpread
            ? nextRange(0.30, Self.twoPi - 0.30)
            : (climbAngle + nextRange(0.32, 1.18))
        let spawnRadius = nextRange(0.45, 0.85)
        return Droplet(
            angle: spawnAngle.truncatingRemainder(dividingBy: Self.twoPi),
            angularVelocity: nextRange(0.45, 1.65) + impulse * nextRange(0.8, 2.1),
            radius: spawnRadius,
            radialVelocity: nextRange(-0.08, 0.16) + impulse * 0.22,
            baseSize: baseSize,
            adhesion: adhesion,
            wobbleFreq: nextRange(1.7, 4.3),
            wobblePhase: nextRange(0, Self.twoPi),
            tintBias: nextRange(-0.46, 0.46),
            age: 0,
            maxLifetime: nextRange(2.3, 6.9),
            hasLeftPool: false
        )
    }

    // MARK: - SplitMix64 高速无锁伪随机数发生器

    private mutating func nextUInt64() -> UInt64 {
        rngState &+= 0x9E37_79B9_7F4A_7C15
        var z = rngState
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    private mutating func nextUnit() -> Float {
        Float(nextUInt64() >> 40) * (1.0 / 16_777_216.0)
    }

    private mutating func nextRange(_ low: Float, _ high: Float) -> Float {
        low + (high - low) * nextUnit()
    }

    private mutating func nextGaussianApprox() -> Float {
        // Irwin-Hall 三均匀分布中心极限定理近似高斯白噪声，零超越函数开销
        (nextUnit() + nextUnit() + nextUnit() - 1.5) * 1.632993
    }
}
