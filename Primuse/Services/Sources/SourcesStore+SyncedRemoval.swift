import Foundation
import PrimuseKit

extension SourcesStore {
    /// 在这台设备上删掉这个源,同一个 iCloud 账号的其他设备会不会跟着删。删除和修改走同一条同步:类型能同步、
    /// 这台设备没有单独关掉它的同步、iCloud 总开关和「音乐源」那一项都开着时,墓碑会传出去。
    func removalReachesOtherDevices(_ source: MusicSource, defaults: UserDefaults = .standard) -> Bool {
        !source.isDeleted && isCloudSyncEligible(source) && CloudSyncChannel.isEnabled(.sources, defaults: defaults)
    }

    /// 别的设备把 `removed` 删掉了,这台设备要不要说一声。本来就没有它的歌,或者同一个地址、账号和目录在这里还有
    /// 另一份开着的,删掉看不出差别,不说;拿不准就说。
    func shouldExplainRemovalElsewhere(_ removed: MusicSource) -> Bool {
        guard removed.type != .appleMusic, removed.isEnabled, removed.songCount > 0 else { return false }
        return !sources.contains { other in
            guard other.id != removed.id, other.isEnabled, other.type == removed.type else { return false }
            // 同一个网盘账号加了两份,别的设备会自动合并成一份:不是用户删的。
            if let account = removed.cloudAccountID, account == other.cloudAccountID { return true }
            return other.songCount > 0
                && other.host != nil && other.host?.lowercased() == removed.host?.lowercased() && other.port == removed.port
                && other.username == removed.username && other.cloudAccountID == removed.cloudAccountID
                && other.basePath == removed.basePath && other.shareName == removed.shareName
                && other.extraConfig == removed.extraConfig
        }
    }

    /// 会同步、又不是在这台设备上新加的源,这里没有扫描过:看着是空的,别的设备可能正用着它。
    func isScannedOnlyElsewhere(_ source: MusicSource) -> Bool {
        source.lastScannedAt == nil && !sourceIDsCreatedOnThisDevice.contains(source.id) && removalReachesOtherDevices(source)
    }

    /// 音源卡片上「还没扫描过」那一句。
    func neverScannedText(_ source: MusicSource) -> String {
        isScannedOnlyElsewhere(source)
            ? String(localized: "source_card_status_never_scanned_here") : String(localized: "source_card_status_never_scanned")
    }
}
