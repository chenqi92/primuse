import Foundation

/// 普通播放页的背景（封面取色、流动色彩、声音律动、低音脉动）在省电、发热时怎么动。
///
/// 低电量模式只放慢、不停住，跟全屏效果临时降档（`ImmersiveRenderBudget`）一个道理：以前一开低电量模式
/// 背景就整个停住、又没有任何提示，用户换遍了背景都不动，以为坏了（PM-TRV08R）。放慢按「偏热」那一档走；
/// 发热到「严重」以上照旧停住。系统打开「减弱动态效果」时停住由各层自己判断。
public enum PlayerBackdropPowerPolicy {
    /// 背景按哪一档画：低电量模式至少按「偏热」放慢，更热时以发热为准。
    public static func condition(
        thermal: ArtworkThermalCondition,
        isLowPowerModeEnabled: Bool
    ) -> ArtworkThermalCondition {
        isLowPowerModeEnabled && thermal == .nominal ? .fair : thermal
    }

    /// 这台设备此刻的那一档。
    public static func current(_ info: ProcessInfo = .processInfo) -> ArtworkThermalCondition {
        condition(thermal: ArtworkThermalCondition(info.thermalState),
                  isLowPowerModeEnabled: info.isLowPowerModeEnabled)
    }
}

extension ArtworkThermalCondition {
    public init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .critical
        }
    }
}
