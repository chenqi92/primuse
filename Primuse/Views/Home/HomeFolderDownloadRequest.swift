import Foundation
import PrimuseKit

/// 「下载整个文件夹」的确认框与开始下载要的(U12):模型在内存里时是那一份 `[Song]`(同原来,`FolderOfflineDownloadRequest`);
/// 不在时是从曲库目录挑好的计划(`FolderOfflineDownloadPlan` 的行号),歌在下载那一轮按页取 —— 同一批、同一个先后、
/// 同样的排除,确认框里的「N 首」相同。源的根就是整个源,内存里不再为它摆一份 `[Song]`。
enum HomeFolderDownloadRequest: Identifiable {
    case songs(FolderOfflineDownloadRequest)
    case pages(LibraryFolderNodeID, OfflineSourceCachePages)

    var id: LibraryFolderNodeID {
        switch self {
        case .songs(let request): request.id
        case .pages(let nodeID, _): nodeID
        }
    }

    var ownerID: String { FolderOfflineDownloadRequest.ownerID(for: id) }

    /// 确认框里的「N 首」。
    var count: Int {
        switch self {
        case .songs(let request): request.songs.count
        case .pages(_, let pages): pages.rowids.count
        }
    }

    /// 开始下载:按这个文件夹登记一轮(同一个文件夹已有一轮在跑时不另开)。
    @MainActor
    func start(on sourceManager: SourceManager) {
        switch self {
        case .songs(let request):
            sourceManager.downloadForOffline(songs: request.songs, ownerID: request.ownerID)
        case .pages(_, let pages):
            sourceManager.downloadForOffline(pages: pages, ownerID: ownerID)
        }
    }
}
