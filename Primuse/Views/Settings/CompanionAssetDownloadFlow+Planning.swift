import Foundation
import PrimuseKit

extension CompanionAssetDownloadFlow {
    /// 先在后台数一遍本机缺哪些封面和歌词。全部可见歌曲、艺人、专辑艺人都一批一批地看(每批至多 `LibraryScale.maxMaterializedRows`,
    /// 看完即放),不是只看前 5,000;计划里只留缺封面、缺歌词的条目。读的途中出错时不当成「已经都在本机了」,什么也不提示。
    func begin(library: MusicLibrary, sourceManager: SourceManager) {
        guard !isPlanning, plan == nil, sourceManager.companionAssetProgress == nil else { return }
        self.sourceManager = sourceManager
        foundNothingToDownload = false
        cancelledPlanning = false
        let playlists = library.playlists
        planningTask = Task {
            guard var pager = CatalogSongPager(library: library, scope: .visible),
                  var artistPager = CatalogArtistPager(library: library, albumArtists: false),
                  var albumArtistPager = CatalogArtistPager(library: library, albumArtists: true) else {
                MusicLibrary.reportWholeCollectionReadFailure("companion asset plan: the catalog cannot answer")
                planningTask = nil
                return
            }
            var builder = SourceManager.CompanionAssetPlanBuilder()
            // 艺人也一批一批看:每位补出封面引用后立刻交给计划,只留缺图的条目,不把全部艺人装进数组。
            for kind in 0..<2 {
                while let batch = kind == 0 ? artistPager.next() : albumArtistPager.next() {
                    var candidates = [Artist]()
                    candidates.reserveCapacity(batch.count)
                    for (index, artist) in batch.enumerated() {
                        if index.isMultiple(of: 64) {
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                        }
                        var candidate = artist
                        candidate.thumbnailPath = SubsonicArtistArtworkRequest.contextualReference(
                            artist: artist, song: library.preferredArtworkSong(forArtistID: artist.id)
                        )
                        candidates.append(candidate)
                    }
                    do { try builder.addArtists(candidates, store: .shared) } catch { planningTask = nil; return }
                }
            }
            guard !artistPager.failed, !albumArtistPager.failed else {
                MusicLibrary.reportWholeCollectionReadFailure("companion asset plan: the artist read failed part-way")
                planningTask = nil
                return
            }
            while let batch = pager.next() {
                guard !Task.isCancelled else { return }
                let scanned = Task.detached(priority: .userInitiated) { [builder, batch] () -> SourceManager.CompanionAssetPlanBuilder? in
                    var next = builder
                    do { try next.add(batch, store: .shared) } catch { return nil }
                    return next
                }
                let result = await withTaskCancellationHandler { await scanned.value } onCancel: { scanned.cancel() }
                guard !Task.isCancelled else { return }
                guard let result else { planningTask = nil; return }
                builder = result
            }
            // 读的途中出错:此前看过的不是全部,不能据此说「都在本机了」。
            guard !pager.failed else {
                MusicLibrary.reportWholeCollectionReadFailure("companion asset plan: the song read failed part-way")
                planningTask = nil
                return
            }
            let scan = Task.detached(priority: .userInitiated) { [builder] in
                try builder.finish(playlists: playlists, store: .shared)
            }
            let plan = await withTaskCancellationHandler {
                try? await scan.value
            } onCancel: {
                scan.cancel()
            }
            guard !Task.isCancelled else { return }
            planningTask = nil
            guard let plan else { return }
            guard !plan.isEmpty else {
                foundNothingToDownload = true
                return
            }
            self.plan = plan
            if let suggestion = ArtworkStoreLimitPolicy.suggestedLimit(
                projectedBytes: plan.projectedCoverBytes,
                currentLimit: ArtworkStoreLimitSetting.currentBytes
            ) {
                suggestedLimit = suggestion
                showsLimitPrompt = true
            } else {
                confirmNetworkThenStart()
            }
        }
    }
}
