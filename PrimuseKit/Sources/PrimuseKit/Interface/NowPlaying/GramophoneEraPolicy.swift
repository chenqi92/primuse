import Foundation
import simd

/// iPhone Duo 桌面留声机的四个标志性工业设计纪元。
public enum GramophoneEra: Int, CaseIterable, Identifiable, Sendable {
    /// 古典胡桃木底座 + 12 瓣黄铜大喇叭留声机。
    case antiqueHorn = 0
    /// 复古圆角箱式电唱机 + 金属声学格栅 + 弧形镀铬唱臂。
    case vintageSuitcase = 1
    /// 经典拉丝金属直驱黑胶台 + 频闪测速环 + S 形平衡配重唱臂。
    case studioDirectDrive = 2
    /// 现代高透磨砂亚克力悬浮唱机 + 专辑色导光底环 + 碳纤维极简直臂。
    case modernAcrylic = 3

    public var id: Int { rawValue }

    /// 归一化演变轴上的锚点位置 `0...1`。
    public var landmark: Double {
        Double(rawValue) / Double(Self.allCases.count - 1)
    }

    public var symbolName: String {
        switch self {
        case .antiqueHorn: "hifispeaker.and.homepodmini"
        case .vintageSuitcase: "latch.2.case"
        case .studioDirectDrive: "dial.medium"
        case .modernAcrylic: "opticaldisc"
        }
    }

    public var accessibilityKey: String {
        switch self {
        case .antiqueHorn: "duo_era_antique"
        case .vintageSuitcase: "duo_era_vintage"
        case .studioDirectDrive: "duo_era_studio"
        case .modernAcrylic: "duo_era_modern"
        }
    }
}

/// 留声机从古典向现代连续拖动演变的插值权重与空间锚点。
///
/// 转盘圆心与黑胶盘面高度按权重平滑过渡，确保拖动演变条时唱片旋转相位和空间圆心连续不跳变；
/// 各纪元机身与唱臂按 C1 连续曲线平滑接替，规避跨拓扑网格直接顶点变形产生的破面。
public struct GramophoneEraBlend: Equatable, Sendable {
    public static let storageKey = "duoGramophoneEvolution"
    public static let defaultProgress: Double = 0

    /// 归一化演变进度 `0...1`。
    public let progress: Double
    /// 四个纪元部件的平滑权重（`x`=古典号角, `y`=复古箱式, `z`=金属直驱, `w`=现代透明），总和恒为 1。
    public let weights: SIMD4<Float>

    public init(progress: Double) {
        let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
        self.progress = clamped

        let segments = Float(GramophoneEra.allCases.count - 1)
        let scaled = Float(clamped) * segments
        let index = min(Int(floor(scaled)), Int(segments) - 1)
        let local = min(max(scaled - Float(index), 0), 1)
        let smooth = local * local * (3 - 2 * local)

        var w = SIMD4<Float>.zero
        w[index] = 1 - smooth
        w[min(index + 1, 3)] += smooth
        self.weights = w
    }

    /// 当前进度最接近的纪元节点。
    public var dominantEra: GramophoneEra {
        let index = min(max(Int((progress * 3).rounded()), 0), 3)
        return GramophoneEra(rawValue: index) ?? .antiqueHorn
    }

    /// 共享黑胶盘面的中心坐标 `(x, y, z)`：随底座从高箱体向现代薄底盘降低而平滑下移。
    public var recordCenter: SIMD3<Float> {
        let c0 = SIMD3<Float>(-0.14, 0.523, 0.065)
        let c1 = SIMD3<Float>(-0.10, 0.432, 0.055)
        let c2 = SIMD3<Float>(-0.08, 0.318, 0.045)
        let c3 = SIMD3<Float>(-0.06, 0.256, 0.040)
        return c0 * weights.x + c1 * weights.y + c2 * weights.z + c3 * weights.w
    }

    /// 共享转盘托盘外缘的频闪点阵强度（金属直驱纪元最显著）。
    public var strobeStrength: Float {
        weights.z
    }

    /// 现代亚克力底盘的透光与专辑色呼吸底光强度。
    public var acrylicGlowStrength: Float {
        weights.w
    }

    /// 靠近四个纪元锚点时提供轻度磁吸，松手或慢拖经过节点时给出清晰手感。
    public static func snapped(_ rawProgress: Double, magnetRadius: Double = 0.036) -> (progress: Double, landmark: GramophoneEra?) {
        let clamped = rawProgress.isFinite ? min(max(rawProgress, 0), 1) : 0
        for era in GramophoneEra.allCases {
            if abs(clamped - era.landmark) <= magnetRadius {
                return (era.landmark, era)
            }
        }
        return (clamped, nil)
    }
}
