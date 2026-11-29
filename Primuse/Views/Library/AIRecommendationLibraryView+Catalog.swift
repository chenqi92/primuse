import Foundation
import PrimuseKit

/// 推荐页(iPhone / iPad 的「推荐」分区、Mac 的推荐页与窗口右侧的推荐面板)在歌曲模型不在内存里时(R2 / U13)。
///
/// 这一页只有两处读整库:
/// - 候选:每日推荐的前 `candidatePoolSize` 首(`dailyRecommendations`)。不在内存里时在曲库目录建的特征表上算,
///   与装着时逐首相同、先后相同;AI 重排、理由、「再来一批」、播放 / 随机 / 插播 / 加入队列 / 加入歌单、MV 那一排、
///   封面与艺人名都只用手上这几十首歌(或按 id 取),所以整页与装着时相同。
/// - 刷新键里「曲库变了」那一项:装着时与原来相同(可见歌曲集合的修订号与替换标记),不在内存里时跟着曲库目录的修订号,
///   目录里写进来的改动同样让这一页重算。
/// 子页「发现新歌」(`AISongDiscoveryView`)同样按目录流式读口味与已有歌(`AISongDiscoveryView+Catalog`),整条推荐链路不再长占歌曲模型。
extension AIRecommendationLibraryView {
    /// 这一页的候选。装着歌曲模型时与原来相同(内存里那条路);不在时先等不装模型启动下的目录完成首轮打开,再从曲库目录算;
    /// 目录确实答不了时占用一次模型(`.userAction`)装回来算;还答不了时返回 nil,页面留着手上的(还没有就一直是加载中),不当成「没有推荐」。
    @MainActor
    static func localRecommendations(
        in library: MusicLibrary,
        limit: Int,
        holdTimeout: Duration = SongModelArrayRead.defaultTimeout
    ) async -> [MusicDiscoveryResult]? {
        if !library.isReady {
            await waitForCatalogOpeningIfNeeded(library)
            if library.isReady {
                return await loadedRecommendations(in: library, limit: limit)
            }
            if let fromCatalog = await MusicDiscoveryEngine.catalogDailyRecommendations(
                in: library, limit: limit, freshness: .current
            ) {
                return fromCatalog
            }
            if library.isReady {
                return await loadedRecommendations(in: library, limit: limit)
            }
            guard !Task.isCancelled,
                  let hold = await SongModelArrayRead.hold(library, reason: .userAction, timeout: holdTimeout) else {
                return nil
            }
            defer { hold.end() }
            plog("🧭 recommendations page: the catalog could not answer; answered from the song model under a hold")
            return await loadedRecommendations(in: library, limit: limit)
        }
        return await loadedRecommendations(in: library, limit: limit)
    }

    /// 不装模型的启动刚进页面时目录连接可能还在打开:先有界等 `catalogHost.songLookup()` 就绪,避免过早走 `lookupOutsideTheModel`
    /// 把歌曲模型触发装回。没有目录或目录被冻结时不等。
    @MainActor
    static func waitForCatalogOpeningIfNeeded(_ library: MusicLibrary, timeout: Duration = .seconds(3)) async {
        if library.launchMayPublishWithoutTheSongModel, !library.isUsable {
            _ = await library.whenUsable(timeout: timeout)
        }
        guard !library.isReady, let host = library.catalogHost else { return }
        let deadline = ContinuousClock.now + timeout
        while (!host.revisions.isReadable || host.songLookup() == nil),
              !host.mirror.readsAreFrozen,
              !library.isReady,
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
            if Task.isCancelled { return }
        }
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
