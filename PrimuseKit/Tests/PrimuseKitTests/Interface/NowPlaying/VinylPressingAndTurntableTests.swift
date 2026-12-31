import Testing
import simd
@testable import PrimuseKit

@Suite("Vinyl pressing, gramophone era evolution, and turntable choreography")
struct VinylPressingAndTurntableTests {
    @Test("普通与沉浸舞台按显示像素绘制，预览、液态材质和发热时限制片元数")
    func nativeDiscResolutionAndRenderBudget() {
        func side(_ points: Double, scale: Double = 3, liquid: Bool = false,
                  preview: Bool = false, hot: Bool = false) -> Int {
            VinylRenderPolicy.drawableSide(points: points, scale: scale, liquid: liquid,
                                           preview: preview, constrained: hot)
        }
        #expect(side(360 * 0.905) == 977)
        #expect(side(320 * 0.9) == 864)
        #expect(side(320, scale: 2) == 640)
        #expect(side(180, preview: true) == 360)
        #expect(side(350, liquid: true) > side(350, liquid: true, hot: true))
        #expect(side(350, liquid: true) < side(350))
        #expect(side(350, hot: true) <= 700)
        #expect(side(1_024) <= 1_152)
        #expect(side(.infinity) == 0)
        #expect(side(250, scale: .nan) == 0)
    }

    @Test("全盘画胶与中央圆标按各自显示范围取图，超宽封面裁切不放大")
    func coverSamplingBudget() {
        let screen = VinylRenderPolicy.drawableSide(points: 480, scale: 3, liquid: false,
                                                     preview: false, constrained: false)
        let label = VinylRenderPolicy.coverSide(width: 2400, height: 2400, fullFace: false)
        let full = VinylRenderPolicy.coverSide(width: 2400, height: 2400, fullFace: true)
        #expect(label * 2 >= screen)
        #expect(label < full)
        #expect(full >= screen)
        #expect(VinylRenderPolicy.coverSide(width: 900, height: 248, fullFace: true) == 248)
        #expect(VinylRenderPolicy.coverSide(width: 100, height: 300, fullFace: false) == 100)
    }

    @Test("黑胶默认忽略盘面文件，开启后只有自动配胶和全盘画胶使用盘面图")
    func vinylDiscArtworkIsOptIn() {
        let styles = VinylPressingStyle.allCases
        #expect(styles.allSatisfy { !$0.usesDiscFace() })
        #expect(styles.filter { $0.usesDiscFace(preferred: true) } == [.automatic, .pictureDisc])
        #expect(styles.allSatisfy { !$0.usesDiscFace(preferred: false) })
        #expect(!VinylPressingStyle.automaticPool.contains(.pictureDisc))
        #expect(VinylPressingStyle.pictureDisc.resolved(seed: "album") == .pictureDisc)
    }

    @Test("Ordinary turntable inherits the legacy selection only until it gets its own selection")
    func turntableSelectionMigration() {
        typealias Style = VinylPressingStyle
        #expect(Style.turntableSelection(rawValue: "", sharedValue: "liquidCore") == .liquidCore)
        #expect(Style.turntableSelection(rawValue: "missing", sharedValue: "missing") == .automatic)
        #expect(Style.turntableSelection(rawValue: "automatic", sharedValue: "classicBlack") == .automatic)
        for style in Style.allCases {
            #expect(Style.turntableSelection(rawValue: style.rawValue, sharedValue: "classicBlack") == style)
        }
        #expect(!Style.turntableCoverRotatesKey.contains("."))
        #expect(Style.turntableCoverRotatesByDefault)
        #expect(Style.coverUniformFlag(hasCover: false, rotatesCover: false) == 0)
        #expect(Style.coverUniformFlag(hasCover: false, rotatesCover: true) == 0)
        #expect(Style.coverUniformFlag(hasCover: true, rotatesCover: false) == 1)
        #expect(Style.coverUniformFlag(hasCover: true, rotatesCover: true) == 2)
    }

