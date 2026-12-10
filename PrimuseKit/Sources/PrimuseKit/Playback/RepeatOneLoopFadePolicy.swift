import Foundation

/// 单曲循环每一遍首尾的淡出淡入(#579)。
///
/// 单曲循环不拿这首和自己交叉混合(一份文件同时开两路解码、两路都记成这一首),而是在「音效处理」里开着
/// 淡入淡出时,在这一遍结尾淡出、下一遍开头淡入,两段各占设置里转场时长的一半。没开淡入淡出的照旧
/// 首尾直接接上;高保真直通没有混音器,不做;环境音要一直不断,不做;有声内容、串烧、只放一段的歌不做。
public enum RepeatOneLoopFadePolicy {
    /// 一段淡变至少这么长,再短就听不出是淡入淡出。
    public static let minimumSide: TimeInterval = 0.3
    /// 一段淡变最多占这首的这么多,短歌不至于一半都在淡。
    public static let maximumShareOfSong = 0.2
    /// 离淡出开始还有这么久就开始逐帧跟着调音量。
    public static let rampLead: TimeInterval = 0.6

    public static func applies(
        isEffectsOutput: Bool,
        crossfadeEnabled: Bool,
        repeatsOne: Bool,
        isMusic: Bool,
        usesLocalTransport: Bool,
        playsWholeSong: Bool
    ) -> Bool {
        isEffectsOutput && crossfadeEnabled && repeatsOne && isMusic && usesLocalTransport && playsWholeSong
    }

    /// 每一段淡变多长;这首太短或时长不明时为 nil(不淡)。
    public static func sideDuration(crossfadeDuration: TimeInterval, songDuration: TimeInterval) -> TimeInterval? {
        guard crossfadeDuration.isFinite, crossfadeDuration > 0,
              songDuration.isFinite, songDuration > 0 else { return nil }
        let side = min(crossfadeDuration / 2, songDuration * maximumShareOfSong)
        return side >= minimumSide ? side : nil
    }

    /// 这一刻的音量倍数(0...1):开头 `side` 秒淡入,结尾 `side` 秒淡出,中间是 1。
    public static func gain(position: TimeInterval, songDuration: TimeInterval, side: TimeInterval) -> Float {
        guard position.isFinite, songDuration.isFinite, songDuration > 0, side.isFinite, side > 0 else { return 1 }
        let fromStart = max(0, position)
        let toEnd = songDuration - position
        let fadeIn = fromStart < side ? curve(fromStart / side) : 1
        let fadeOut = toEnd < side ? curve(max(0, toEnd) / side) : 1
        return Float(min(fadeIn, fadeOut))
    }

    /// 这一刻要不要逐帧跟着调音量:在开头那段淡入里,或者离结尾不到 `side + rampLead`。
    public static func needsRamp(position: TimeInterval, songDuration: TimeInterval, side: TimeInterval) -> Bool {
        guard position.isFinite, songDuration.isFinite, songDuration > 0, side.isFinite, side > 0 else { return false }
        return position < side || songDuration - position < side + rampLead
    }

    /// 等功率的四分之一正弦:起头变得快些,听起来比直线均匀。
    private static func curve(_ fraction: Double) -> Double {
        sin(min(max(fraction, 0), 1) * .pi / 2)
    }
}
