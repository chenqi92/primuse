import Foundation

/// 只按盘面本身的尺寸分配绘制缓冲，悬浮舞台逐帧变化的透视投影不参与计算。
public enum VinylRenderPolicy {
    public static func drawableSide(
        points: Double, scale: Double, liquid: Bool, preview: Bool, constrained: Bool
    ) -> Int {
        guard points.isFinite, points > 0, scale.isFinite, scale > 0 else { return 0 }
        let limit: Double
        if preview {
            limit = 512
        } else if constrained {
            limit = liquid ? 576 : 768
        } else {
            // 液态胶每个片元还要计算液滴场、法线和折射。
            limit = liquid ? 816 : 1_152
        }
        let density = preview || constrained ? min(scale, 2) : scale
        return max(4, Int(min(limit, points * density).rounded()))
    }

    public static func coverSide(width: Int, height: Int, fullFace: Bool) -> Int {
        // 方形居中裁切不能从短边放大出新的细节。
        max(0, min(width, height, fullFace ? 1_152 : 576))
    }
}

/// 普通唱盘、iPhone Duo 留声机与全屏沉浸黑胶使用的压盘材质。
///
/// 键名不带点号，避免 `@AppStorage` 退化为监听整个 `UserDefaults` 变更通知。
public enum VinylPressingStyle: String, CaseIterable, Identifiable, Sendable {
    /// 按专辑或曲目稳定自动调配彩胶与动态液态胶，每张专辑都有专属盘面且跨次打开保持一致。
    case automatic
    case moonPearl
    case tidalWave
    case solarEclipse
    case celadonInk
    case vermilionBrush
    case midnightNacre
    /// 三色扇区半透拼色彩胶，边缘带压盘热熔自然过渡。
    case triColorSplit
    /// 多重旋涡云纹大理石彩胶。
    case marbleSwirl
    /// 半透底盘叠加放射状压盘飞溅墨点。
    case splatter
    /// 高透水晶质感彩胶，透出底层转盘垫明暗层次。
    case translucentCrystal
    /// 动态液态流光夹层胶，内部流体随播放时间与低频能量折射流动。
    case liquidCore
    /// 全盘画胶，将封面（含动态封面）或本地盘面图铺满整张盘面并叠压音槽反光。
    case pictureDisc
    /// 经典深黑胶面与高对比各向异性音槽扇形反光。
    case classicBlack

    public static let storageKey = "playerVinylPressingStyle"
    public static let prefersDiscFaceKey = "immersiveVinylPrefersDiscFace"
    public static let prefersDiscFaceByDefault = false
    public static let turntableStorageKey = "playerTurntablePressingStyle"
    public static let turntableCoverRotatesKey = "playerTurntableCoverRotates"
    public static let turntableCoverRotatesByDefault = true
    public static let sharedStyles = allCases.filter { $0.defaultTintHex == nil }

    /// 传给盘面着色器 `params1.w` 的封面状态：`0` 无封面，`1` 固定封面不随盘转，`2` 封面随盘旋转。
    public static func coverUniformFlag(hasCover: Bool, rotatesCover: Bool) -> Float {
        guard hasCover else { return 0 }
        return rotatesCover ? 2 : 1
    }
    public static let legacyDuoDiscKey = "primuse.player.duo.gramophone.disc"
    public static let defaultValue: Self = .automatic

    /// 自动配胶轮换池：兼顾静态高质感彩胶与动态液态胶。
    public static let automaticPool: [Self] = [
        .triColorSplit,
        .marbleSwirl,
        .splatter,
        .translucentCrystal,
        .liquidCore
    ]

    /// 手选具体材质时保留音槽和中央封面，不能用专辑目录里的盘面图覆盖。
    public var supportsDiscFace: Bool { self == .automatic || self == .pictureDisc }

    public func usesDiscFace(preferred: Bool = Self.prefersDiscFaceByDefault) -> Bool {
        preferred && supportsDiscFace
    }

    public var id: String { rawValue }

    public init(storedValue: String) {
        self = Self.sharedStyles.first { $0.rawValue == storedValue } ?? .defaultValue
    }

    /// 升级后普通唱盘沿用原有选择。首次单独选定后，沉浸模式和留声机不再影响它。
    public static func turntableSelection(rawValue: String, sharedValue: String) -> Self {
        Self(rawValue: rawValue) ?? Self(storedValue: sharedValue)
    }

    public var defaultTintHex: String? {
        switch self {
        case .moonPearl: "A4C6F6"
        case .tidalWave: "328BFF"
        case .solarEclipse: "FF5A14"
        case .celadonInk: "087D88"
        case .vermilionBrush: "FF502E"
        case .midnightNacre: "B9C7EA"
        default: nil
        }
    }

