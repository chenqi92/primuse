import Foundation

/// 有声内容音量增益:播客、有声书在原来的音量上再放大几 dB,不改音色;音乐、电台、环境音不受影响。
///
/// 不加新的节点:增益落在效果链里已有的压缩器的总增益上(压缩器的参数本来就按 `CompressorTransitionPolicy`
/// 每 10 ms 挪一小步,开关、换档、在音乐与有声内容之间换都不咔哒)。压缩器同时当限幅用:阈值取放得下这么多增益
/// 又不削波的最高一档(压得越少越好),满幅的节目放大后也不会削波。和语音增强同时开时在语音增强那组设定上再加,
/// 合计不超过 `maximumCombinedGainDB`。
public enum SpokenWordGainPolicy {
    /// 可选的档位(dB)。0 是关。
    public static let levels: [Int] = [0, 3, 6, 9, 12]
    public static let defaultGainDB = 0
    public static var maximumGainDB: Int { levels.last ?? 0 }
    /// 和语音增强同时开时,压缩器的总增益最多加到这里。
    public static let maximumCombinedGainDB: Float = 18
    /// 单开增益时压缩器的余量;起音、释放同语音增强(都在 `CompressorTransitionPolicy` 实测的起音范围里)。
    public static let headRoom: Float = 5
    public static let attackTime: Float = SpokenWordVoiceBoostPolicy.attackTime
    public static let releaseTime: Float = SpokenWordVoiceBoostPolicy.releaseTime
    /// 找阈值时最低压到这里。
    static let lowestThreshold: Float = -40

    /// 落到最近的一档(一样近时取小的那档)。别的设备、旧版本写来的越界值也安全。
    public static func sanitized(_ gainDB: Int) -> Int {
        let clamped = min(max(gainDB, levels.first ?? 0), maximumGainDB)
        return levels.min { lhs, rhs in
            let left = abs(lhs - clamped), right = abs(rhs - clamped)
            return left == right ? lhs < rhs : left < right
        } ?? defaultGainDB
    }

    /// 只对播客和有声书生效。
    public static func applies(to space: ListeningSpace?) -> Bool {
        switch space {
        case .podcast, .spokenWord: return true
        case .music, .radio, .ambient, nil: return false
        }
    }

    /// 这一条实际用的增益:节目或书单独设过的用它,没设过的用全局设置;不是有声内容时为 0。
    public static func effectiveGainDB(
        space: ListeningSpace?,
        override: SpokenWordAudioEffectsOverride?,
        globalGainDB: Int
    ) -> Int {
        guard applies(to: space) else { return 0 }
        return sanitized(override?.gainDB ?? globalGainDB)
    }

    /// 单独设的值和全局一样时不另存(之后跟着全局走)。
    public static func storedOverride(for gainDB: Int, global: Int) -> Int? {
        let value = sanitized(gainDB)
        return value == sanitized(global) ? nil : value
    }

    /// 有声内容在放时压缩器要走到的参数;nil = 有声内容不接管压缩器,照用户自己的压缩设置(音乐时也是这样)。
    public static func compressorTarget(gainDB: Int, voiceBoost: Bool) -> CompressorTransitionPolicy.Parameters? {
        let gain = Float(sanitized(gainDB))
        guard gain > 0 else { return voiceBoost ? SpokenWordVoiceBoostPolicy.compressorTarget : nil }
        let headRoom = voiceBoost ? SpokenWordVoiceBoostPolicy.headRoom : self.headRoom
        let total = voiceBoost ? min(SpokenWordVoiceBoostPolicy.requestedGain + gain, maximumCombinedGainDB) : gain
        var threshold = gentlestThreshold(allowing: total, headRoom: headRoom)
        if voiceBoost { threshold = min(threshold, SpokenWordVoiceBoostPolicy.threshold) }
        return CompressorTransitionPolicy.target(enabled: true, threshold: threshold, headRoom: headRoom, gain: total)
    }

    /// 放得下 `gain` 又不会把满幅的节目推过 0 dBFS 的最高阈值(1 dB 一档)。压到最低也放不下时给最低那档,
    /// 总增益由 `CompressorTransitionPolicy.target` 封顶。
    public static func gentlestThreshold(allowing gain: Float, headRoom: Float) -> Float {
        var threshold: Float = 0
        while threshold > lowestThreshold {
            if CompressorTransitionPolicy.maximumGainDB(threshold: threshold, headRoom: headRoom) >= gain { return threshold }
            threshold -= 1
        }
        return lowestThreshold
    }

    /// 实际生效的效果链会不会把增益放出来。
    public enum Availability: Equatable, Sendable {
        case available
        /// 投放到别的设备:声音由那台设备出,本机的效果链不在路上。可以一键改回本机播放。
        case casting
        /// 这一条由系统播放器播(视频播客、多声道音轨),不经过本机的效果链。
        case systemPlayback
    }

    public static func availability(isCasting: Bool, isSystemMediaPlayback: Bool) -> Availability {
        if isCasting { return .casting }
        if isSystemMediaPlayback { return .systemPlayback }
        return .available
    }
}
