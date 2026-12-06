import Foundation

/// 串烧放的片段记不记进听歌记录。默认不记:片段不算「听过一首歌」,记了会让统计和推荐里挤满串烧碰到的每一首。
/// 打开后每段按实际听的秒数记(收听时长、播放次数、排行都算上);片段到不了「听够一半」这类计入规则,
/// 所以串烧时只看最低秒数。串烧开始时读一次,放到一半改开关从下一次串烧起生效。
public enum MedleyListeningRecordPolicy {
    public static let recordsListeningKey = "primuse.medley.recordsListening"
    public static let recordsListeningByDefault = false

    public static func recordsListening(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: recordsListeningKey) as? Bool ?? recordsListeningByDefault
    }

    /// 串烧片段这一段记不记:只看是否听够最低秒数。
    public static func recordsSlice(listenedSeconds: Double, minimumListenSeconds: Double) -> Bool {
        listenedSeconds.isFinite && listenedSeconds >= minimumListenSeconds
    }
}
