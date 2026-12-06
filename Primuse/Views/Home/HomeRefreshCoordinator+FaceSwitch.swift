import Foundation

extension HomeRefreshCoordinator {
    /// 首页顶部换了一面（全部、音乐、电台……）时调用：只停掉还在等的去抖与歌单刷新。
    ///
    /// 已经在后台跑的顶部封面、最近添加与为你推荐的整库重算让它跑完：它们写回前各自核对签名
    /// （`homeSnapshotSignature == signature`），跑完记下签名，之后切回音乐那一面时 `needsRefresh(for:)` 为假、
    /// `pendingSignature` 也对得上，不再从头重算。以前切走就整套取消，大曲库上一轮要算二十来秒，来回切时永远算不完，
    /// 每次切回来都重开一轮。首页看不见、播放页盖住、退到后台时仍走 `cancelAll()`。
    func cancelPendingRefreshes() {
        debounceTask?.cancel()
        debounceTask = nil
        playlistRefreshTask?.cancel()
        playlistRefreshTask = nil
    }
}
