import Foundation
import PrimuseKit

/// 智能歌单详情页「取任务」的身份:匹配输入变了或用户点了重试都要重新取。
struct SmartPlaylistMatchTaskID: Equatable {
    let token: SmartPlaylistEngine.MatchToken?
    let attempt: Int
}

/// 详情页的匹配结果与随它而定的封面墙判断, 按引擎的输入版本记一份。
/// 算不出来(曲库读失败)时留着上一份好结果,只记下「失败」:没有好结果可显示时页面给重试,不说「没有匹配的歌」。
final class SmartPlaylistMatchedCache {
    private var token: SmartPlaylistEngine.MatchToken?
    // crash-pattern: allow library-array-property 详情页正显示的这一张智能歌单命中的歌,离开页面即放;命中得多时在主线程外分段读(everyVisibleSongOffTheMain)
    private(set) var songs: [Song] = []
    /// 存过一份(目录上的结果到了)。
    private(set) var hasLoaded = false
    /// 最近一次取读失败了(之后取成功会清掉)。
    private(set) var failed = false
    private var coverWall: Bool?

    /// 读失败而且从来没有过好结果:页面该给「重试」。
    var showsFailure: Bool { failed && !hasLoaded }

    func songs(for token: SmartPlaylistEngine.MatchToken, make: () -> [Song]) -> [Song] {
        if token != self.token { store(make(), for: token) }
        return songs
    }

    func holds(_ token: SmartPlaylistEngine.MatchToken) -> Bool { token == self.token }

    func store(_ songs: [Song], for token: SmartPlaylistEngine.MatchToken) {
        self.songs = songs
        self.token = token
        hasLoaded = true
        failed = false
        coverWall = nil
    }

    /// 这一次没算出来:上一份好结果(若有)原样留着,不记成空。
    func storeFailure() { failed = true }

    func clearFailure() { failed = false }

    /// 判断的是上面记着的这份结果, 随它一起失效。
    func coverWallAvailable(_ check: () -> Bool) -> Bool {
        if let coverWall { return coverWall }
        let available = check()
        coverWall = available
        return available
    }
}
