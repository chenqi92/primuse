import CoreGraphics
import Foundation
import PrimuseKit
import QuartzCore
import SwiftUI
import simd
#if os(iOS)
import CoreMotion
import UIKit
#endif

// 三端（iOS / macOS / tvOS）共用的彩胶与动态胶片外观定义、选择器与切歌退场轻量快照层。
// 盘面渲染统一走 `VinylMetalDiscView` 硬件 VSync 逐像素光学着色器。

/// 多层唱盘共存时的渲染仲裁优先级：
/// 当播放页或全屏沉浸舞台覆盖在设置页上方时，自动休眠下层被遮挡的预览唱盘，彻底根除多路 120Hz `CAMetalLayer` 争抢 GPU 带宽。
enum VinylMetalStagePriority: Int, Comparable, Sendable {
    case settingsPreview = 0
    case playerDeck = 1
    case immersiveModal = 2

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// 供 3D 悬浮舞台高频写入反光轴偏移角、由 120Hz `CADisplayLink` 直接按帧读取，零闭包分配且不触发 SwiftUI `updateUIView`。
@MainActor
final class VinylSpecularShiftBox {
    var radians: Float = 0
}

/// 全局共享的单例真机重力与晃动感应驱动（仅当前台有可见彩胶图层时开启 60Hz `CMMotionManager`，退后台或收起播放页立即零功耗停表）：
/// - 输出经当前屏幕朝向校正的 360° 平面重力矢量 `gravityScreen`、`gravityZ` 与手部晃动线性加速度 `userAccelScreen`，驱动液态流光胶向真实地面倾泻、摇晃飞溅及平放桌面 360° 环形铺展；
/// - 同时为全部 7 种光学彩胶计算倾转反光轴偏移角 `tiltSpecularRadians`，倾斜手机时音槽丝绸蝴蝶结高光、虹彩衍射与星尘闪粉随之流转；
/// - 暂停态倾斜或摇晃手机时自动唤醒 `CADisplayLink` 并在静止 `1.2s` 后重新休眠。
@MainActor
final class VinylMotionSensor {
    static let shared = VinylMotionSensor()

    private(set) var gravityScreen = SIMD2<Float>(0, 1)
    private(set) var gravityZ: Float = 0
    private(set) var userAccelScreen = SIMD2<Float>.zero
    private(set) var tiltSpecularRadians: Float = 0
    private(set) var gravityAngleRadians: Float = 0
    private var motionAwakeUntil: CFTimeInterval = 0

    private var subscribers: [ObjectIdentifier: WeakCoordinator] = [:] // crash-pattern: allow library-dict-property bounded active vinyl motion subscribers (<= 4)
    private var extraTokens: Set<ObjectIdentifier> = [] // crash-pattern: allow library-set-property bounded active gramophone motion tokens (<= 2)

    private struct WeakCoordinator {
        weak var coordinator: VinylMetalCoordinator?
    }

    #if os(iOS)
    private let manager = CMMotionManager()
    private var neutralPitchZ: Float?
    private var observersInstalled = false
    private var isForegroundActive = true
    #endif

    private init() {}

    var isMotionAwake: Bool {
        CACurrentMediaTime() < motionAwakeUntil
    }

    func setSubscribed(_ subscribed: Bool, for coordinator: VinylMetalCoordinator) {
        subscribers = subscribers.filter { $0.value.coordinator != nil }
        let key = ObjectIdentifier(coordinator)
        if subscribed {
            subscribers[key] = WeakCoordinator(coordinator: coordinator)
        } else {
            subscribers.removeValue(forKey: key)
        }
        syncHardwareState()
    }

    func setTokenActive(_ active: Bool, owner: AnyObject) {
        let key = ObjectIdentifier(owner)
        if active {
            extraTokens.insert(key)
        } else {
            extraTokens.remove(key)
        }
        syncHardwareState()
    }

    private func syncHardwareState() {
        #if os(iOS)
        installLifecycleIfNeeded()
        subscribers = subscribers.filter { $0.value.coordinator != nil }
        let wantsRunning = isForegroundActive
            && (!subscribers.isEmpty || !extraTokens.isEmpty)
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
            && manager.isDeviceMotionAvailable

        if wantsRunning {
            guard !manager.isDeviceMotionActive else { return }
            manager.deviceMotionUpdateInterval = 1.0 / 60.0
            manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                guard let self, let motion else { return }
                MainActor.assumeIsolated {
                    self.consume(motion)
                }
            }
        } else {
            if manager.isDeviceMotionActive {
                manager.stopDeviceMotionUpdates()
            }
            neutralPitchZ = nil
            userAccelScreen = .zero
            motionAwakeUntil = 0
        }
        #endif
    }

    #if os(iOS)
    private func installLifecycleIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        isForegroundActive = UIApplication.shared.applicationState == .active
        let center = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isForegroundActive = false
                    self?.syncHardwareState()
                }
            }
        }
        _ = center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isForegroundActive = true
                self?.syncHardwareState()
            }
        }
    }

    private static var currentScreenOrientation: VinylScreenOrientation {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        switch scene?.interfaceOrientation {
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeRight: return .landscapeRight
        case .landscapeLeft: return .landscapeLeft
        default: return .portrait
        }
    }

    private func consume(_ motion: CMDeviceMotion) {
        let orientation = Self.currentScreenOrientation
        let nextG = LiquidVinylSimulation.projectDeviceVectorToScreen(
            x: motion.gravity.x,
            y: motion.gravity.y,
            orientation: orientation
        )
        let nextZ = Float(motion.gravity.z)
        let nextAccel = LiquidVinylSimulation.projectDeviceVectorToScreen(
            x: motion.userAcceleration.x,
            y: motion.userAcceleration.y,
            orientation: orientation
        )

        let deltaG = simd_distance(nextG, gravityScreen) + abs(nextZ - gravityZ) * 0.5
        let accelMag = simd_length(nextAccel)

        gravityScreen = gravityScreen * 0.25 + nextG * 0.75
        gravityZ = gravityZ * 0.25 + nextZ * 0.75
        userAccelScreen = nextAccel

        if simd_length(gravityScreen) > 0.08 {
            gravityAngleRadians = atan2f(-gravityScreen.x, gravityScreen.y)
        }

        if neutralPitchZ == nil {
            neutralPitchZ = gravityZ
        } else if let baseZ = neutralPitchZ {
            neutralPitchZ = baseZ * 0.992 + gravityZ * 0.008
        }
        let pitchDelta = gravityZ - (neutralPitchZ ?? gravityZ)
        let rawTiltSpec = atan2f(gravityScreen.x, max(0.26, abs(gravityScreen.y))) * 0.64 + pitchDelta * 0.42
        let clampedSpec = min(max(rawTiltSpec, -0.82), 0.82)
        let specDelta = abs(clampedSpec - tiltSpecularRadians)
        tiltSpecularRadians += (clampedSpec - tiltSpecularRadians) * 0.22

        if deltaG > 0.008 || accelMag > 0.022 || specDelta > 0.004 {
            let wasAsleep = !isMotionAwake
            motionAwakeUntil = CACurrentMediaTime() + 1.20
            if wasAsleep {
                for item in subscribers.values {
                    item.coordinator?.motionSensorDidWake()
                }
            }
        }
    }
    #endif
}

