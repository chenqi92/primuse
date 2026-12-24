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

    /// 停在要人处理的问题上（重新登录、重选文件夹、别的错误）的源：不自动续扫，免得反复拿旧密码去登录。
    /// 用户自己再点扫描、改了这个源或者重新登录好了才放开。
    private(set) var needsPerson: Set<String> = []
    /// 续扫要用的那几个对象：启动时接好，之后跟着最近一次开扫的走。
    var resumeTargets: ScanResumeTargets?

    nonisolated init() {}

    func scanStarted(_ sourceID: String, targets: ScanResumeTargets) {
        needsPerson.remove(sourceID)
        resumeTargets = targets
    }

    func scanNeedsPerson(_ sourceID: String) { needsPerson.insert(sourceID) }
    func personHandled(_ sourceID: String) -> Bool { needsPerson.remove(sourceID) != nil }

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

struct ScanResumeTargets {
    weak var sourceManager: SourceManager?
    weak var library: MusicLibrary?
    weak var sourceStore: SourcesStore?
    weak var scraperService: MusicScraperService?
}

// MARK: - 停在半路的自动扫描

extension ScanService {
    /// 这次自动扫描该不该先停下。没扫完的按「接着做」算，不按「新开一次」算：进了后台还在放歌、
    /// 系统给了后台时间时扫描本来就留着没取消，翻到下一页却因为「不在前台」自己停了。
    func defersAutomaticScan(of source: MusicSource, context: BaiduSnapshotExecutionContext, isRunning: Bool) -> Bool {
        guard Self.requiresAutomaticServerCatalogResourceGate(source.type), Self.shouldDeferAutomaticServerCatalogWork(
            context: context, resourcesAllowWork: automaticServerCatalogWorkAllowedHandler?(context) ?? true
        ) else { return false }
        guard context == .foregroundResume, isRunning || checkpoints[source.id] != nil,
              let continuation = automaticScanContinuationHandler else { return true }
        return !continuation(userInitiatedScanSourceIDs.contains(source.id), isRunning)
    }

    /// 没人点的时候能不能接着扫：不在失败退避里、不是用户暂停的，也没停在要人处理的问题上。
    /// 所有自动续扫（回前台、后台唤醒、定时再看）都问这一处；用户点「继续扫描」走 `scanSource`，不经过这里。
    func mayResumeUnattended(_ sourceID: String, at now: Date) -> Bool {
        !sceneHistory.needsPerson.contains(sourceID) && (checkpoints[sourceID]?.canAutomaticallyResume(at: now) ?? true)
    }

    /// 存盘用的检查点：带上「没扫完的这一轮是用户点的」。
    var checkpointsForSaving: [String: ScanCheckpoint] {
        #if os(iOS)
        var saved = checkpoints
        for sourceID in checkpoints.keys { saved[sourceID]?.isUserInitiated = userInitiatedScanIntents.contains(sourceID) }
        return saved
        #else
        return checkpoints
        #endif
    }

    /// 启动时把它读回来：扫描途中 App 被系统关掉，重新打开后续扫的还是用户点的那一次，照样能在后台接着扫，
    /// 流量和低电量下也不停，扫完照样通知。
    func restoreUserInitiatedScanIntents() {
        #if os(iOS)
        let restored = checkpoints.filter { $0.value.isUserInitiated && !$0.value.isPausedByUser }.keys
        userInitiatedScanIntents.formUnion(restored)
        userInitiatedScanSourceIDs.formUnion(restored)
        #endif
    }

    /// 源改过或重新登录好了：停下的扫描又可以自己续了，照它原来的退避时间。
    func sourceWasRepaired(_ sourceID: String) {
        if sceneHistory.personHandled(sourceID) { revisitUnfinishedScansWhileActive() }
    }

    func observeCredentialRepairs() {
        NotificationCenter.default.addObserver(
            forName: .primuseSourceCredentialsDidCommit, object: nil, queue: .main
        ) { [weak self] note in
            guard let sourceID = note.userInfo?["sourceID"] as? String else { return }
            MainActor.assumeIsolated { self?.sourceWasRepaired(sourceID) }
        }
    }

    /// 一次扫描停在半路而 App 还开在前台：过一会儿再续，不等下一次切出去再回来。
    /// Mac 的场景切换从来不续扫，停下的由卡片上的「继续扫描」接着做，这里不改它。
    func revisitUnfinishedScansWhileActive() {
        #if os(iOS)
        guard UserNotificationService.isApplicationActive, let targets = sceneHistory.resumeTargets else { return }
        scheduleForegroundRevisit(at: Date(), targets: targets)
        #endif
    }

    /// 回到前台（或刚启动）时把「过一会儿再看」重新排上。还在退避里的扫描不算可续，这时没人会叫
    /// `resumePendingScans`；离开前排好的那次又取消了，瞄一眼控制中心回来它就一直停着。
    func rearmForegroundRevisit() {
        guard let targets = sceneHistory.resumeTargets, let library = targets.library else { return }
        guard library.isUsable, isStartupStateReady else {
            // 曲库还没发布时不能往里扫，断点没读完时也不知道有没有停下的：都好了再排。
            library.onUsable { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.whenStartupStateReady()
                    self?.revisitUnfinishedScansWhileActive()
                }
            }
            return
        }
        scheduleForegroundRevisit(at: Date(), targets: targets)
    }

    /// 离开前台时由 `sceneTransitionPhaseChanged` 取消。
    func scheduleForegroundRevisit(at now: Date, targets: ScanResumeTargets) {
        deferredForegroundResumeTask?.cancel()
        deferredForegroundResumeTask = nil
        guard let sourceStore = targets.sourceStore else { return }
        let waiting = scanStates.compactMap { sourceID, state -> ScanCheckpoint? in
            guard state.canResume, !sceneHistory.needsPerson.contains(sourceID), !hasActiveOrQueuedScan(for: sourceID),
                  let source = sourceStore.source(id: sourceID), source.isEnabled, !source.isDeleted,
                  source.type != .baiduPan, source.type != .appleMusicLibrary else { return nil }
            return checkpoints[sourceID]
        }
        guard let delay = ScanNoticePolicy.foregroundRevisitDelay(
            hasReadyScan: waiting.contains { $0.canAutomaticallyResume(at: now) },
            nextBackoffDate: ScanCheckpoint.earliestAutomaticResumeDate(in: waiting, after: now), now: now
        ) else { return }
        deferredForegroundResumeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled, let sourceManager = targets.sourceManager,
                  let library = targets.library, let sourceStore = targets.sourceStore else { return }
            self.deferredForegroundResumeTask = nil
            self.resumePendingScans(
                context: .foregroundResume, sourceManager: sourceManager, library: library,
                sourceStore: sourceStore, scraperService: targets.scraperService
            )
        }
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
        if kind != .interrupted { sceneHistory.scanNeedsPerson(source.id) }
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
