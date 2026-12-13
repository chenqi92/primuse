import Foundation

// MARK: - 播放页上的「伴唱」键(#595)

extension KaraokeSingAlongAvailability {
    /// 正在放的是歌,但这种播放方式用不了伴唱:开着也只能放原唱。没在放、放的不是歌(`notApplicable`)不算。
    public var keepsOriginalVocal: Bool {
        switch self {
        case .available, .notApplicable:
            false
        case .appleMusic, .casting, .highFidelityOutput, .spatialAudio, .unsupportedPlayback, .unsupportedSystem:
            true
        }
    }
}

extension KaraokeSingAlongPolicy {
    /// 播放页上那颗「伴唱」键点一下做什么。长按一直是「更多」里那个伴唱子菜单。
    public enum ControlTap: Equatable, Sendable {
        /// 直接开或关。
        case toggle
        /// 打开要先下载 AI 模型:先说明伴唱是什么、模型多大,点了下载才打开。
        /// 「更多」里的子菜单在打开之前就写着模型大小,一点就开的按钮也不能悄悄开始下载。
        case confirmModelDownload
        /// 这台设备拿不到模型,或正在放的东西用不了伴唱:说明为什么,开关不动。
        /// 高保真直通能一键切到音效输出;其余的照放原唱,长按的子菜单里仍能开关。
        case explain(KaraokeSingAlongAvailability)
    }

    /// - Parameters:
    ///   - isEnabled: 伴唱此刻开着。
    ///   - model: AI 模型在这台设备上的状态。
    ///   - availability: 伴唱能不能作用在正在放的东西上。没在放、放的不是歌(`notApplicable`)时照常开关:
    ///     伴唱是听歌偏好,开着的话之后放歌就会起作用。
    public static func controlTap(
        isEnabled: Bool,
        model: KaraokeSingAlongModelStatus,
        availability: KaraokeSingAlongAvailability
    ) -> ControlTap {
        guard canEnable(model: model) else { return .explain(.unsupportedSystem) }
        if availability.keepsOriginalVocal { return .explain(availability) }
        if !isEnabled, downloadsModelOnEnable(model) { return .confirmModelDownload }
        return .toggle
    }
}

/// The backing track is the mix minus the aligned vocal. Both faders are
/// independent amplitudes; equal values must leave the original balance intact.
public struct KaraokeSingAlongMix: Equatable, Sendable {
    public let vocal: Double
    public let backing: Double

    public init(vocal: Double, backing: Double) {
        self.vocal = vocal.isFinite ? min(1, max(0, vocal)) : 0
        self.backing = backing.isFinite ? min(1, max(0, backing)) : 1
    }

    public init(preset: KaraokeSingAlongLevel) {
        self.init(vocal: preset.vocalGain, backing: 1)
    }

    public init(stored: [Double]?, legacy: String?) {
        if let stored, stored.count == 2, stored.allSatisfy({ $0.isFinite && (0...1).contains($0) }) {
            self.init(vocal: stored[0], backing: stored[1])
        } else {
            self.init(preset: legacy == nil ? .instrumental : KaraokeSingAlongLevel(stored: legacy))
        }
    }

    public var stored: [Double] { [vocal, backing] }

    public var preset: KaraokeSingAlongLevel? {
        KaraokeSingAlongLevel.allCases.first { self == Self(preset: $0) }
    }

    public static func adjustedGain(from start: Double, drag: Double) -> Double {
        min(100, max(0, (100 * (start + drag / 160)).rounded())) / 100
    }
}