    public var turntableTextureName: String? {
        switch self {
        case .celadonInk: "VinylCeladon"
        case .vermilionBrush: "VinylVermilion"
        case .midnightNacre: "VinylNacre"
        default: nil
        }
    }

    public var turntableSpinPeriod: Double { turntableTextureName == nil ? 20 : 26 }

    public var tintStorageKey: String {
        "playerTurntableTint_" + rawValue
    }

    /// 兼容 iPhone Duo 留声机旧版整数盘面偏好：未写入新统一键时保留用户旧选择。
    public static func resolvedStored(
        rawValue: String?,
        legacyDuoDisc: Int? = nil
    ) -> Self {
        if let rawValue, let parsed = sharedStyles.first(where: { $0.rawValue == rawValue }) {
            return parsed
        }
        switch legacyDuoDisc {
        case 0?:
            return .marbleSwirl
        case 1?:
            return .classicBlack
        case 2?:
            return .pictureDisc
        default:
            return .defaultValue
        }
    }

    /// 将 `.automatic` 按曲目/专辑种子稳定映射为具体压盘样式（使用确定性 FNV-1a 64 位散列）。
    public func resolved(seed: String) -> Self {
        guard self == .automatic else { return self }
        let pool = Self.automaticPool
        guard !pool.isEmpty else { return .triColorSplit }
        let hash = Self.fnv1a64(seed.isEmpty ? "primuse.vinyl" : seed)
        let index = Int(hash % UInt64(pool.count))
        return pool[index]
    }

    /// 从同一个种子派生 `[0, 1)` 的稳定角度偏移，让不同专辑的拼色接缝或泼墨分布各有姿态。
    public static func phaseUnit(seed: String) -> Double {
        let hash = fnv1a64("phase|" + seed)
        return Double(hash % 10_000) / 10_000.0
    }

    /// 是否包含随时间或频谱持续演化的盘面层（旋转本身之外的盘内动态）。
    public var hasInternalMotion: Bool {
        switch self {
        case .liquidCore, .pictureDisc, .tidalWave, .solarEclipse, .celadonInk, .vermilionBrush, .midnightNacre:
            true
        case .automatic, .triColorSplit, .marbleSwirl, .splatter, .translucentCrystal, .classicBlack, .moonPearl:
            false
        }
    }

    /// 传给 Metal 3D 着色器的具体材质编号（须先经过 `resolved(seed:)` 消解 `.automatic`）。
    public var metalShaderIndex: Int {
        switch self {
        case .classicBlack: 0
        case .triColorSplit, .automatic: 1
        case .marbleSwirl: 2
        case .splatter: 3
        case .translucentCrystal: 4
        case .liquidCore: 5
        case .pictureDisc: 6
        case .moonPearl: 7
        case .tidalWave: 8
        case .solarEclipse: 9
        case .celadonInk: 10
        case .vermilionBrush: 11
        case .midnightNacre: 12
        }
    }

    public var titleKey: String {
        switch self {
        case .automatic: "vinyl_pressing_automatic"
        case .moonPearl: "vinyl_pressing_pearl"
        case .tidalWave: "vinyl_pressing_tide"
        case .solarEclipse: "vinyl_pressing_eclipse"
        case .celadonInk: "vinyl_pressing_celadon"
        case .vermilionBrush: "vinyl_pressing_vermilion"
        case .midnightNacre: "vinyl_pressing_nacre"
        case .triColorSplit: "vinyl_pressing_tri_split"
        case .marbleSwirl: "vinyl_pressing_marble"
        case .splatter: "vinyl_pressing_splatter"
        case .translucentCrystal: "vinyl_pressing_crystal"
        case .liquidCore: "vinyl_pressing_liquid"
        case .pictureDisc: "vinyl_pressing_picture"
        case .classicBlack: "vinyl_pressing_classic"
        }
    }

    public var symbolName: String {
        switch self {
        case .automatic: "wand.and.stars"
        case .moonPearl: "circle.circle"
        case .tidalWave: "waveform.circle"
        case .solarEclipse: "sun.horizon"
        case .celadonInk: "drop.halffull"
        case .vermilionBrush: "paintbrush.pointed"
        case .midnightNacre: "diamond.inset.filled"
        case .triColorSplit: "circle.lefthalf.filled.righthalf.striped.horizontal"
        case .marbleSwirl: "hurricane"
        case .splatter: "sparkles"
        case .translucentCrystal: "drop.circle"
        case .liquidCore: "water.waves"
        case .pictureDisc: "photo.circle.fill"
        case .classicBlack: "opticaldisc.fill"
        }
    }

    private static func fnv1a64(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }
}
