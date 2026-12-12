import Foundation
import PrimuseKit

/// 各类通知的文字:标题说发生了什么,副标题是哪个源 / 哪项任务,正文说接下来会怎样、能做什么;
/// 记录详情里再分「发生了什么 / 为什么 / 现在怎么办」。都按发出这一刻的语言写好存进记录。
enum NoticeDrafts {
    /// 扫描停在一个错误上(要重新登录、文件夹没了、别的错误)。
    static func scanStopped(
        _ category: NoticeCategory, reason: String, sourceID: String, sourceName: String,
        message: String, scannedCount: Int, isUserInitiated: Bool
    ) -> NoticeDraft {
        let count = Int64(max(0, scannedCount))
        switch category {
        case .scanNeedsSignIn:
            return NoticeDraft(
                category: category, reason: reason, sourceID: sourceID,
                title: String(localized: "notice_scan_signin_title"), subtitle: sourceName,
                body: String(localized: "notice_scan_signin_body"),
                whatHappened: String(format: String(localized: "notice_scan_signin_what"), sourceName, count),
                why: String(localized: "notice_scan_signin_why"),
                whatNext: String(localized: "notice_scan_signin_next"),
                actions: [.signIn(sourceID: sourceID), .openSource(sourceID: sourceID)],
                isUserInitiated: isUserInitiated
            )
        case .scanFolderMissing:
            return NoticeDraft(
                category: category, reason: reason, sourceID: sourceID,
                title: String(localized: "notice_scan_folder_title"), subtitle: sourceName,
                body: String(localized: "notice_scan_folder_body"),
                whatHappened: String(format: String(localized: "notice_scan_folder_what"), sourceName),
                why: String(localized: "notice_scan_folder_why"),
                whatNext: String(localized: "notice_scan_folder_next"),
                actions: [.openSource(sourceID: sourceID)],
                isUserInitiated: isUserInitiated
            )
        default:
            return NoticeDraft(
                category: .scanFailed, reason: reason, sourceID: sourceID,
                title: String(localized: "notice_scan_failed_title"), subtitle: sourceName,
                body: String(format: String(localized: "notice_scan_failed_body"), message),
                whatHappened: String(format: String(localized: "notice_scan_failed_what"), sourceName, count, message),
                why: String(localized: "notice_scan_failed_why"),
                whatNext: String(localized: "notice_scan_failed_next"),
                actions: [.rescan(sourceID: sourceID), .openSource(sourceID: sourceID)],
                isUserInitiated: isUserInitiated
            )
        }
    }

    /// 系统收回了后台时间(或用户在系统任务卡片上点了停止):扫描暂停,要点「继续扫描」。
    static func scanPaused(sourceID: String, sourceName: String, scannedCount: Int) -> NoticeDraft {
        NoticeDraft(
            category: .scanPaused, reason: "systemExpiration", sourceID: sourceID,
            title: String(localized: "notice_scan_paused_title"), subtitle: sourceName,
            body: String(localized: "notice_scan_paused_body"),
            whatHappened: String(
                format: String(localized: "notice_scan_paused_what"), sourceName, Int64(max(0, scannedCount))
            ),
            why: String(localized: "notice_scan_paused_why"),
            whatNext: String(localized: "notice_scan_paused_next"),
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
            whatHappened: String(format: String(localized: "notice_scan_done_what"), sourceName, count),
            why: String(localized: "notice_done_why"),
            whatNext: String(localized: "notice_done_next"),
            actions: [.openSource(sourceID: sourceID)],
            isUserInitiated: isUserInitiated, itemCount: songCount
        )
    }

    /// 整源或整库读标签做完(你开始的那一次)。
    static func tagReadingFinished(processedCount: Int, isUserInitiated: Bool) -> NoticeDraft {
        let body = String(format: String(localized: "backfill_done_body"), processedCount)
        return NoticeDraft(
            category: .tagReadingFinished,
            title: String(localized: "backfill_done_title"), subtitle: String(localized: "notice_subtitle_library"),
            body: body, whatHappened: body,
            why: String(localized: "notice_done_why"), whatNext: String(localized: "notice_done_next"),
            actions: [.openStorageSettings],
            isUserInitiated: isUserInitiated, itemCount: processedCount
        )
    }

    /// 选中的歌重新读标签做完。
    static func tagRereadFinished(completed: Int, failed: Int, skipped: Int, processed: Int) -> NoticeDraft {
        let body = String(
            format: String(localized: "metadata_status_reread_result_format"),
            Int64(completed), Int64(failed), Int64(skipped)
        )
        return NoticeDraft(
            category: .tagRereadFinished,
            title: String(localized: "notice_reread_done_title"), subtitle: String(localized: "notice_subtitle_library"),
            body: body, whatHappened: body,
            why: String(localized: "notice_done_why"), whatNext: String(localized: "notice_done_next"),
            isUserInitiated: true, itemCount: processed
        )
    }

    /// 批量刮削(补缺失 / 整库重新刮削)做完。
    static func scrapeFinished(forceRescrape: Bool, summary: String, songCount: Int) -> NoticeDraft {
        NoticeDraft(
            category: forceRescrape ? .rescrapeFinished : .scrapeMissingFinished,
            title: String(localized: String.LocalizationValue(
                forceRescrape ? "notify_rescrape_done_title" : "notify_scrape_missing_done_title"
            )),
            subtitle: String(localized: "notice_subtitle_library"),
            body: summary, whatHappened: summary,
            why: String(localized: "notice_done_why"), whatNext: String(localized: "notice_done_next"),
            // 批量刮削只由用户的操作开始(或续上一次被打断的)。
            isUserInitiated: true, itemCount: songCount
        )
    }

    static func iCloudStorageFull() -> NoticeDraft {
        let body = String(localized: "notice_icloud_full_body")
        return NoticeDraft(
            category: .iCloudStorageFull,
            title: String(localized: "notice_icloud_full_title"), subtitle: String(localized: "notice_subtitle_icloud"),
            body: body, whatHappened: body,
            why: String(localized: "notice_icloud_full_why"), whatNext: String(localized: "notice_icloud_full_next"),
            actions: [.openCloudSettings],
            isUserInitiated: false
        )
    }
}
