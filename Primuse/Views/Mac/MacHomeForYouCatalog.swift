import Foundation
import PrimuseKit

// 不按平台包起来:iOS 的测试目标也编这个文件,在那里与装着模型时 Mac 首页的推荐比对。

/// Mac 首页「为你推荐」在歌曲模型不在内存里时(R2):与 iPhone 首页同一个 `catalogDailyRecommendations`,在曲库目录
/// 建的特征表上算,与装着模型时 Mac 首页按 `recommendationSnapshot(in:)` 算的(`MacHomeView.refreshDerived`)逐首相同、
/// 先后相同。目录答不了时留着先摆的那一组,不发布、不记(「答不了」不是「没有」)。
enum MacHomeForYouCatalog {
    /// 目录作答之前先摆的那一组:这次进程里上一份按 id 换成此刻可见的歌;一份都没有(这次启动没装模型)时取存着的
    /// 上一次那组(UB)。
    @MainActor
    static func provisional(current: [MusicDiscoveryResult], in library: MusicLibrary) -> [MusicDiscoveryResult] {
        guard !current.isEmpty else { return MacHomeRecommendationMemory.restore(in: library) }
        return current.compactMap { result in
            library.unobservedVisibleSong(id: result.song.id).map {
                MusicDiscoveryResult(song: $0, score: result.score, reasons: result.reasons)
            }
        }
    }

    /// 从曲库目录算今天的推荐;答得了就记下(与装着模型时那条路记的同一份)并返回,答不了 nil。
    @MainActor
    static func fromCatalog(
        in library: MusicLibrary, history: PlayHistoryStore = .shared, now: Date = Date(),
        defaults: UserDefaults = .standard
    ) async -> [MusicDiscoveryResult]? {
        guard let results = await MusicDiscoveryEngine.catalogDailyRecommendations(
            in: library, history: history, limit: 12, now: now
        ), !Task.isCancelled else { return nil }
        MacHomeRecommendationMemory.save(results, defaults: defaults)
        return results
    }
}

#if os(macOS)
extension MacHomeView.Model {
    func provisionalRecommendations(in library: MusicLibrary) -> [MusicDiscoveryResult] {
        MacHomeForYouCatalog.provisional(current: snapshot.recommendationResults, in: library)
    }

    /// 从曲库目录读首页那几块(把整库统计一遍)。切走时这次读停不下来,读完的那份留着:切回来时要的还是
    /// 同一版就接着等、或直接用它,不再统计一遍。
    func catalogSnapshot(
        for signature: MacHomeView.DerivedSignature, reader: LibraryCatalogReader, recentlyPlayedIDs: [String]
    ) async throws -> MacHomeDashboardSnapshot {
        let task: Task<MacHomeDashboardSnapshot, any Error>
        if let reading, reading.signature == signature {
            task = reading.task
        } else {
            let includingExternalSongs = signature.showsExternalAlbums
            task = Task {
                try await MacHomeDashboardSnapshot.fromCatalog(
                    reader: reader, recentlyPlayedIDs: recentlyPlayedIDs, includingExternalSongs: includingExternalSongs
                )
            }
            reading = (signature, task)
        }
        let result = await task.result
        var failed = false
        if case .failure = result { failed = true }
        if failed || !Task.isCancelled, reading?.task == task { reading = nil }
        return try result.get()
    }

    /// 答得了就换上今天的推荐。
    func refreshRecommendationsFromCatalog(in library: MusicLibrary) async {
        guard let results = await MacHomeForYouCatalog.fromCatalog(in: library) else { return }
        snapshot.recommendationResults = results
    }
}
#endif
