import Foundation

/// 放着歌的时候隔一会儿就要写一次的记账（歌单听到哪了、还没送到服务端的进度……）单独放一份偏好文件。
///
/// 它们不能写进 `UserDefaults.standard`：键名带点号的 `@AppStorage` 只能监听整份 standard，每写一次，界面上所有
/// 这种属性都要重算一遍。App 在后台放着歌时没有人看，也没有按帧合并，等于一直在重画藏着的整棵界面，手机就一直是热的。
public enum PlaybackProgressDefaults {
    public static let suiteName = "com.welape.yuanyin.playback-progress"

    nonisolated(unsafe) public static let store: UserDefaults = UserDefaults(suiteName: suiteName) ?? .standard

    /// 把旧版本写在 `source` 里的这几个键搬过来，返回 `destination`。已经有的不覆盖，搬完旧的那份删掉。
    public static func migrating(
        _ keys: [String], from source: UserDefaults = .standard,
        to destination: UserDefaults = PlaybackProgressDefaults.store
    ) -> UserDefaults {
        guard destination !== source else { return destination }
        for key in keys {
            guard let value = source.object(forKey: key) else { continue }
            if destination.object(forKey: key) == nil { destination.set(value, forKey: key) }
            source.removeObject(forKey: key)
        }
        return destination
    }
}
