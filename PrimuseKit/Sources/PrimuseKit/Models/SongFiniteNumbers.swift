import Foundation

/// `Song` 里存的浮点数(时长、ReplayGain、CUE 起止、各个日期、SACD 音轨时长)只收有限值(C3)。
///
/// 一个 NaN 或无穷大进了歌曲就是整库的事:旧库与快照的 `JSONEncoder` 不收非有限的 `Double`,这首歌所在的那批写入整个失败,
/// 之后的写入链拒绝接着写,恢复用的整份重写也写不进;日期是 NaN 时 ISO 8601 照样写出 `-4712-01-01T12:00:00Z`,
/// 读回来却解不出,下次启动旧库整个读不出来。所以在歌曲这一层挡住,不靠每个解析器、每个连接器自觉:
/// 构造、各个设置方法、解码(解码走构造)都经过这里。
enum SongFiniteNumbers {
    /// 不知道的时长记 0:界面上「不知道时长」就是这一档(`duration > 0` 才显示时长,`TimeInterval.sanitized`
    /// 把非有限值也当 0),播放记录、去重、补读判「缺时长」用的也是「有限且大于 0」。
    @inline(__always)
    static func duration(_ value: TimeInterval) -> TimeInterval {
        value.isFinite ? value : 0
    }

    /// 可选的数(ReplayGain、CUE 起止):非有限值就是不知道。
    @inline(__always)
    static func number(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    /// 可选的日期:非有限值就是不知道。
    @inline(__always)
    static func date(_ value: Date?) -> Date? {
        guard let value, value.timeIntervalSinceReferenceDate.isFinite else { return nil }
        return value
    }

    /// 加入日期不可缺:非有限值记成参考日期(2001-01-01),写得出、读得回,排在最早那一头。
    @inline(__always)
    static func dateAdded(_ value: Date) -> Date {
        value.timeIntervalSinceReferenceDate.isFinite ? value : Date(timeIntervalSinceReferenceDate: 0)
    }

    /// SACD 音轨的时长随歌曲一起编码,同样只收有限值。
    static func isoAudioTrack(_ track: ISOAudioTrack?) -> ISOAudioTrack? {
        guard var track, let duration = track.duration, !duration.isFinite else { return track }
        track.duration = nil
        return track
    }
}
