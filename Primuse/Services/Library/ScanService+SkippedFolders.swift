import Foundation
import PrimuseKit

extension ScanService.ScanState {
    /// 扫完了，有要说一句的（流量不够没读的分轨、读不出来跳过的文件夹）就返回挂上提示的状态；没有答 nil。
    @MainActor
    func notingFinishedScan(of scanner: ConnectorScanner, source: MusicSource) async -> Self? {
        let skippedFolders = await scanner.skippedUnreadableDirectoryCount
        let quotaDeferredReads = await scanner.downloadQuotaExhausted
        guard skippedFolders > 0 || quotaDeferredReads else { return nil }
        var state = self
        if quotaDeferredReads {
            plog("📂 \(source.name): scan finished; file reads deferred until the download quota recovers")
            state = state.notingDeferredDownloadQuotaReads(service: source.type.displayName)
        }
        if skippedFolders > 0 {
            plog("📂 \(source.name): scan finished with \(skippedFolders) unreadable folder(s) skipped")
            state = state.notingSkippedUnreadableFolders(skippedFolders)
        }
        return state
    }

    /// 扫完了，但网盘下载流量不足（见 `ScanSourceWideFailurePolicy`）：文件列表照常收录、已有的歌都在，
    /// 要读文件内容才能拆的分轨（CUE、整盘镜像）这次没拆。这要用户去补流量，源卡片上说清楚。
    func notingDeferredDownloadQuotaReads(service: String) -> Self {
        guard reconciliationMessage == nil else { return self }
        var state = self
        state.reconciliationMessage = String(format: String(localized: "scan_download_quota_deferred_reads_format"), service)
        return state
    }

    /// 扫完了，但有几个子文件夹读不出来、跳过了（见 `ScanUnreadableDirectoryPolicy`）：源卡片上说一句。
    /// 卡片上已经挂着别的提示（等确认删除、重读标签的结果）时不盖掉它。
    func notingSkippedUnreadableFolders(_ count: Int) -> Self {
        guard count > 0, reconciliationMessage == nil else { return self }
        var state = self
        state.reconciliationMessage = String(format: String(localized: "scan_skipped_unreadable_folders_format"), count)
        return state
    }
}
