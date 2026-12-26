#if os(iOS)
import Foundation
import PrimuseKit

/// 播放页转轮「探索」面的相似歌曲 LRU 缓存：防止 `NowPlayingView` 生命周期内随切歌无限增长，
/// 并在休眠与内存警告时统一释放。
struct NowPlayingCarouselSimilarCache {
    static let defaultLimit = 24

    let limit: Int
    private var localBySeed: [String: [MusicDiscoveryResult]] = [:]
    private var localOrder: [String] = []
    private var lastFmBySeed: [String: [Song]] = [:]
    private var lastFmOrder: [String] = []

    init(limit: Int = defaultLimit) {
        self.limit = max(1, limit)
    }

    var localCount: Int { localBySeed.count }
    var lastFmCount: Int { lastFmBySeed.count }

    mutating func localResults(for songID: String) -> [MusicDiscoveryResult]? {
        guard let value = localBySeed[songID] else { return nil }
        Self.touch(songID, in: &localOrder)
        return value
    }

    mutating func storeLocalResults(_ results: [MusicDiscoveryResult], for songID: String) {
        localBySeed[songID] = results
        Self.touch(songID, in: &localOrder)
        Self.evictIfNeeded(from: &localBySeed, order: &localOrder, limit: limit)
    }

    mutating func lastFmSongs(for songID: String) -> [Song]? {
        guard let value = lastFmBySeed[songID] else { return nil }
        Self.touch(songID, in: &lastFmOrder)
        return value
    }

    mutating func storeLastFmSongs(_ songs: [Song], for songID: String) {
        lastFmBySeed[songID] = songs
        Self.touch(songID, in: &lastFmOrder)
        Self.evictIfNeeded(from: &lastFmBySeed, order: &lastFmOrder, limit: limit)
    }

    mutating func clear() {
        localBySeed.removeAll(keepingCapacity: false)
        localOrder.removeAll(keepingCapacity: false)
        lastFmBySeed.removeAll(keepingCapacity: false)
        lastFmOrder.removeAll(keepingCapacity: false)
    }

    private static func touch(_ key: String, in order: inout [String]) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        order.append(key)
    }

    private static func evictIfNeeded<Value>(from storage: inout [String: Value], order: inout [String], limit: Int) {
        while order.count > limit {
            let evicted = order.removeFirst()
            storage.removeValue(forKey: evicted)
        }
    }
}

extension NowPlayingCarouselState {
    /// 退后台或视图退场时立刻中止正在进行的拖动/回弹并停掉高刷显示链接，避免离屏后继续空转。
    func haltDisplayMotion() {
        resetGesture()
        guard isDragging || isSettling || offset != 0 || departingPage != nil || hasActiveDisplayLink else { return }
        settle(on: settledPage, animated: false)
    }
}
#endif
