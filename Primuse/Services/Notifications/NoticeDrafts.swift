import Foundation
import PrimuseKit

/// 各类通知的文字：标题点明状态，副标题标出音乐源或任务，正文用一句面向用户的短话说明情况。
enum NoticeDrafts {
    /// 扫描停在需要处理的问题或错误上。
    static func scanStopped(
        _ category: NoticeCategory, reason: String, sourceID: String, sourceName: String,
        message: String, scannedCount: Int, isUserInitiated: Bool
    ) -> NoticeDraft {
        let count = Int64(max(0, scannedCount))
        switch category {
        case .scanNeedsSignIn:
            let body = count > 0
                ? String(format: String(localized: "notice_scan_signin_what"), sourceName, count)
                : String(localized: "notice_scan_signin_body")
            return NoticeDraft(
                category: category, reason: reason, sourceID: sourceID,
                title: String(localized: "notice_scan_signin_title"), subtitle: sourceName,
                body: body,
                actions: [.signIn(sourceID: sourceID), .openSource(sourceID: sourceID)],
                isUserInitiated: isUserInitiated
            )
        case .scanFolderMissing:
            return NoticeDraft(
                category: category, reason: reason, sourceID: sourceID,
                title: String(localized: "notice_scan_folder_title"), subtitle: sourceName,
                body: String(localized: "notice_scan_folder_body"),
                actions: [.openSource(sourceID: sourceID)],
                isUserInitiated: isUserInitiated
            )
        default:
            let body = count > 0
                ? String(format: String(localized: "notice_scan_failed_what"), sourceName, count, message)
                : String(format: String(localized: "notice_scan_failed_body"), message)
            return NoticeDraft(
                category: .scanFailed, reason: reason, sourceID: sourceID,
                title: String(localized: "notice_scan_failed_title"), subtitle: sourceName,
                body: body,
                actions: [.rescan(sourceID: sourceID), .openSource(sourceID: sourceID)],
                isUserInitiated: isUserInitiated
            )
        }
    }

    /// 后台时间结束（或在系统任务卡片上点了停止）、停在网络上试了几次都没接上：扫描暂停，可在卡片上直接点「继续扫描」。
    /// - Parameter explanation: 为什么停；不给就按后台时间结束写。
    static func scanPaused(
        sourceID: String, sourceName: String, scannedCount: Int, reason: String = "systemExpiration", explanation: String? = nil
    ) -> NoticeDraft {
        let count = Int64(max(0, scannedCount))
        let body = explanation ?? (count > 0
            ? String(format: String(localized: "notice_scan_paused_what"), sourceName, count)
            : String(localized: "notice_scan_paused_body"))
        return NoticeDraft(
            category: .scanPaused, reason: reason, sourceID: sourceID,
            title: String(localized: "notice_scan_paused_title"), subtitle: sourceName,
            body: body,
            actions: [.resumeScan(sourceID: sourceID)],
            isUserInitiated: false
        )
    }

    static func scanCompleted(sourceID: String, sourceName: String, songCount: Int, isUserInitiated: Bool) -> NoticeDraft {
        let count = Int64(max(0, songCount))
        return NoticeDraft(
            category: .scanCompleted, sourceID: sourceID,
            title: String(localized: "notice_scan_done_title"), subtitle: sourceName,
            body: String(format: String(localized: "notice_scan_done_body"), count),
            actions: [.openSource(sourceID: sourceID)],
            isUserInitiated: isUserInitiated, itemCount: songCount
        )
    }

    /// 整源或整库读取标签完成。
    static func tagReadingFinished(processedCount: Int, isUserInitiated: Bool) -> NoticeDraft {
        NoticeDraft(
            category: .tagReadingFinished,
            title: String(localized: "backfill_done_title"), subtitle: String(localized: "notice_subtitle_library"),
            body: String(format: String(localized: "backfill_done_body"), processedCount),
            actions: [.openStorageSettings],
            isUserInitiated: isUserInitiated, itemCount: processedCount
        )
    }

    /// 选中曲目重新读取标签完成。
    static func tagRereadFinished(completed: Int, failed: Int, skipped: Int, processed: Int) -> NoticeDraft {
        let body = String(
            format: String(localized: "metadata_status_reread_result_format"),
            Int64(completed), Int64(failed), Int64(skipped)
        )
        return NoticeDraft(
            category: .tagRereadFinished,
            title: String(localized: "notice_reread_done_title"), subtitle: String(localized: "notice_subtitle_library"),
            body: body,
            isUserInitiated: true, itemCount: processed
        )
    }

    /// 批量刮削（补缺失 / 整库重新刮削）完成。
    static func scrapeFinished(forceRescrape: Bool, summary: String, songCount: Int) -> NoticeDraft {
        NoticeDraft(
            category: forceRescrape ? .rescrapeFinished : .scrapeMissingFinished,
            title: String(localized: String.LocalizationValue(
                forceRescrape ? "notify_rescrape_done_title" : "notify_scrape_missing_done_title"
            )),
            subtitle: String(localized: "notice_subtitle_library"),
            body: summary,
            isUserInitiated: true, itemCount: songCount
        )
    }

    /// 别的设备删掉了这台设备正在用的音乐源。
    static func sourceRemovedElsewhere(sourceID: String, sourceName: String, songCount: Int) -> NoticeDraft {
        NoticeDraft(
            category: .sourceRemovedElsewhere, sourceID: sourceID,
            title: String(localized: "notice_source_removed_title"), subtitle: sourceName,
            body: String(format: String(localized: "notice_source_removed_body"), Int64(max(0, songCount))),
            actions: [.restoreSource(sourceID: sourceID)],
            isUserInitiated: false
        )
    }

    static func iCloudStorageFull() -> NoticeDraft {
        NoticeDraft(
            category: .iCloudStorageFull,
            title: String(localized: "notice_icloud_full_title"), subtitle: String(localized: "notice_subtitle_icloud"),
            body: String(localized: "notice_icloud_full_body"),
            actions: [.openCloudSettings],
            isUserInitiated: false
        )
    }
}
