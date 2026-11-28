import Foundation
import PrimuseKit

extension SourceManager {
    /// 同 `downloadForOffline(songs:ownerID:)`(按发起的页面登记一轮、同一页已有一轮在跑时不另开、系统后台任务、
    /// 「还剩几首」、收尾),歌按页从曲库目录取(`downloadForOfflineBatch(pages:)`,U12):「下载整个文件夹」在歌曲模型
    /// 不在内存里时用,内存里至多一页。要下的是计划里挑好的歌(`FolderOfflineDownloadPlan`,都在这个文件夹的源里),
    /// 与模型在内存里时那一份 `[Song]` 同一批、同一个先后,`offlineBatchCandidates` 也一样(计划已经只要能放的)。
    func downloadForOffline(pages: OfflineSourceCachePages, ownerID: String) {
        let key = ownerID
        guard offlineBatchRuns.value(forKey: key) == nil else { return }
        let totalCount = pages.rowids.count
        let backgroundRun = OfflineBatchBackgroundRun(
            title: String(localized: "offline_batch_task_title"),
            totalCount: totalCount
        )
        let runID = UUID()
        let batch = Task { [weak self] in
            guard let self else {
                backgroundRun.end(success: false)
                return
            }
            let result = await self.downloadForOfflineBatch(pages: pages, onSongFinished: { [weak self] _, _ in
                backgroundRun.recordSongFinished()
                self?.recordOfflineBatchSongFinished(key: key, runID: runID)
            })
            backgroundRun.end(success: result.succeeded)
            self.finishOfflineBatchRun(key: key, runID: runID)
        }
        offlineBatchRuns.register(key: key, value: batch, id: runID)
        offlineBatchRemainingCounts[key] = totalCount
        publishOfflineBatchState()
        backgroundRun.begin { batch.cancel() }
    }
}
