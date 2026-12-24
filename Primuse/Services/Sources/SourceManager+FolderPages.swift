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

/// 一个源的整源下载有两个入口:音乐源上的「全部下载」登记在 `activeOfflineSourceCacheSourceIDs`,「浏览文件夹」里在根目录上点的
/// 登记成那个文件夹的一轮。对用户是同一件事:有一个在跑就算在下载,停的时候两个都停。
extension SourceManager {
    /// 从「浏览文件夹」下载整个源的那一轮记在谁名下。
    static func rootFolderBatchOwnerID(sourceID: String) -> String {
        FolderOfflineDownloadRequest.ownerID(for: LibraryFolderNodeID(
            sourceID: sourceID, kind: .source, normalizedRelativePath: ""
        ))
    }

    func isDownloadingRootFolder(sourceID: String) -> Bool {
        activeOfflineBatchOwnerIDs.contains(Self.rootFolderBatchOwnerID(sourceID: sourceID))
    }

    func isDownloadingWholeSource(_ sourceID: String) -> Bool {
        activeOfflineSourceCacheSourceIDs.contains(sourceID) || isDownloadingRootFolder(sourceID: sourceID)
    }

    /// 已下好的和下了一半的都留着,再点「下载」从断点接着下。
    func stopWholeSourceDownload(sourceID: String) {
        cancelSourceOfflineCache(sourceID: sourceID)
        cancelOfflineBatch(ownerID: Self.rootFolderBatchOwnerID(sourceID: sourceID))
    }
}
