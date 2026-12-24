import Foundation

/// 音乐源「全部下载」这个入口此刻的样子。卡片、详情页、Mac 来源页和长按菜单共用一份判断。
public enum SourceOfflineDownloadEntry: Equatable, Sendable {
    case hidden
    case available
    /// 这个源正处于主动离线模式:照样能点,点了说明原因并给出恢复联网。
    case offlineMode
    /// 正在估算要下多少。整源逐首对照本机文件,大曲库上要一会儿,点一下就取消。
    case preparing
    /// `canStop`:这一轮已经登记好,停得下来。刚确认、还没登记上的那一下是 false。
    case downloading(canStop: Bool)
    /// 另一个源的整源下载还没结束。带上是哪个源,点了问要不要先停下它。
    case blockedByAnotherSource(sourceID: String)

    public var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }
}

public enum SourceOfflineDownloadEntryPolicy {
    /// - Parameters:
    ///   - offersLocalOriginals: 长按菜单给 true:本机源里的 `.strm` 指向网上的音频,那里一直能整源下载。
    ///     看得见的按钮给 false,文件本来就在这台设备上的源不摆一颗下载。
    ///   - preparingSourceID: 正在估算的源。
    ///   - locallyTrackedBatchSourceID: 刚确认、可能还没登记上的那一轮。
    ///   - activeBatchSourceIDs: 已登记的整源下载。
    ///   - isDownloadingRootFolder: 从「浏览文件夹」在这个源的根目录上点的「全部下载」,对这个源来说也是整源下载。
    public static func resolve(
        source: MusicSource,
        hasPlayableSongs: Bool,
        cloudBackedLocalSourceIDs: Set<String> = [],
        offersLocalOriginals: Bool = false,
        isManuallyOffline: Bool,
        preparingSourceID: String?,
        locallyTrackedBatchSourceID: String?,
        activeBatchSourceIDs: Set<String>,
        isDownloadingRootFolder: Bool
    ) -> SourceOfflineDownloadEntry {
        let activity = SourceCachePresentationPolicy.resolve(
            sourceID: source.id,
            preparingSourceID: preparingSourceID,
            locallyTrackedBatchSourceID: locallyTrackedBatchSourceID,
            activeBatchSourceIDs: activeBatchSourceIDs
        )
        // 在跑的排在最前:中途开了离线模式、停用了源,也得停得下来。
        if activity.isCachingCurrentSource || isDownloadingRootFolder {
            return .downloading(canStop: isDownloadingRootFolder || activeBatchSourceIDs.contains(source.id))
        }
        if activity.isPreparingCurrentSource { return .preparing }

        let allowsDownload = OfflineDownloadActionPolicy.allowsFolderDownload(
            for: source,
            cloudBackedLocalSourceIDs: cloudBackedLocalSourceIDs
        ) || (offersLocalOriginals && source.type == .local && source.isEnabled && !source.isDeleted)
        guard hasPlayableSongs, allowsDownload else { return .hidden }
        if isManuallyOffline { return .offlineMode }
        // 别的源只是在估算时不算占着:点这个源就换成估算它。
        let runningElsewhere = [locallyTrackedBatchSourceID].compactMap { $0 } + activeBatchSourceIDs.sorted()
        if let blocker = runningElsewhere.first(where: { $0 != source.id }) {
            return .blockedByAnotherSource(sourceID: blocker)
        }
        return .available
    }
}