@MainActor
final class VinylMetalStageArbiter {
    static let shared = VinylMetalStageArbiter()

    private struct Entry {
        var priority: VinylMetalStagePriority
        var isActive: Bool
        weak var coordinator: VinylMetalCoordinator?
    }

    private var entries: [ObjectIdentifier: Entry] = [:] // crash-pattern: allow library-dict-property bounded active vinyl views (<= 4)

    private init() {}

    var hasActivePlayerStage: Bool {
        entries.values.contains { $0.isActive && $0.priority >= .playerDeck && $0.coordinator != nil }
    }

    func update(coordinator: VinylMetalCoordinator, priority: VinylMetalStagePriority, isActive: Bool) {
        entries = entries.filter { $0.value.coordinator != nil }
        let key = ObjectIdentifier(coordinator)
        let oldMax = highestActivePriority
        entries[key] = Entry(priority: priority, isActive: isActive, coordinator: coordinator)
        if oldMax != highestActivePriority {
            notifyAll()
        }
    }

    func unregister(coordinator: VinylMetalCoordinator) {
        let key = ObjectIdentifier(coordinator)
        let oldMax = highestActivePriority
        entries.removeValue(forKey: key)
        if oldMax != highestActivePriority {
            notifyAll()
        }
    }

    func permitsAnimation(for coordinator: VinylMetalCoordinator, priority: VinylMetalStagePriority) -> Bool {
        guard let top = highestActivePriority else { return true }
        return priority >= top
    }

    private var highestActivePriority: VinylMetalStagePriority? {
        entries.values
            .filter { $0.isActive && $0.coordinator != nil }
            .map(\.priority)
            .max()
    }

    private func notifyAll() {
        let list = entries.values.compactMap(\.coordinator)
        for item in list {
            item.stageArbitrationDidChange()
        }
    }
}

struct VinylPressingColors: Equatable {
    var primary: Color
    var secondary: Color
    var smoke: Color
    var highlight: Color

    init(primary: Color, secondary: Color, smoke: Color, highlight: Color = .white) {
        self.primary = primary
        self.secondary = secondary
        self.smoke = smoke
        self.highlight = highlight
    }

    init(palette: ImmersiveArtworkPalette) {
        self.primary = palette.primary
        self.secondary = palette.secondary
        self.smoke = Color(red: 0.16, green: 0.16, blue: 0.21)
        self.highlight = .white
    }

    init(accent: Color, secondary: Color? = nil) {
        self.primary = accent
        self.secondary = secondary ?? Color(red: 0.34, green: 0.48, blue: 0.88)
        self.smoke = Color(red: 0.16, green: 0.16, blue: 0.21)
        self.highlight = .white
    }

    func primaryRGB(for style: VinylPressingStyle, colorScheme: ColorScheme) -> SIMD3<Float> {
        if style.defaultTintHex != nil {
            let rgb = primary.resolve(in: EnvironmentValues())
            return SIMD3(rgb.red, rgb.green, rgb.blue)
        }
        return Self.jewelRGB(primary, colorScheme: colorScheme, fallback: SIMD3(0.49, 0.30, 0.85))
    }

    /// 提纯胶体颜色：仅依赖深浅外观即可解析动态系统色，避免订阅整包 `EnvironmentValues` 造成播放页高频重算。
    static func jewelRGB(_ color: Color, colorScheme: ColorScheme, fallback: SIMD3<Float>) -> SIMD3<Float> {
        var env = EnvironmentValues()
        env.colorScheme = colorScheme
        return jewelRGB(color, in: env, fallback: fallback)
    }

    /// 提纯胶体颜色：压制发白高亮度与脏灰低饱和度，保证浅色或纯白封面也能压出通透宝石质感彩胶。
    static func jewelRGB(_ color: Color, in env: EnvironmentValues, fallback: SIMD3<Float>) -> SIMD3<Float> {
        let r = color.resolve(in: env)
        let raw = SIMD3<Float>(max(0, r.red), max(0, r.green), max(0, r.blue))
        let hi = max(raw.x, max(raw.y, raw.z))
        let lo = min(raw.x, min(raw.y, raw.z))
        let sat = hi > 0.02 ? (hi - lo) / hi : 0
        if sat < 0.10 { return fallback }
        let luma = simd_dot(raw, SIMD3<Float>(0.299, 0.587, 0.114))
        var boosted = SIMD3<Float>(repeating: luma) + (raw - SIMD3<Float>(repeating: luma)) * 1.32
        let peak = max(boosted.x, max(boosted.y, boosted.z))
        if peak > 0.84 {
            boosted *= (0.84 / peak)
        } else if peak < 0.38 {
            boosted *= (0.46 / max(peak, 0.05))
        }
        return simd_clamp(boosted, SIMD3<Float>(repeating: 0.08), SIMD3<Float>(repeating: 0.90))
    }

