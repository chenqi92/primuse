import Foundation
import PrimuseKit

/// 场景进出前台的时刻(只有 iOS 会被挂起,只在 iOS 上记;每个 `ScanService` 一份)。扫描停在中断类错误上时用它判断
/// 是不是挂起造成的(见 `ScanNoticePolicy`)。
@MainActor
final class ScanSceneHistory {
    private var isInBackground = false
    private var returnedToForegroundAt: Date?
    /// 这次回到前台以后已经补续过一次的源:同一个错误接连出现时,宽限期里只补一次,不一直重试。
    private var resumedSinceReturning: Set<String> = []

    nonisolated init() {}

    func note(_ phase: ScenePhaseKind) {
        switch phase {
        case .background:
            isInBackground = true
        case .active:
            if isInBackground {
                returnedToForegroundAt = Date()
                resumedSinceReturning = []
            }
            isInBackground = false
        case .inactive:
            break
        }
    }

    var secondsSinceReturningToForeground: TimeInterval? {
        returnedToForegroundAt.map { Date().timeIntervalSince($0) }
    }

    /// 这次回到前台以后第一次为这个源补续时答 true。
    func claimResume(for sourceID: String) -> Bool {
        resumedSinceReturning.insert(sourceID).inserted
    }
}

// MARK: - 扫描停下与完成时的通知

extension ScanService {
    /// 扫描停在一个错误上。中断类(断网、超时、限流、可续的提交失败)发生在后台或刚回前台时按中断收尾:保留检查点、
    /// 不进失败退避、不标红、不发通知,只写日志。其余记成失败;要重新登录、文件夹没了、别的错误交给通知中心
    /// (要不要响见 `NoticeDeliveryPolicy`),中断类只写日志。
    ///
    /// 在后台停下的,回到前台时由 `resumePendingScans` 续上;回到前台以后才冒出来的(挂起前在途的请求这时才失败),
    /// 那一次续扫已经过去了,这里过几秒自己补续一次。Mac 不会被挂起,不在前台时也照常在跑,断线超时就是这一轮没做成。
    func finishScanWithFailure(
        source: MusicSource, error: Error, message: String, scannedCount: Int? = nil,
        sourceManager: SourceManager, library: MusicLibrary, sourceStore: SourcesStore, scraperService: MusicScraperService?
    ) {
        let kind = Self.scanStopKind(of: error)
        let sourceDigest = LogRedactionPolicy.digest(source.id)
        // 记失败会把进度改成这一轮报上来的数(分页走查报 0),通知里写的是停下前扫到哪儿,先取出来。
        let reachedCount = scanStates[source.id]?.scannedCount ?? scannedCount ?? 0
        #if os(iOS)
        let isActive = UserNotificationService.isApplicationActive
        let secondsSinceReturning = sceneHistory.secondsSinceReturningToForeground
        #else
        let isActive = true
        let secondsSinceReturning: TimeInterval? = nil
        #endif
        if ScanNoticePolicy.treatsAsInterruption(
            kind: kind, isApplicationActive: isActive, secondsSinceReturningToForeground: secondsSinceReturning
        ) {
            let resumesSoon = isActive && sceneHistory.claimResume(for: source.id)
            plog("⏸ Scan \(sourceDigest) interrupted reason=\(Self.interruptionReason(of: error)) resume=\(isActive ? (resumesSoon ? "soon" : "next") : "foreground"): \(error.localizedDescription)")
            recordScanInterruption(sourceID: source.id, scannedCount: scannedCount)
            guard resumesSoon else { return }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(ScanNoticePolicy.resumeAfterInterruptionDelay))
                guard let self, UserNotificationService.isApplicationActive else { return }
                self.resumePendingScans(
                    context: .foregroundResume, sourceManager: sourceManager, library: library,
                    sourceStore: sourceStore, scraperService: scraperService
                )
            }
            return
        }
        recordScanFailure(sourceID: source.id, message: message, error: error, scannedCount: scannedCount)
        guard let category = ScanNoticePolicy.noticeCategory(for: kind) else {
            plog("🔔 Notice skipped cat=scanFailed reason=interrupted(\(Self.interruptionReason(of: error))) src=\(sourceDigest)")
            return
        }
        NoticeCenter.shared.post(NoticeDrafts.scanStopped(
            category, reason: kind.rawValue, sourceID: source.id, sourceName: source.name, message: message,
            scannedCount: reachedCount, isUserInitiated: userInitiatedScanSourceIDs.contains(source.id)
        ))
    }

    /// 系统收回了后台时间(或用户在系统任务卡片上点了停止):扫描停在检查点上,要点「继续扫描」。安静地记一条。
    func noteScanPausedBySystem(source: MusicSource) {
        plog("⏸ Scan \(LogRedactionPolicy.digest(source.id)) interrupted reason=systemExpiration resume=tap")
        NoticeCenter.shared.post(NoticeDrafts.scanPaused(
            sourceID: source.id, sourceName: source.name, scannedCount: scanStates[source.id]?.scannedCount ?? 0
        ))
    }

    /// 一次扫描提交完成:用户自己开始的、打开了「长任务完成时通知我」的,告诉他扫完了(≥5 首,见 `NoticeDeliveryPolicy`)。
    func noteScanCompleted(sourceID: String, sourceStore: SourcesStore) {
        guard let source = sourceStore.source(id: sourceID) else { return }
        NoticeCenter.shared.post(NoticeDrafts.scanCompleted(
            sourceID: sourceID, sourceName: source.name, songCount: source.songCount,
            isUserInitiated: userInitiatedScanSourceIDs.contains(sourceID)
        ))
    }

    nonisolated static func scanStopKind(of error: Error) -> ScanStopKind {
        let isTransient = SourceManager.isTransientScanFailure(error) || isResumableCommitFailure(error)
        return ScanNoticePolicy.kind(of: ScanNoticePolicy.Failure(
            // 钥匙串在首次解锁前读不到也被归进登录类,但解锁后自己会好,不用重新登录。
            requiresSignIn: !isTransient && AutomaticOfflineFailureClassifier.classify(error) == .authentication,
            isMissingFolder: ConnectorScanner.isMissingPathError(error),
            isTransient: isTransient
        ))
    }

    /// 分页收尾分批提交停下来的那几种(`PagedBatchedCommitFailure`):断点与暂存都留着,下一轮从收尾那一步接着做。
    nonisolated static func isResumableCommitFailure(_ error: Error) -> Bool {
        guard let sourceError = error as? SourceError, case .connectionFailed(let message) = sourceError else { return false }
        return message.hasPrefix("Unable to persist the music library")
    }

    /// 日志里中断的原因。
    nonisolated static func interruptionReason(of error: Error) -> String {
        if isResumableCommitFailure(error) { return "commit" }
        if let failure = error as? HTTPResponseFailure,
           failure.isRateLimited || failure.retryAfter != nil || failure.statusCode == 429 {
            return "rateLimited"
        }
        if let sourceError = error as? SourceError, case .timeout = sourceError { return "timeout" }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == URLError.timedOut.rawValue { return "timeout" }
        return SourceNetworkFailurePolicy.isNetworkFailure(error) ? "network" : "other"
    }
}