    @Test("Tints and motion belong to individual turntable finishes and never enter Duo or immersive playback")
    func turntableOnlyFinishes() {
        typealias Style = VinylPressingStyle
        let textured: [Style] = [.celadonInk, .vermilionBrush, .midnightNacre]
        let finishes: [Style] = [.moonPearl, .tidalWave, .solarEclipse] + textured
        #expect(Style.allCases.filter { $0.turntableTextureName != nil } == textured)
        #expect(Set(textured.compactMap(\.turntableTextureName)).count == textured.count)
        #expect(Style.classicBlack.turntableSpinPeriod >= 18)
        #expect(textured.allSatisfy { $0.turntableSpinPeriod > Style.classicBlack.turntableSpinPeriod })
        #expect(Style.sharedStyles == [.automatic, .triColorSplit, .marbleSwirl, .splatter,
                                      .translucentCrystal, .liquidCore, .pictureDisc, .classicBlack])
        #expect(Style.automaticPool.allSatisfy { Style.sharedStyles.contains($0) })
        #expect(Set(finishes.map(\.tintStorageKey)).count == finishes.count)
        #expect(finishes.filter(\.hasInternalMotion) == [.tidalWave, .solarEclipse] + textured)
        let concrete = Style.allCases.filter { $0 != .automatic }
        #expect(Set(concrete.map(\.metalShaderIndex)).count == concrete.count)
        for style in finishes {
            #expect(Style(storedValue: style.rawValue) == .automatic)
            #expect(Style.resolvedStored(rawValue: style.rawValue, legacyDuoDisc: 1) == .classicBlack)
            let hex = style.defaultTintHex ?? ""
            #expect(hex.count == 6 && UInt32(hex, radix: 16) != nil)
        }
    }

    @Test("Automatic vinyl pressing resolves deterministically into concrete aesthetic finishes")
    func automaticPressingIsDeterministicAndConcrete() {
        let seedA = "陳華|華與浪漫"
        let first = VinylPressingStyle.automatic.resolved(seed: seedA)
        let second = VinylPressingStyle.automatic.resolved(seed: seedA)
        #expect(first == second)
        #expect(first != .automatic)
        #expect(VinylPressingStyle.automaticPool.contains(first))

        let resolvedAcrossAlbums = Set((0..<40).map { index in
            VinylPressingStyle.automatic.resolved(seed: "artist-\(index)|album-\(index)")
        })
        #expect(resolvedAcrossAlbums.count >= 4)

        let phase = VinylPressingStyle.phaseUnit(seed: seedA)
        #expect(phase >= 0 && phase < 1)
        #expect(phase == VinylPressingStyle.phaseUnit(seed: seedA))
    }

    @Test("Legacy Duo integer disc finish migrates cleanly when unified key is unset")
    func legacyDuoFinishMigration() {
        #expect(VinylPressingStyle.resolvedStored(rawValue: nil, legacyDuoDisc: 0) == .marbleSwirl)
        #expect(VinylPressingStyle.resolvedStored(rawValue: "", legacyDuoDisc: 1) == .classicBlack)
        #expect(VinylPressingStyle.resolvedStored(rawValue: nil, legacyDuoDisc: 2) == .pictureDisc)
        #expect(VinylPressingStyle.resolvedStored(rawValue: "liquidCore", legacyDuoDisc: 1) == .liquidCore)
        #expect(VinylPressingStyle.resolvedStored(rawValue: nil, legacyDuoDisc: nil) == .automatic)
    }

    @Test("Gramophone era evolution keeps weights normalized and monotonically lowers the platter")
    func gramophoneEraBlendContinuity() {
        var previousRecordY: Float = .greatestFiniteMagnitude
        for step in 0...30 {
            let p = Double(step) / 30.0
            let blend = GramophoneEraBlend(progress: p)
            let sum = blend.weights.x + blend.weights.y + blend.weights.z + blend.weights.w
            #expect(abs(sum - 1.0) < 0.0001)
            #expect(blend.recordCenter.y <= previousRecordY + 0.0001)
            previousRecordY = blend.recordCenter.y
        }

        #expect(GramophoneEraBlend(progress: 0).weights == SIMD4<Float>(1, 0, 0, 0))
        #expect(GramophoneEraBlend(progress: 1).weights == SIMD4<Float>(0, 0, 0, 1))
        #expect(GramophoneEraBlend(progress: 0).dominantEra == .antiqueHorn)
        #expect(GramophoneEraBlend(progress: 1).dominantEra == .modernAcrylic)

        let snapped = GramophoneEraBlend.snapped(1.0 / 3.0 + 0.02)
        #expect(snapped.landmark == .vintageSuitcase)
        #expect(abs(snapped.progress - GramophoneEra.vintageSuitcase.landmark) < 0.0001)

        let unsnapped = GramophoneEraBlend.snapped(0.50)
        #expect(unsnapped.landmark == nil)
        #expect(abs(unsnapped.progress - 0.50) < 0.0001)
    }

    @Test("Turntable choreography separates resting, lifted, and active groove angles and directional disc swaps")
    func turntableChoreographyAnglesAndDiscPoses() {
        let resting = TurntableChoreographyPolicy.tonearmAngleDegrees(
            isPlaying: false, isLiftedForSwitch: false, playbackProgress: 0.4
        )
        let lifted = TurntableChoreographyPolicy.tonearmAngleDegrees(
            isPlaying: true, isLiftedForSwitch: true, playbackProgress: 0.4
        )
        let startGroove = TurntableChoreographyPolicy.tonearmAngleDegrees(
            isPlaying: true, isLiftedForSwitch: false, playbackProgress: 0.0
        )
        let endGroove = TurntableChoreographyPolicy.tonearmAngleDegrees(
            isPlaying: true, isLiftedForSwitch: false, playbackProgress: 1.0
        )

        #expect(resting == 0)
        #expect(lifted > resting && lifted < startGroove)
        #expect(endGroove > startGroove)

        let restingPose = TurntableChoreographyPolicy.discSwapPose(
            signedProgress: 0, direction: .forward, platterDiameter: 300
        )
        #expect(restingPose == .init(offsetX: 0, offsetY: 0, scale: 1, opacity: 1))

        let outgoingNext = TurntableChoreographyPolicy.discSwapPose(
            signedProgress: 1, direction: .forward, platterDiameter: 300
        )
        let incomingNext = TurntableChoreographyPolicy.discSwapPose(
            signedProgress: -1, direction: .forward, platterDiameter: 300
        )
        #expect(outgoingNext.offsetX < -200)
        #expect(incomingNext.offsetX > 200)

        let outgoingPrev = TurntableChoreographyPolicy.discSwapPose(
            signedProgress: 1, direction: .backward, platterDiameter: 300
        )
        #expect(outgoingPrev.offsetX > 200)

        let angleAfterCoast = TurntableChoreographyPolicy.integratedAngleDegrees(
            previousAngle: 350, deltaSeconds: 0.1, speedMultiplier: 1.0, period: 1.8
        )
        #expect(angleAfterCoast >= 0 && angleAfterCoast < 360)
        #expect(abs(angleAfterCoast - 10) < 0.001)
    }

    @Test("Interactive tonearm drag parks to pause on rightward drag and drops to play on leftward drag without blocking disc center")
    func interactiveTonearmDragAndHitCorridor() {
        let side = 360.0
        let pivotX = side * 0.892
        let pivotY = side * 0.195

        // 播放中（24°）捏住唱头向右挪到臂架旁 -> 角度减小到休止区并触发暂停
        let draggedToSide = TurntableChoreographyPolicy.dragAngleDegrees(
            startArmAngle: 24.0,
            pivotX: pivotX, pivotY: pivotY,
            startX: side * 0.66, startY: side * 0.72,
            currentX: side * 0.86, currentY: side * 0.72,
            canvasSide: side
        )
        #expect(draggedToSide < TurntableChoreographyPolicy.parkedThresholdDegrees)
        #expect(TurntableChoreographyPolicy.resolveTonearmDrag(releaseAngleDegrees: draggedToSide) == .parkAndPause)

        // 暂停态（0°）从右侧臂架向左拨入唱片音槽 -> 角度跨过阈值并触发播放
        let draggedOntoDisc = TurntableChoreographyPolicy.dragAngleDegrees(
            startArmAngle: 0.0,
            pivotX: pivotX, pivotY: pivotY,
            startX: side * 0.82, startY: side * 0.72,
            currentX: side * 0.64, currentY: side * 0.72,
            canvasSide: side
        )
        #expect(draggedOntoDisc >= TurntableChoreographyPolicy.parkedThresholdDegrees)
        #expect(TurntableChoreographyPolicy.resolveTonearmDrag(releaseAngleDegrees: draggedOntoDisc) == .dropAndPlay)

        // 在临界区向右快速轻拨也能顺畅归位暂停
        #expect(
            TurntableChoreographyPolicy.resolveTonearmDrag(
                releaseAngleDegrees: 14.0,
                horizontalVelocity: 320.0
            ) == .parkAndPause
        )

        // 热区只覆盖右侧臂架与当前唱臂走廊，唱片中心与左半盘面不拦截点击/横滑切歌
        #expect(TurntableChoreographyPolicy.tonearmHitCorridorContains(
            pointX: pivotX, pointY: pivotY + 20, canvasSide: side, angleDegrees: 0
        ))
        #expect(TurntableChoreographyPolicy.tonearmHitCorridorContains(
            pointX: side * 0.66, pointY: side * 0.71, canvasSide: side, angleDegrees: 24
        ))
        #expect(!TurntableChoreographyPolicy.tonearmHitCorridorContains(
            pointX: side * 0.42, pointY: side * 0.50, canvasSide: side, angleDegrees: 24
        ))
        #expect(!TurntableChoreographyPolicy.tonearmHitCorridorContains(
            pointX: side * 0.22, pointY: side * 0.52, canvasSide: side, angleDegrees: 0
        ))
        #expect(TurntableChoreographyPolicy.stylusLiftFraction(
            isPlaying: true, isLiftedForSwitch: false, isDraggingTonearm: true
        ) == 1.0)
    }

    @Test("Liquid vinyl simulation generates non-repeating stochastic fluid trajectories, smooths discrete bass steps, and keeps droplets inside acrylic chamber")
    func liquidVinylStochasticPhysicsAndBassSmoothing() {
        var simA = LiquidVinylSimulation(randomSeed: 0x1234_5678_9ABC_DEF0)
        var simB = LiquidVinylSimulation(randomSeed: 0xFEDC_BA98_7654_3210)
        let dt = 1.0 / 120.0
        let omega = (.pi * 2.0) / 3.8

        let initialA = simA.step(dt: dt, spinVelocity: 1.0, spinOmega: omega, rawBass: 0.3)
        let initialB = simB.step(dt: dt, spinVelocity: 1.0, spinOmega: omega, rawBass: 0.3)
        // 不同随机种子开场即具备不同的液滴分布与波相，拒绝千篇一律的机械循环
        #expect(initialA.droplets != initialB.droplets)
        #expect(initialA.phases != initialB.phases)

        // 模拟 25Hz 离散频谱阶跃输入：连续两帧（8.33ms）之间的低频包络与液池倾角变化须平滑连续，绝不瞬移跳帧
        var prevAxes = initialA.axes
        var prevBass = initialA.smoothedBass
        var snapshots: [LiquidVinylFrameState] = []

        for tick in 1...(120 * 12) {
            let discrete25HzBass: Float = ((tick / 5) % 2 == 0) ? 0.88 : 0.08
            let state = simA.step(dt: dt, spinVelocity: 1.0, spinOmega: omega, rawBass: discrete25HzBass)

            let bassDelta = abs(state.smoothedBass - prevBass)
            #expect(bassDelta < 0.16)
            let axisStep = simd_distance(SIMD2<Float>(state.axes.x, state.axes.y), SIMD2<Float>(prevAxes.x, prevAxes.y))
            #expect(axisStep < 0.05)

            for drop in state.droplets.array where drop.z > 0.00005 {
                let radial = hypot(drop.x, drop.y)
                #expect(radial >= 0.40 && radial <= 0.91)
                #expect(abs(drop.w) <= 0.5)
            }

            if tick % 351 == 0 {
                // 检查原固定正弦周期（~2.925s = 351 帧 @120Hz）前后绝不重复回到旧状态
                for earlier in snapshots {
                    #expect(simd_distance(state.droplets.d0, earlier.droplets.d0) > 0.005
                        || simd_distance(state.droplets.d3, earlier.droplets.d3) > 0.005)
                }
                snapshots.append(state)
            }

            prevAxes = state.axes
            prevBass = state.smoothedBass
        }

        // 重新随机播种后液滴群立即切换至全新形态
        let beforeReseed = simA.step(dt: dt, spinVelocity: 1.0, spinOmega: omega, rawBass: 0.3)
        simA.reseed(0x55AA_33CC_9911_77EE)
        let afterReseed = simA.step(dt: dt, spinVelocity: 1.0, spinOmega: omega, rawBass: 0.3)
        #expect(beforeReseed.droplets != afterReseed.droplets)
    }

    @Test("Liquid vinyl responds to 360-degree phone gravity tilt, orientation mapping, hand shake, and flat tabletop posture")
    func liquidVinylRespondsToDeviceGravityAndShake() {
        // 核对四种界面朝向的设备重力坐标映射（正竖屏、倒竖屏、左横屏、右横屏均指向真实地球下方 (0, +1)）
        #expect(LiquidVinylSimulation.projectDeviceVectorToScreen(x: 0, y: -1, orientation: .portrait) == SIMD2<Float>(0, 1))
        #expect(LiquidVinylSimulation.projectDeviceVectorToScreen(x: 0, y: 1, orientation: .portraitUpsideDown) == SIMD2<Float>(0, 1))
        #expect(LiquidVinylSimulation.projectDeviceVectorToScreen(x: -1, y: 0, orientation: .landscapeRight) == SIMD2<Float>(0, 1))
        #expect(LiquidVinylSimulation.projectDeviceVectorToScreen(x: 1, y: 0, orientation: .landscapeLeft) == SIMD2<Float>(0, 1))

        var sim = LiquidVinylSimulation(randomSeed: 0x2468_ACE0_1357_9BDF)
        let dt = 1.0 / 120.0
        let omega = (.pi * 2.0) / 3.8

        // 1. 暂停态把手机向右横倾（屏幕重力指向 +X 右侧）：液池法向须平滑倾泻至右象限（axes.x > 0.75）
        var rightState = LiquidVinylFrameState.idle
        for _ in 0..<120 {
            rightState = sim.step(
                dt: dt, spinVelocity: 0, spinOmega: omega, rawBass: 0,
                gravityScreen: SIMD2<Float>(1, 0), gravityZ: 0
            )
        }
        #expect(rightState.axes.x > 0.75)
        #expect(abs(rightState.axes.y) < 0.35)

        // 2. 把手机倒置（屏幕重力指向 -Y 顶部）：液池法向须流向屏幕顶端（axes.y < -0.75）
        var invertedState = LiquidVinylFrameState.idle
        for _ in 0..<140 {
            invertedState = sim.step(
                dt: dt, spinVelocity: 0, spinOmega: omega, rawBass: 0,
                gravityScreen: SIMD2<Float>(0, -1), gravityZ: 0
            )
        }
        #expect(invertedState.axes.y < -0.75)

        // 3. 把手机平放在桌面（平面重力趋近 0，|gravityZ| ≈ 1）：环形铺展度 flatness（wave.w）须显著升高
        var flatState = LiquidVinylFrameState.idle
        for _ in 0..<120 {
            flatState = sim.step(
                dt: dt, spinVelocity: 1.0, spinOmega: omega, rawBass: 0.25,
                gravityScreen: SIMD2<Float>(0.02, 0.02), gravityZ: -0.99
            )
        }
        #expect(flatState.wave.w > 0.60)

        // 4. 手部晃动加速脉冲时全部液滴仍严格约束在亚克力腔体内
        for tick in 0..<90 {
            let shake = SIMD2<Float>(tick % 10 < 5 ? 0.85 : -0.85, 0.25)
            let shaken = sim.step(
                dt: dt, spinVelocity: 0.5, spinOmega: omega, rawBass: 0.2,
                gravityScreen: SIMD2<Float>(0, 1), gravityZ: 0, userAccelScreen: shake
            )
            for drop in shaken.droplets.array where drop.z > 0.00005 {
                let radial = hypot(drop.x, drop.y)
                #expect(radial >= 0.40 && radial <= 0.91)
            }
        }
    }
}