    /// 从专辑封面位图中直接提炼两档高通透宝石色，供半透彩胶与流沙闪粉实时着色。
    nonisolated static func sampleJewelPalette(pixels: UnsafePointer<UInt8>, side: Int) -> (SIMD3<Float>?, SIMD3<Float>?) {
        let step = max(1, side / 18)
        var bestA: SIMD3<Float>?
        var bestB: SIMD3<Float>?
        var scoreA: Float = 0.04
        var scoreB: Float = 0.03

        for y in stride(from: step / 2, to: side, by: step) {
            for x in stride(from: step / 2, to: side, by: step) {
                let idx = (y * side + x) * 4
                let r = Float(pixels[idx]) / 255.0
                let g = Float(pixels[idx + 1]) / 255.0
                let b = Float(pixels[idx + 2]) / 255.0
                let hi = max(r, max(g, b))
                let lo = min(r, min(g, b))
                let sat = hi > 0.02 ? (hi - lo) / hi : 0
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                guard sat > 0.14 && luma > 0.07 && luma < 0.91 else { continue }
                let score = sat * (1.0 - abs(luma - 0.50) * 0.9)
                var c = SIMD3<Float>(repeating: luma) + (SIMD3(r, g, b) - SIMD3<Float>(repeating: luma)) * 1.28
                let pk = max(c.x, max(c.y, c.z))
                if pk > 0.85 { c *= (0.85 / pk) }
                if pk < 0.40 { c *= (0.48 / max(pk, 0.05)) }
                c = simd_clamp(c, SIMD3<Float>(repeating: 0.08), SIMD3<Float>(repeating: 0.88))

                if score > scoreA {
                    if let curA = bestA, simd_distance(c, curA) > 0.22 {
                        bestB = curA
                        scoreB = scoreA
                    }
                    bestA = c
                    scoreA = score
                } else if score > scoreB, let curA = bestA, simd_distance(c, curA) > 0.22 {
                    bestB = c
                    scoreB = score
                }
            }
        }
        if let a = bestA, bestB == nil {
            bestB = simd_clamp(SIMD3(a.z * 0.65 + 0.24, a.x * 0.58 + 0.20, a.y * 0.75 + 0.28),
                               SIMD3<Float>(repeating: 0.14), SIMD3<Float>(repeating: 0.88))
        }
        return (bestA, bestB)
    }
}

struct VinylPressingMenuPicker: View {
    @Binding var selection: VinylPressingStyle
    var titleKey: LocalizedStringKey = "vinyl_pressing_title"
    var styles = VinylPressingStyle.sharedStyles

    var body: some View {
        Picker(titleKey, selection: $selection) {
            ForEach(styles) { item in
                Label(LocalizedStringKey(item.titleKey), systemImage: item.symbolName)
                    .tag(item)
            }
        }
    }
}

/// 切歌滑出瞬间的轻量级静态彩胶快照视图：完全不分配第二个 `MTKView` / `CAMetalLayer`，彻底消除切歌首帧卡顿。
struct VinylOutgoingDiscGhostView: View {
    let style: VinylPressingStyle
    let seed: String
    let colors: VinylPressingColors
    let diameter: CGFloat
    let coverImage: CGImage?

