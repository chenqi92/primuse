import Foundation
import PrimuseKit

/// 推荐页(iPhone / iPad 的「推荐」分区、Mac 的推荐页与窗口右侧的推荐面板)在歌曲模型不在内存里时(R2)。
///
/// 这一页只有两处读整库:
/// - 候选:每日推荐的前 `candidatePoolSize` 首(`dailyRecommendations`)。不在内存里时在曲库目录建的特征表上算,
///   与装着时逐首相同、先后相同;AI 重排、理由、「再来一批」、播放 / 随机 / 插播 / 加入队列 / 加入歌单、MV 那一排、
///   封面与艺人名都只用手上这几十首歌(或按 id 取),所以整页与装着时相同。
/// - 刷新键里「曲库变了」那一项:装着时与原来相同(可见歌曲集合的修订号与替换标记),不在内存里时跟着曲库目录的修订号,
///   目录里写进来的改动同样让这一页重算。
/// 「发现新歌」(`AISongDiscoveryView`)要按整库的口味挑、按已有的歌筛,自己占用模型(`.songModelPage`),这一页照常显示。
extension AIRecommendationLibraryView {
    /// 这一页的候选。装着歌曲模型时与原来相同(内存里那条路);不在时从曲库目录算;目录答不了(读不了、路上的写等不到
    /// 确认)时这一页是用户自己打开的,占用模型、装回来再照内存算(与 R1 的显式请求同一个退路);还答不了时 nil,
    /// 页面留着手上的(还没有就一直是加载中),不当成「没有推荐」。
    @MainActor
    static func localRecommendations(in library: MusicLibrary, limit: Int) async -> [MusicDiscoveryResult]? {
        if !library.isReady {
            if let fromCatalog = await MusicDiscoveryEngine.catalogDailyRecommendations(
                in: library, limit: limit, freshness: .current
            ) {
                return fromCatalog
            }
            guard !Task.isCancelled, let hold = await SongModelArrayRead.hold(library) else { return nil }
            defer { hold.end() }
            plog("🧭 recommendations page: the catalog could not answer; answered from the song model under a hold")
            return await loadedRecommendations(in: library, limit: limit)
        }
        return await loadedRecommendations(in: library, limit: limit)
    }

    @MainActor
    private static func loadedRecommendations(in library: MusicLibrary, limit: Int) async -> [MusicDiscoveryResult] {
        let input = MusicDiscoveryEngine.recommendationInput(in: library)
        return await Task.detached(priority: .userInitiated) {
            MusicDiscoveryEngine.dailyRecommendations(
                from: input,
                limit: limit
            )
        }.value
    }

    /// 刷新键里「曲库变了」那一项(见上)。
    @MainActor
    static func libraryRevisionKey(_ library: MusicLibrary) -> String {
        guard library.isReady else { return "catalog-\(MusicDiscoveryEngine.catalogForYouRevision(library))" }
        return "\(library.visibleSongCollectionRevision)#\(library.songReplacementToken.uuidString)"
    }
}