    var body: some View {
        let concrete = style.resolved(seed: seed)
        let isPicture = concrete == .pictureDisc && coverImage != nil
        let labelRatio = concrete.turntableTextureName == nil ? 0.50 : 0.34
        let labelDiameter = diameter * (isPicture ? 0.972 : (concrete.defaultTintHex == nil ? 0.368 : labelRatio))

        ZStack {
            if concrete == .classicBlack {
                Circle()
                    .fill(
                        AngularGradient(
                            colors: [
                                Color(white: 0.04), Color(white: 0.15), Color(white: 0.04),
                                Color(white: 0.13), Color(white: 0.04)
                            ],
                            center: .center
                        )
                    )
            } else if concrete.defaultTintHex != nil {
                Circle().fill(colors.smoke)
                Circle().fill(AngularGradient(
                    colors: [colors.primary.opacity(0.2), colors.primary.opacity(0.4),
                             colors.primary.opacity(concrete == .solarEclipse ? 1 : 0.6),
                             colors.primary.opacity(0.2)], center: .center
                ))
            } else if !isPicture {
                Circle()
                    .fill(
                        AngularGradient(
                            colors: [
                                colors.primary.opacity(0.86),
                                colors.secondary.opacity(0.82),
                                colors.smoke.opacity(0.76),
                                colors.primary.opacity(0.86)
                            ],
                            center: .center
                        )
                    )
            }

            if let coverImage {
                Image(decorative: coverImage, scale: 2.0)
                    .resizable()
                    .scaledToFill()
                    .frame(width: labelDiameter, height: labelDiameter)
                    .clipShape(Circle())
            }

            Circle()
                .strokeBorder(
                    concrete == .classicBlack
                        ? Color.black.opacity(0.32)
                        : colors.primary.opacity(isPicture ? 0.14 : 0.24),
                    lineWidth: max(0.75, diameter * 0.004)
                )

            Circle()
                .fill(Color.black.opacity(0.82))
                .frame(width: diameter * 0.062, height: diameter * 0.062)
        }
        .frame(width: diameter, height: diameter)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - 120Hz 光学彩胶与真·解析梯度液态夹层着色器

struct VinylUniforms: Sendable {
    var params0: SIMD4<Float>      // x=rot, y=time, z=vel, w=specShift
    var params1: SIMD4<Float>      // x=mode, y=seedPhaseRad, z=bass, w=hasCover
    var rotAndLight: SIMD4<Float>  // x=cos(rot), y=sin(rot), z=cos(baseLight), w=sin(baseLight)
    var colorA: SIMD4<Float>
    var colorB: SIMD4<Float>
    var liquidAxes: SIMD4<Float>   // x=poolDir.x, y=poolDir.y, z=tangentDir.x, w=tangentDir.y
    var liquidWave: SIMD4<Float>   // x=amp1, y=amp2, z=wallCrestAmp, w=amp3
    var liquidPhases: SIMD4<Float> // x=phase1, y=phase2, z=phase3, w=bubbleDriftPhase
    var drop0: SIMD4<Float>        // x=centerX, y=centerY, z=radSq, w=tintBias
    var drop1: SIMD4<Float>
    var drop2: SIMD4<Float>
    var drop3: SIMD4<Float>
    var drop4: SIMD4<Float>
    var drop5: SIMD4<Float>
    var drop6: SIMD4<Float>
    var drop7: SIMD4<Float>
}

extension VinylMetalSharedAssets {
    #if os(tvOS)
    nonisolated static let turntableShader = "#define PRIMUSE_LAYERED_ARTWORK"
    #endif
    nonisolated static let shaderSource = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct VinylUniforms {
        float4 params0;      // x=rot, y=time, z=vel, w=specShift
        float4 params1;      // x=mode, y=seedPhaseRad, z=bass, w=hasCover
        float4 rotAndLight;  // x=cos(rot), y=sin(rot), z=cos(baseLight), w=sin(baseLight)
        float4 colorA;
        float4 colorB;
        float4 liquidAxes;   // x=poolDir.x, y=poolDir.y, z=tangentDir.x, w=tangentDir.y
        float4 liquidWave;   // x=amp1, y=amp2, z=wallCrestAmp, w=amp3
        float4 liquidPhases; // x=phase1, y=phase2, z=phase3, w=bubbleDriftPhase
        float4 drop0, drop1, drop2, drop3;
        float4 drop4, drop5, drop6, drop7;
    };

    struct QuadVarying {
        float4 position [[position]];
        float2 uv;
    };

    vertex QuadVarying vinylQuadVertex(uint vid [[vertex_id]]) {
        const float2 corners[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        float2 p = corners[vid];
        return { float4(p, 0.0, 1.0), float2(p.x, -p.y) };
    }

    float vHash21(float2 p) {
        float3 p3 = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973));
        p3 += dot(p3, p3.yzx + 33.33);
        return fract((p3.x + p3.y) * p3.z);
    }

    float vNoise(float2 p) {
        float2 i = floor(p);
        float2 f = fract(p);
        f = f * f * (3.0 - 2.0 * f);
        return mix(mix(vHash21(i), vHash21(i + float2(1.0, 0.0)), f.x),
                   mix(vHash21(i + float2(0.0, 1.0)), vHash21(i + float2(1.0, 1.0)), f.x), f.y);
    }

    float vFbm2(float2 p) {
        const float2x2 m = float2x2(0.80, 0.60, -0.60, 0.80);
        float v = 0.62 * vNoise(p);
        p = m * p * 2.03;
        v += 0.38 * vNoise(p);
        return v;
    }

    float3 spectralIridescence(float x) {
        return 0.5 + 0.5 * cos(6.28318 * (x + float3(0.0, 0.33, 0.67)));
    }

    struct LiquidFieldSample {
        float field;
        float2 grad;
        float shadowField;
        float tintOffset;
    };

    inline void accumulateDroplet(
        float2 pos,
        float2 sPos,
        float4 drop,
        thread float& field,
        thread float2& grad,
        thread float& shadowField,
        thread float& weightedTint
    ) {
        if (drop.z <= 0.00002) { return; }
        float2 d = pos - drop.xy;
        float invDenom = 1.0 / (dot(d, d) + 0.0042);
        float contrib = drop.z * invDenom;
        field += contrib;
        grad += (-2.0 * contrib * invDenom) * d;
        weightedTint += contrib * drop.w;
        float2 sd = sPos - drop.xy;
        shadowField += drop.z / (dot(sd, sd) + 0.0050);
    }

    // 单遍解析梯度随机液态势场（主液池支持 360° 真机重力方向、摇晃飞溅与平放桌面环形离心铺展，8 颗随机液滴自带独立大小与双色浓度）：
    LiquidFieldSample evaluateLiquidCavity(float2 pos, float r, constant VinylUniforms& u) {
        float2 poolDir = u.liquidAxes.xy;
        float2 tangentDir = u.liquidAxes.zw;
        float amp1 = u.liquidWave.x;
        float amp2 = u.liquidWave.y;
        float wallAmp = u.liquidWave.z;
        float flatness = u.liquidWave.w;
        float amp3 = (amp1 + amp2) * 0.36;
        float vel = u.params0.z;

        float along = dot(pos, tangentDir);
        float rawDepth = dot(pos, poolDir);
        float sideDepth = rawDepth + 0.055;
        float flatScale = 0.58 + 0.42 * vel;
        float flatDepth = (r - 0.635) * flatScale;

        float ph1 = along * 5.1 - u.liquidPhases.x;
        float ph2 = along * 9.3 + u.liquidPhases.y;
        float ph3 = along * 2.85 + u.liquidPhases.z;

        float slosh = sin(ph1) * amp1 + sin(ph2) * amp2 + cos(ph3) * amp3;
        float dSloshDAlong = cos(ph1) * (5.1 * amp1) + cos(ph2) * (9.3 * amp2) - sin(ph3) * (2.85 * amp3);

        // 沿真实重力切向旋转的顺时针攀爬液脊（无论手机正持、横持或倒置均紧贴上升侧壁）
        float wx = (along + 0.60) * 3.1;
        float wy = smoothstep(0.48, -0.36, rawDepth);
        float bellWx = 1.0 / (1.0 + wx * wx * 1.15);
        float wallCrest = wallAmp * bellWx * wy;
        float2 gradWall = tangentDir * (-2.30 * wx * 3.1 * wallCrest * bellWx) + poolDir * (-wallAmp * bellWx * 0.75);

        float baseDepth = mix(sideDepth, flatDepth, flatness);
        float2 baseGrad = mix(poolDir, (pos / max(r, 0.05)) * flatScale, flatness);

        float h = baseDepth + slosh + wallCrest;
        float tPool = saturate((h + 0.23) * 2.2727273);
        float field = tPool * tPool * (3.0 - 2.0 * tPool) * 1.26;
        float dPoolDh = (6.0 * tPool * (1.0 - tPool) * 2.2727273) * 1.26;
        float2 grad = dPoolDh * (baseGrad + tangentDir * dSloshDAlong + gradWall);

        float2 shadowShift = mix(poolDir * 0.024 + tangentDir * 0.014, float2(0.018, 0.022), flatness);
        float2 sPos = pos - shadowShift;
        float sSide = dot(sPos, poolDir) + 0.055;
        float sFlat = (length(sPos) - 0.635) * flatScale;
        float sT = saturate((mix(sSide, sFlat, flatness) + slosh * 0.90 + wallCrest * 0.85 + 0.23) * 2.2727273);
        float shadowField = sT * sT * (3.0 - 2.0 * sT) * 1.26;
        float weightedTint = 0.0;

        accumulateDroplet(pos, sPos, u.drop0, field, grad, shadowField, weightedTint);
        accumulateDroplet(pos, sPos, u.drop1, field, grad, shadowField, weightedTint);
        accumulateDroplet(pos, sPos, u.drop2, field, grad, shadowField, weightedTint);
        accumulateDroplet(pos, sPos, u.drop3, field, grad, shadowField, weightedTint);
        accumulateDroplet(pos, sPos, u.drop4, field, grad, shadowField, weightedTint);
        accumulateDroplet(pos, sPos, u.drop5, field, grad, shadowField, weightedTint);
        accumulateDroplet(pos, sPos, u.drop6, field, grad, shadowField, weightedTint);
        accumulateDroplet(pos, sPos, u.drop7, field, grad, shadowField, weightedTint);
        float tintOffset = weightedTint / max(field, 0.35);
        return { field, grad, shadowField, tintOffset };
    }

    \#(turntableShader)

    fragment float4 vinylOpticalFragment(QuadVarying in [[stage_in]],
                                         constant VinylUniforms& u [[buffer(0)]],
                                         #ifdef PRIMUSE_TURNTABLE
                                         texture2d<float> materialTex [[texture(1)]],
                                         #endif
                                         texture2d<float> coverTex [[texture(0)]]) {
        constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_edge);

        float2 q = in.uv;
        float qr = length(q);
        // 导数要在相邻片元提前退出前取得，否则透明留白处可能出现断续的外圈。
        float aa = max(fwidth(qr) * (0.85 / 0.955), 0.0016);
        if (qr >= 0.996) {
            return float4(0.0);
        }

        int mode = int(u.params1.x + 0.5);
        float3 colA = u.colorA.rgb;
        float3 colB = u.colorB.rgb;

        float2 shadowOffset = q - float2(0.0, mode == 0 ? 0.015 : 0.020);
        float sr = length(shadowOffset);
        float softDropShadow = (1.0 - smoothstep(0.934, mode == 0 ? 0.974 : 0.968, sr))
                             * (mode == 0 ? 0.16 : 0.075);
        float3 shadowTint = (mode == 0) ? float3(0.0) : saturate((colA + colB) * 0.26);

        float2 p = q / 0.955;
        float r = length(p);
        float outerMask = 1.0 - smoothstep(0.992 - aa, 0.992 + aa, r);
        if (mode >= 7 && r < 0.038) {
            float rim = smoothstep(0.029 - aa, 0.029 + aa, r);
            return float4(mix(float3(0.07), float3(0.69, 0.71, 0.76), rim), 1.0);
        }
        float holeMask = smoothstep(0.031 - aa, 0.031 + aa, r);
        float discMask = outerMask * holeMask;

        if (discMask <= 0.0005) {
            float rimHalo = (r > 0.5) ? softDropShadow : 0.0;
            return float4(shadowTint * rimHalo, rimHalo);
        }

        float rot = u.params0.x;
        float time = u.params0.y;
        float vel = u.params0.z;
        float seedPhase = u.params1.y;
        float bass = u.params1.z;
        bool hasCover = u.params1.w > 0.5;

        float ca = u.rotAndLight.x;
        float sa = u.rotAndLight.y;
        float2 pRot = float2(p.x * ca + p.y * sa, -p.x * sa + p.y * ca);
        float2 pCover = (u.params1.w > 1.5) ? pRot : p;
        float2 dirP = p / max(r, 0.0001);

        bool isPicture = (mode == 6) && hasCover;
        #ifdef PRIMUSE_LAYERED_ARTWORK
        isPicture = mode == 6;
        #endif
        float labelR = isPicture ? 1.0 : (mode >= 10 ? 0.34 : (mode >= 7 ? 0.50 : 0.368));

        // 中心圆标区快速通道：跳过整套音槽三角函数与 `atan2`，节省 ~14% 片元开销
        if (r <= labelR && !isPicture) {
            #ifdef PRIMUSE_TURNTABLE
            if (mode >= 7) {
                float2 labelUV = 0.5 + pCover * (0.5 / labelR);
                float3 inset = hasCover ? coverTex.sample(smp, labelUV, bias(-0.35f)).rgb
                                        : mix(colA * 0.12 + 0.06, colA * 0.50 + 0.14, 0.5 - p.y);
                float collar = smoothstep(labelR - 1.6 * aa, labelR, r);
                return float4(mix(inset, turntableCollar(dirP), collar), 1.0);
            }
            #endif
            if (!hasCover) {
                float cd = (r - labelR) * 190.0;
                float collar = exp(-cd * cd);
                float3 collarTint = (mode == 0) ? float3(0.92, 0.76, 0.44) : float3(0.86, 0.88, 0.92);
                float cAlpha = saturate(collar * 0.85) * discMask;
                return float4(collarTint * cAlpha, cAlpha);
            }
            float2 labelUV = 0.5 + pCover * (0.5 / labelR);
            float3 artRGB = coverTex.sample(smp, labelUV, bias(-0.35f)).rgb;
            float paperShade = 0.94 + 0.09 * dot(-dirP, float2(0.557, 0.830));
            float sd = (r - 0.275) * 140.0;
            float stamperCrease = exp(-sd * sd);
            artRGB *= paperShade * (1.0 - stamperCrease * 0.14);
            artRGB += float3(1.0) * stamperCrease * 0.09 * saturate(dot(-dirP, float2(0.7, 0.7)));
            float cd = (r - labelR) * 190.0;
            float collar = exp(-cd * cd);
            float3 collarTint = (mode == 0) ? float3(0.92, 0.76, 0.44) : float3(0.86, 0.88, 0.92);
            float3 labelOut = mix(artRGB, collarTint, collar * 0.60);
            float spd = (r - 0.036) * 260.0;
            labelOut = mix(labelOut, float3(0.82, 0.84, 0.88), exp(-spd * spd) * 0.68);
            return float4(saturate(labelOut) * discMask, discMask);
        }

        #ifdef PRIMUSE_TURNTABLE
        if (mode >= 7) {
            float3 surface = mode >= 10
                ? pressedSurface(mode, r, dirP, pRot, colA, colB, time, aa, materialTex)
                : turntableSurface(mode, r, dirP, pRot, colA, time, bass, aa);
            // 抗锯齿过渡带也要合成底下的阴影，避免透明度降到零后又在盘外突然升高。
            float shadow = softDropShadow * (1.0 - discMask);
            return float4(surface * discMask + shadowTint * shadow, discMask + shadow);
        }
        #endif

        // 仅拼色（mode 1）、星尘泼墨（mode 3）与冰透水波（mode 4）需要盘面极角 `atan2`；
        // 液态流光胶（mode 5）与黑胶/大理石/画胶完全免去逐像素 `atan2` 与多组三角函数，大幅压低 GPU 填充耗时。
        float screenAngle = 0.0;
        float rotAngle = 0.0;
        if (mode == 1 || mode == 3 || mode == 4) {
            screenAngle = atan2(p.y, p.x);
            float rawRot = screenAngle - rot + 3.14159265;
            rotAngle = rawRot - 6.2831853 * floor(rawRot * 0.15915494);
        }

        float3 smoke = mix(float3(0.14, 0.14, 0.19), (colA + colB) * 0.22, 0.35);
        bool inGrooveZone = (r >= 0.382 && r <= 0.960) || isPicture;

        // 用代数向量和角恒等式替代逐像素 6 次 `sin/cos`：sin(rot + screenAngle) = sa*dirP.x + ca*dirP.y
        float sinRotPlusAng = sa * dirP.x + ca * dirP.y;
        float wobble = sinRotPlusAng * 0.045 + (dirP.x * ca + dirP.y * sa) * 0.016;
        float2 baseL = u.rotAndLight.zw;
        float2 lightDir1 = normalize(baseL + wobble * float2(-baseL.y, baseL.x));
        float2 lightDir2 = float2(lightDir1.x * 0.8525 - lightDir1.y * 0.5227, lightDir1.x * 0.5227 + lightDir1.y * 0.8525);
        float aniso1 = abs(dot(dirP, float2(-lightDir1.y, lightDir1.x)));
        float aniso2 = abs(dot(dirP, lightDir2));
        float aniso1Sq = aniso1 * aniso1;
        float aniso1Pow4 = aniso1Sq * aniso1Sq;
        float aniso1Pow10 = aniso1Pow4 * aniso1Pow4 * aniso1Sq;

        float d1 = (r - 0.82) * 96.0;
        float d2 = (r - 0.68) * 100.0;
        float d3 = (r - 0.55) * 96.0;
        float trackGap = 1.0 / (1.0 + d1 * d1) + 1.0 / (1.0 + d2 * d2) + 1.0 / (1.0 + d3 * d3);
        float deadwax = 1.0 - smoothstep(0.385, 0.448, r);
        float leadIn = smoothstep(0.932, 0.958, r);
        float grooveEnvelope = saturate(1.0 - trackGap * 0.72 - deadwax * 0.85 - leadIn * 0.96);

        float rotMod = pRot.x * 2.6 - pRot.y * 2.1;
        // 当细槽周期接近两个像素时只衰减高频分量，保留原有的低频纹路和反光。
        float grooveDetail = 1.0 - smoothstep(0.0021, 0.0031, aa);
        float microGroove = sin(r * 1320.0 + rotMod) * (0.56 * grooveDetail)
                          + sin(r * 520.0 - rot * 0.5) * 0.44;
        float grooveRelief = microGroove * grooveEnvelope;
        float spiralLeadOut = deadwax * smoothstep(0.90, 0.996, cos((r - 0.385) * 195.0 - rotMod * 1.4));

        float3 bodyColor = float3(0.022, 0.022, 0.028);
        float bodyAlpha = 0.985;

        if (isPicture) {
            float2 labelUV = 0.5 + pCover * 0.5;
            bodyColor = hasCover ? coverTex.sample(smp, labelUV, bias(-0.35f)).rgb : float3(0.0);
            bodyAlpha = 0.985;
        } else if (mode == 1) {
            float shifted = fmod(rotAngle + seedPhase, 6.2831853);
            float melt = (vFbm2(pRot * 3.4 + float2(time * 0.14, -time * 0.11)) - 0.5) * 0.30
                       + sin(r * 16.0 + seedPhase) * 0.045;
            float s1 = smoothstep(2.02, 2.20, shifted + melt);
            float s2 = smoothstep(4.12, 4.30, shifted - melt * 0.85);

            float silk = vFbm2(pRot * 4.6 + float2(cos(time * 0.38), sin(time * 0.31)) * 0.65);
            float pearl = smoothstep(0.35, 0.82, silk);

            float3 wedgeA = mix(colA * 0.86, min(float3(1.0), colA * 1.24 + 0.10), pearl * 0.54);
            float3 wedgeB = mix(colB * 0.88, min(float3(1.0), colB * 1.20 + 0.12), (1.0 - pearl) * 0.52);
            float3 wedgeClear = mix(smoke * 0.95, (colA + colB) * 0.36, 0.42 + pearl * 0.24);

            bodyColor = mix(wedgeA, mix(wedgeB, wedgeClear, s2), s1);
            float backlit = saturate(dot(-dirP, float2(0.622, 0.783))) * 0.24;
            bodyColor += bodyColor * backlit;
            bodyAlpha = mix(0.86, 0.76, s2 * s1);
        } else if (mode == 2) {
            float2 warp = float2(
                vFbm2(pRot * 2.6 + float2(time * 0.24, seedPhase)),
                vFbm2(pRot * 2.6 + float2(-time * 0.21, seedPhase + 4.2))
            );
            float swirl = vFbm2(pRot * 3.5 + warp * 2.1 + float2(rot * 0.06, -time * 0.15));
            float vein = sin(swirl * 11.0 + r * 5.0 - time * 0.8) * 0.5 + 0.5;
            float3 irid = spectralIridescence(swirl * 1.4 + dot(dirP, lightDir1) * 0.45);
            bodyColor = mix(smoke * 0.42, colA * 1.08, smoothstep(0.22, 0.78, swirl));
            bodyColor = mix(bodyColor, colB * 1.05 + 0.08, smoothstep(0.45, 0.96, vein) * 0.72);
            bodyColor += irid * (aniso1Pow4 * aniso1Sq) * 0.16 * vein;
            bodyAlpha = 0.91;
        } else if (mode == 3) {
            float3 crystalBase = mix(smoke * 0.70 + colB * 0.26, colA * 0.48 + smoke * 0.30, r * 0.55);
            float cellAng = floor(fmod(rotAngle * 22.0 + seedPhase * 7.0, 138.0));
            float h1 = fract(sin(cellAng * 12.9898) * 43758.5453);
            float h2 = fract(sin(cellAng * 78.233) * 29143.1234);
            float inR = 0.38 + h1 * 0.24;
            float outR = min(0.95, inR + 0.12 + h2 * 0.32);
            float ribbon = smoothstep(inR, inR + 0.03, r) * (1.0 - smoothstep(outR - 0.04, outR, r))
                         * smoothstep(0.38, 0.72, h2);
            float3 splashTint = (h1 > 0.5) ? colA * 1.15 : colB * 1.15;
            bodyColor = mix(crystalBase, splashTint, ribbon * 0.82);

            float glitterSpark = 0.0;
            for (int layer = 0; layer < 2; ++layer) {
                float scale = (layer == 0) ? 92.0 : 148.0;
                float2 gUV = pRot * scale + float2(float(layer) * 19.7, seedPhase * 3.1);
                float2 gCell = floor(gUV);
                float2 gLocal = fract(gUV) - 0.5;
                float rnd = vHash21(gCell);
                if (rnd > 0.42) {
                    float2 jitter = float2(fract(rnd * 17.3), fract(rnd * 43.7)) - 0.5;
                    float dist = length(gLocal - jitter * 0.52);
                    float grain = 1.0 - smoothstep(0.06, 0.22, dist);
                    float facetAngle = rnd * 6.2831853 + rot * (layer == 0 ? 2.0 : -3.0);
                    float c = saturate(cos(facetAngle - screenAngle) * 0.5 + 0.5);
                    float c4 = c * c; c4 *= c4;
                    float glint = c4 * c4 * c4 * c4;
                    float coneBoost = 0.35 + 1.45 * aniso1Pow4;
                    glitterSpark += grain * glint * coneBoost * (layer == 0 ? 1.0 : 0.75);
                }
            }
            float3 sparkColor = mix(float3(1.0, 0.94, 0.82), min(float3(1.0), colA + 0.45), 0.45);
            bodyColor += sparkColor * min(glitterSpark, 1.35);
            bodyAlpha = saturate(0.80 + ribbon * 0.12 + min(glitterSpark, 0.20));
        } else if (mode == 4) {
            float wave1 = sin(r * 34.0 - time * 2.6 + sin(rotAngle * 4.0 + rot) * 0.8);
            float wave2 = cos(r * 52.0 - time * 1.9 - cos(rotAngle * 3.0) * 0.9);
            float cw = saturate(wave1 * 0.5 + wave2 * 0.5 + 0.5);
            float caustic = cw * cw * cw * cw;
            bodyColor = mix(colA * 0.84 + 0.05, colB * 0.86 + 0.04, smoothstep(0.36, 0.96, r));
            bodyColor += (min(float3(1.0), colB * 0.6 + 0.50)) * caustic * (0.28 + bass * 0.22);
            bodyColor += spectralIridescence(r * 2.2 - time * 0.25) * 0.09 * r;
            bodyAlpha = 0.76 + caustic * 0.12;
        } else if (mode == 5) {
            float innerChamber = smoothstep(0.388, 0.398, r);
            float outerChamber = 1.0 - smoothstep(0.920, 0.930, r);
            float chamberMask = innerChamber * outerChamber;
            float si = (r - 0.392) * 185.0;
            float so = (r - 0.926) * 175.0;
            float sealInner = 1.0 / (1.0 + si * si);
            float sealOuter = 1.0 / (1.0 + so * so);

            float3 clearAcrylic = mix(smoke * 0.38, (colA + colB) * 0.28, 0.55);
            float3 jewelAcrylicRim = mix(
                colA * 0.58 + colB * 0.34 + 0.10,
                colB * 0.56 + colA * 0.36 + 0.12,
                0.5 + 0.5 * dirP.x
            );
            float3 outerWeldedRim = mix(
                clearAcrylic * 1.15 + (colA + colB) * 0.20,
                jewelAcrylicRim,
                smoothstep(0.924, 0.986, r)
            );
            float outerRimAlpha = mix(0.64, 0.80, smoothstep(0.936, 0.990, r));

            if (chamberMask > 0.002) {
                LiquidFieldSample sample = evaluateLiquidCavity(p, r, u);
                float fC = sample.field;
                float liqMask = smoothstep(0.76, 0.845, fC) * chamberMask;
                float shadowMask = smoothstep(0.76, 0.92, sample.shadowField) * (1.0 - liqMask) * chamberMask;

                float3 normal = normalize(float3(-sample.grad * 0.20, 1.0));
                float3 halfVec = normalize(float3(u.rotAndLight.z * 0.42 - 0.04, u.rotAndLight.w * 0.42 - 0.14, 0.86));
                float ndh = saturate(dot(normal, halfVec));
                float ndh4 = ndh * ndh; ndh4 *= ndh4;
                float wetSpecular = ndh4 * ndh4 * ndh4 * ndh4 * ndh4;
                float meniscusRim = saturate(1.0 - normal.z) * smoothstep(0.68, 0.94, fC);

                // 单八度域扭曲流纹 + 独立液滴双色偏置（sample.tintOffset）：既有非周期油彩丝滑交融，又省去二阶 FBM 开销
                float drift = u.liquidPhases.w;
                float2 flowDir = u.liquidAxes.zw;
                float2 flowWarp = float2(
                    sin(p.y * 4.9 + u.liquidPhases.x * 0.55),
                    cos(p.x * 5.1 - u.liquidPhases.y * 0.42)
                ) * 0.26;
                float2 streamUV = p * 2.85 + flowWarp + flowDir * (-drift * 0.42) + float2(0.0, -drift * 0.31);
                float oilRibbon = vNoise(streamUV * 1.75 + float2(seedPhase, fC * 1.05));
                float oilVein = saturate(sin(oilRibbon * 8.6 + fC * 2.4 - u.liquidPhases.z * 0.85) * 0.5 + 0.5 + sample.tintOffset);

                float thickness = saturate((fC - 0.76) * 1.40);
                float3 fluidCore = mix(colA * 1.20, colB * 1.18 + 0.06, smoothstep(0.20, 0.80, oilVein));
                float3 pearlStreak = min(float3(1.0), (colA + colB) * 0.72 + 0.32);
                fluidCore = mix(fluidCore, pearlStreak, smoothstep(0.70, 0.97, oilRibbon) * 0.40);

                fluidCore = mix(min(float3(1.0), fluidCore * 1.22 + 0.08), fluidCore * 0.76, thickness * 0.66);
                fluidCore *= (1.0 - meniscusRim * 0.38);
                float rimDot = saturate(dot(normal.xy, float2(-0.58, -0.81)));
                float rimGlint = meniscusRim * (rimDot * rimDot);
                fluidCore += float3(0.98, 0.99, 1.0) * (wetSpecular * 0.82 + rimGlint * 0.58);

                // 随机起灭微气泡：每格拥有独立随机闪烁速率、漂移摆幅与诞生相位，不再呈传送带式匀速平移
                float2 bubbleUV = (p + flowWarp * 0.32) * 32.0 + flowDir * (-drift * 1.6) + float2(0.0, drift * 2.1);
                float2 bCell = floor(bubbleUV);
                float bRnd = vHash21(bCell);
                if (bRnd > 0.83 && liqMask > 0.05) {
                    float bPulse = sin(drift * (1.8 + fract(bRnd * 13.7) * 2.6) + bRnd * 37.7);
                    if (bPulse > 0.15) {
                        float2 bJitter = (float2(fract(bRnd * 19.3), fract(bRnd * 41.9)) - 0.5) * 0.38;
                        float2 bDelta = fract(bubbleUV) - 0.5 - bJitter;
                        float bRadSq = dot(bDelta, bDelta);
                        float maxRSq = 0.014 + fract(bRnd * 7.3) * 0.024;
                        float bubble = saturate(1.0 - bRadSq / maxRSq) * saturate((bPulse - 0.15) * 1.2) * thickness;
                        fluidCore += float3(0.95, 0.98, 1.0) * (bubble * 0.62);
                    }
                }

                float3 emptyCavity = clearAcrylic * (1.0 - shadowMask * 0.45) + colA * shadowMask * 0.18;
                float emptyAlpha = 0.22 + shadowMask * 0.20;

                float3 chamberColor = mix(emptyCavity, fluidCore, liqMask);
                float chamberAlpha = mix(emptyAlpha, mix(0.82, 0.96, thickness), liqMask);

                bodyColor = mix(outerWeldedRim, chamberColor, outerChamber);
                bodyAlpha = mix(outerRimAlpha, chamberAlpha, outerChamber);
            } else {
                bodyColor = (r < 0.5) ? clearAcrylic * 0.82 : outerWeldedRim;
                bodyAlpha = (r < 0.5) ? 0.72 : outerRimAlpha;
            }
            bodyColor += (colA * 0.45 + colB * 0.25) * (sealInner * 0.22 + sealOuter * 0.15);
        } else if (mode == 0) {
            bodyColor = float3(0.022, 0.022, 0.027);
            bodyAlpha = 0.99;
        }

        // 表层旋转音槽蝴蝶结丝绸反光（0.918..0.952 提前平滑归零，绝不在外沿留下任何白圈）
        if (inGrooveZone) {
            float outerSpecFade = 1.0 - smoothstep(0.918, 0.952, r);
            float aniso1Pow14 = aniso1Pow10 * aniso1Pow4;
            float aniso1Pow28 = aniso1Pow14 * aniso1Pow14;
            float aniso1Pow84 = aniso1Pow28 * aniso1Pow28 * aniso1Pow28;
            float a2Sq = aniso2 * aniso2;
            float a2Pow8 = (a2Sq * a2Sq) * (a2Sq * a2Sq);
            float a2Pow24 = a2Pow8 * a2Pow8 * a2Pow8;

            float specWide = aniso1Pow14 * (0.18 + 0.10 * grooveEnvelope);
            float specSharp = aniso1Pow84 * (0.25 + 0.13 * vel);
            float specSecond = a2Pow24 * 0.08;

            float mirrorGlint = (trackGap * 0.40 + spiralLeadOut * 0.52) * aniso1Pow10;
            float grooveMod = 1.0 + grooveRelief * (isPicture ? 0.06 : (mode == 5 ? 0.085 : 0.13));
            bodyColor *= grooveMod;

            float3 rainbow = spectralIridescence(r * 5.2 - aniso1 * 1.8 + wobble * 4.0);
            float iridStrength = (mode == 0 ? 0.075 : 0.090) * aniso1Pow10 * grooveEnvelope;

            float sheenScale = (isPicture ? 0.68 : 1.0) * outerSpecFade;
            bodyColor += float3(0.96, 0.97, 1.0) * (specWide + specSharp + specSecond + mirrorGlint) * sheenScale;
            bodyColor += rainbow * iridStrength * outerSpecFade;
        }

        // 经典黑胶保留深黑斜切收边；彩胶与画胶走同色系宝石折射斜切 + 各向异性边缘流光，彻底消除外圈黑线且不在深浅背景留白圈
        if (mode == 0) {
            float edgeBevel = smoothstep(0.944, 0.992, r);
            bodyColor = mix(bodyColor, float3(0.012, 0.012, 0.016), edgeBevel * 0.84);
            bodyAlpha = mix(bodyAlpha, 0.985, edgeBevel * 0.82);
        } else {
            float edgeChamfer = smoothstep(0.964, 0.992, r);
            float3 jewelEdge = saturate(bodyColor * 0.90 + (colA * 0.52 + colB * 0.48) * 0.16);
            bodyColor = mix(bodyColor, jewelEdge, edgeChamfer * (isPicture ? 0.22 : 0.38));
            float rd = (r - 0.982) * 150.0;
            float rimRefraction = exp(-rd * rd) * (0.07 + 0.15 * aniso1Pow4);
            bodyColor += mix((colA + colB) * 0.52, float3(1.0), 0.42) * rimRefraction;
            bodyAlpha = mix(bodyAlpha, max(bodyAlpha, isPicture ? 0.96 : 0.84), edgeChamfer * 0.32);
        }

        float spd = (r - 0.036) * 220.0;
        float spindleRim = 1.0 / (1.0 + spd * spd);
        bodyColor = mix(bodyColor, float3(0.82, 0.84, 0.88), spindleRim * 0.68);

        if (isPicture && !hasCover) {
            // 动态封面在下层，这里仅合成音槽高光、轴心和边缘。
            float alpha = saturate(max(max(bodyColor.r, bodyColor.g), bodyColor.b) + 0.05 - grooveRelief * 0.04);
            return float4(saturate(bodyColor), alpha) * discMask;
        }
        float fgAlpha = saturate(bodyAlpha) * discMask;
        float bgShadow = (r > 0.5) ? softDropShadow * (1.0 - fgAlpha) : 0.0;
        float outAlpha = saturate(fgAlpha + bgShadow);
        float3 premulRGB = saturate(bodyColor) * fgAlpha + shadowTint * bgShadow;
        return float4(premulRGB, outAlpha);
    }
    """#
}
