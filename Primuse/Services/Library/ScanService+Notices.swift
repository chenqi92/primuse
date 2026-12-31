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

    /// 停在网络上之后隔多久接着扫、试几次（测试换成短的）。
    var continuation = ScanContinuationPolicy.standard
    /// 扫描能不能此刻自己接着跑：iPhone、iPad 要在前台，进了后台会被挂起；Mac 开着就算。测试给固定的答案，下一条也是。
    var appKeepsRunning: @MainActor () -> Bool = {
        #if os(iOS)
        UserNotificationService.isApplicationActive
        #else
        true
        #endif
    }
    /// 现在发得出请求吗：确定没网时答否。
    var networkMayWork: @MainActor () -> Bool = { NetworkMonitor.shared.allowsAutomaticInternetRequests }
    /// 百度网盘开扫之前看的那几样眼下怎么样。
    var snapshotConditions: @MainActor () -> SnapshotScanConditions = { .current }
    /// 这次打开 App 以后停在过一会儿自己会好的错误上、还没接着扫的源。
    private(set) var temporaryStops: [String: ScanTemporaryStop] = [:]
    /// 每个源最近一轮扫描走到哪一步了。
    private var runs: [String: ScanRunNotes] = [:]
    /// 上一轮列出来了、里面的 CUE 没读成的文件夹（见 `ConnectorScanner.foldersAwaitingFiles`），接着扫的那一轮取走。
    /// 只在内存里：没有它也照样扫得完，只是那几个文件夹下面走过的要跟着再列一遍。
    private var foldersAwaitingFiles: [String: Set<String>] = [:]

    nonisolated init() {}

    func scanStarted(_ sourceID: String, targets: ScanResumeTargets) {
        needsPerson.remove(sourceID)
        resumeTargets = targets
        temporaryStops[sourceID] = nil
        runs[sourceID] = ScanRunNotes()
    }

    func run(of sourceID: String) -> ScanRunNotes { runs[sourceID] ?? ScanRunNotes() }

    func noteRequest(_ request: ScanRequestKind, of sourceID: String, atOnce: Int = 1) {
        var run = self.run(of: sourceID)
        run.request = request
        run.requestsAtOnce = max(1, atOnce)
        runs[sourceID] = run
    }

    func notePreparation(of sourceID: String, milliseconds: Int) {
        var run = self.run(of: sourceID)
        run.preparation = Double(milliseconds) / 1_000
        runs[sourceID] = run
    }

    func noteProgress(of sourceID: String) {
        var run = self.run(of: sourceID)
        guard !run.hasProgressed else { return }
        run.hasProgressed = true
        runs[sourceID] = run
    }

    func note(_ stop: ScanTemporaryStop, of sourceID: String) { temporaryStops[sourceID] = stop }

    func keepFoldersAwaitingFiles(_ folders: Set<String>, of sourceID: String) {
        foldersAwaitingFiles[sourceID] = folders.isEmpty ? nil : folders
    }

    func takeFoldersAwaitingFiles(of sourceID: String) -> Set<String> {
        foldersAwaitingFiles.removeValue(forKey: sourceID) ?? []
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

/// 停在过一会儿自己会好的错误上、断点还在的一次扫描。
struct ScanTemporaryStop: Sendable {
    let stoppedAt: Date
    /// 停在网络上（超时、断线）：网络换了就早点再试。被限流、服务器忙、曲库一时写不进去的不算。
    let waitsForNetwork: Bool
    /// 停下时的网络路径（`NetworkMonitor.pathGeneration`），之后变了才算换过网络。
    var networkPath: UInt64
}

/// 一个源这一轮扫描走到哪一步了：停下时写日志、定隔多久接着扫用。只在内存里。
struct ScanRunNotes: Sendable {
    /// 最后一次在问音乐源什么，同时问几样。
    var request = ScanRequestKind.connect
    var requestsAtOnce = 1
    /// 开扫前把这个源在曲库里的歌读一遍花了几秒：接着扫就要再花一次。
    var preparation: TimeInterval = 0
    /// 这一轮读到过新东西（列成了文件夹、存下了一页目录）。
    var hasProgressed = false
}

/// 百度网盘一次要列很多文件夹，开扫之前先看这几样（见 `BaiduSnapshotRefreshPolicy`）。
struct SnapshotScanConditions: Sendable {
    var hasDeterminedNetwork = true
    var isReachable = true
    var isExpensive = false
    var isConstrained = false
    var isLowPower = false
    var isHot = false

    @MainActor static var current: Self {
        let network = NetworkMonitor.shared
        let process = ProcessInfo.processInfo
        #if os(iOS)
        let isLowPower = process.isLowPowerModeEnabled
        #else
        let isLowPower = false
        #endif
        let isHot: Bool = switch process.thermalState {
        case .nominal, .fair: false
        case .serious, .critical: true
        @unknown default: true
        }
        return Self(
            hasDeterminedNetwork: network.hasDeterminedPath, isReachable: network.isReachable,
            isExpensive: network.isExpensive, isConstrained: network.isConstrained,
            isLowPower: isLowPower, isHot: isHot
        )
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

    /// 凭据或配置修好后解除错误限制，保留用户自己点的暂停。
    func sourceWasRepaired(_ sourceID: String) {
        guard sceneHistory.personHandled(sourceID) || checkpoints[sourceID]?.requiresUserAction == true else { return }
        if let checkpoint = checkpoints[sourceID], checkpoint.requiresUserAction {
            checkpoints[sourceID] = checkpoint.clearingAutomaticResumeFailure()
            persistCheckpoints(force: true)
        }
        revisitUnfinishedScansWhileActive()
    }

    /// 自动维护服务器曲库失败后，定时续扫、切换网络和冷启动都遵守同一个最早重试时间。
    /// 手动开始的扫描仍可在本轮短暂断网后接着读下一页。
    private func automaticCatalogRetryInterval(_ sourceID: String) -> TimeInterval? {
        guard !userInitiatedScanSourceIDs.contains(sourceID),
              sceneHistory.resumeTargets?.sourceStore?.source(id: sourceID)?.type.isServerLibrary == true else { return nil }
        let interval = automaticRefreshIntervalHandler?(sourceID) ?? .sixHours
        return max(interval.timeInterval, ServerCatalogAutoRefreshPolicy.checkCooldown)
    }

    func observeCredentialRepairs() {
        NotificationCenter.default.addObserver(
            forName: .primuseSourceCredentialsDidCommit, object: nil, queue: .main
        ) { [weak self] note in
            guard let sourceID = note.userInfo?["sourceID"] as? String else { return }
            MainActor.assumeIsolated { self?.sourceWasRepaired(sourceID) }
        }
    }

    /// 一次扫描停在半路而 App 还开着：过一会儿再续，不等下一次切出去再回来。
    func revisitUnfinishedScansWhileActive() {
        guard sceneHistory.appKeepsRunning(), let targets = sceneHistory.resumeTargets else { return }
        scheduleForegroundRevisit(at: Date(), targets: targets)
    }

    /// 停在半路的这一份会不会定时自己接着扫。连着试了几次都没往前走就不再试。Mac 只接这次打开以后停在网络上的，
    /// 上次退出时留下的照旧等人点「继续扫描」。
    private func continuesByItself(_ source: MusicSource, from checkpoint: ScanCheckpoint) -> Bool {
        guard source.type != .appleMusicLibrary,
              sceneHistory.continuation.keepsTrying(afterStops: checkpoint.automaticResumeFailureCount) else { return false }
        let stoppedJustNow = sceneHistory.temporaryStops[source.id] != nil
        #if os(iOS)
        return source.type != .baiduPan || stoppedJustNow
        #else
        return stoppedJustNow
        #endif
    }

    /// 网络换了（换了 Wi‑Fi、断了又连上）：停在网络上的扫描不用等满，过几秒先试一次。
    func networkPathChanged() {
        guard sceneHistory.appKeepsRunning(), NetworkMonitor.shared.isReachable,
              let targets = sceneHistory.resumeTargets else { return }
        let now = Date()
        guard bringInterruptedScansForward(at: now, networkPath: NetworkMonitor.shared.pathGeneration) else { return }
        scheduleForegroundRevisit(at: now, targets: targets)
    }

    /// 停下以后换过网络的，提前到过几秒就续；已经试够次数的也多给一次。App 不在前台时换的网络，回到前台时补上这一步。
    func bringInterruptedScansForward(at now: Date, networkPath: UInt64) -> Bool {
        let policy = sceneHistory.continuation
        var bringsForward = false
        for (sourceID, stop) in sceneHistory.temporaryStops where stop.waitsForNetwork && stop.networkPath != networkPath {
            guard scanStates[sourceID]?.canResume == true, !hasActiveOrQueuedScan(for: sourceID),
                  automaticCatalogRetryInterval(sourceID) == nil, var checkpoint = checkpoints[sourceID],
                  !checkpoint.isPausedByUser, !checkpoint.requiresUserAction else { continue }
            var seen = stop
            seen.networkPath = networkPath
            sceneHistory.note(seen, of: sourceID)
            let delay = policy.delayAfterNetworkChange(
                sinceStop: now.timeIntervalSince(stop.stoppedAt), preparation: sceneHistory.run(of: sourceID).preparation
            )
            let planned = checkpoint.automaticResumeAfter?.timeIntervalSince(now) ?? 0
            // 马上就轮到的不动。已经到点、因为没网才没去试的，也从这里重新排。
            guard planned > delay || planned <= 0 else { continue }
            checkpoint.automaticResumeFailureCount = min(checkpoint.automaticResumeFailureCount, policy.stopsBeforeGivingUp)
            checkpoint.automaticResumeAfter = now.addingTimeInterval(delay)
            checkpoints[sourceID] = checkpoint
            bringsForward = true
            plog("🌐 Scan \(LogRedactionPolicy.digest(sourceID)) tries again in \(Int(delay.rounded()))s: the network changed")
        }
        return bringsForward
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
        let now = Date()
        if NetworkMonitor.shared.isReachable {
            _ = bringInterruptedScansForward(at: now, networkPath: NetworkMonitor.shared.pathGeneration)
        }
        scheduleForegroundRevisit(at: now, targets: targets)
    }

    /// 离开前台时由 `sceneTransitionPhaseChanged` 取消。
    func scheduleForegroundRevisit(at now: Date, targets: ScanResumeTargets) {
        deferredForegroundResumeTask?.cancel()
        deferredForegroundResumeTask = nil
        guard let sourceStore = targets.sourceStore else { return }
        var waiting: [String: ScanCheckpoint] = [:]
        var readsFilesOnThisDevice = false
        for (sourceID, state) in scanStates where state.canResume {
            guard !sceneHistory.needsPerson.contains(sourceID), !hasActiveOrQueuedScan(for: sourceID),
                  let source = sourceStore.source(id: sourceID), source.isEnabled, !source.isDeleted,
                  let checkpoint = checkpoints[sourceID], continuesByItself(source, from: checkpoint) else { continue }
            waiting[sourceID] = checkpoint
            if source.type == .local { readsFilesOnThisDevice = true }
        }
        guard let delay = ScanNoticePolicy.foregroundRevisitDelay(
            hasReadyScan: waiting.values.contains { $0.canAutomaticallyResume(at: now) },
            nextBackoffDate: ScanCheckpoint.earliestAutomaticResumeDate(in: waiting.values, after: now), now: now
        ) else { return }
        #if os(iOS)
        let onlyThese: Set<String>? = nil
        #else
        let onlyThese: Set<String>? = Set(waiting.keys)
        #endif
        let needsNetwork = !readsFilesOnThisDevice
        deferredForegroundResumeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled, let sourceManager = targets.sourceManager,
                  let library = targets.library, let sourceStore = targets.sourceStore else { return }
            self.deferredForegroundResumeTask = nil
            // 确定没网就不去试：白等一轮，还占掉一次机会。过一会儿再看，网络一回来 `networkPathChanged` 也会叫它。
            if needsNetwork, !self.sceneHistory.networkMayWork() {
                self.scheduleForegroundRevisit(at: Date(), targets: targets)
                return
            }
            self.resumePendingScans(
                of: onlyThese, context: .foregroundResume, sourceManager: sourceManager, library: library,
                sourceStore: sourceStore, scraperService: targets.scraperService
            )
        }
    }

    /// 扫描途中问音乐源一次：记下在问什么（停下时写日志用），网络一时不通隔一会儿再问，次数有限。
    func askingSource<Value: Sendable>(
        _ request: ScanRequestKind, of sourceID: String, _ operation: () async throws -> Value
    ) async throws -> Value {
        sceneHistory.noteRequest(request, of: sourceID)
        return try await ScanRequestRetry.run(
            request, sourceID: sourceID, pauses: sceneHistory.continuation.requestPauses, operation
        )
    }
}

// MARK: - 百度网盘先停一停

extension ScanService {
    /// 接着扫用户自己点的那一次，照他点的时候来：一直扫到底，流量、低电量下也不停，和别的来源一样。
    /// 自动开始的照旧一次只扫一小段，那两种情况下不扫。
    func snapshotContext(
        _ context: BaiduSnapshotExecutionContext, for source: MusicSource
    ) -> BaiduSnapshotExecutionContext {
        guard context == .foregroundResume, source.type == .baiduPan,
              userInitiatedScanSourceIDs.contains(source.id) else { return context }
        return .userInitiatedForeground
    }

    /// 百度网盘眼下该不该先不扫，因为什么；答 nil 是现在就能扫。
    func snapshotDeferral(_ context: BaiduSnapshotExecutionContext) -> BaiduSnapshotRefreshDeferralReason? {
        let now = sceneHistory.snapshotConditions()
        let eligibility = BaiduSnapshotRefreshPolicy.eligibility(
            context: context,
            hasDeterminedNetwork: now.hasDeterminedNetwork,
            isReachable: now.isReachable,
            isExpensive: now.isExpensive,
            isConstrained: now.isConstrained,
            isLowPowerModeEnabled: now.isLowPower,
            hasSeriousThermalPressure: now.isHot
        )
        guard case .deferred(let reason) = eligibility else { return nil }
        return reason
    }

    /// 这一轮先停在断点上；是在等什么的，写明白。
    func pauseSnapshotScan(_ sourceID: String, context: BaiduSnapshotExecutionContext) {
        let reason = snapshotDeferral(context)
        recordScanInterruption(sourceID: sourceID)
        if let reason { noteSnapshotScanWaits(sourceID, for: reason) }
    }

    /// 用户自己点的那一次停着在等：源卡片上写明等什么（只写「稍后会自动继续」的话，低数据模式开着就一直不动，看不出为什么），
    /// 并且让定时再看的那一趟继续看着它，条件好了就接着扫。
    func noteSnapshotScanWaits(_ sourceID: String, for reason: BaiduSnapshotRefreshDeferralReason) {
        guard userInitiatedScanSourceIDs.contains(sourceID), checkpoints[sourceID] != nil,
              var state = scanStates[sourceID], !state.isScanning else { return }
        let explanation: String
        switch reason {
        case .constrainedNetwork: explanation = PMString("scan.waiting.lowData")
        case .thermalPressure: explanation = PMString("scan.waiting.thermal")
        case .networkUnavailable: explanation = PMString("scan.paused.format", ScanPauseReason.network.text)
        case .backgroundTraversalDisabled, .expensiveNetwork, .lowPower: return
        }
        if sceneHistory.temporaryStops[sourceID] == nil {
            sceneHistory.note(ScanTemporaryStop(
                stoppedAt: Date(), waitsForNetwork: reason == .networkUnavailable,
                networkPath: NetworkMonitor.shared.pathGeneration
            ), of: sourceID)
        }
        guard state.pauseMessage != explanation else { return }
        plog("⏸ Scan \(LogRedactionPolicy.digest(sourceID)) waits for=\(reason)")
        state.failureMessage = nil
        state.pauseMessage = explanation
        state.pauseAdvice = nil
        scanStates[sourceID] = state
    }
}

// MARK: - 扫描停下与完成时的通知

extension ScanService {
    /// 扫描停在一个错误上。中断类(断网、超时、限流、可续的提交失败)发生在后台或刚回前台时按中断收尾:保留检查点、
    /// 不进失败退避、不标红、不发通知,只写日志。其余记成失败;要重新登录、文件夹没了、别的错误交给通知中心
    /// (要不要响见 `NoticeDeliveryPolicy`),中断类只写日志。
    ///
    /// 在后台停下的,回到前台时由 `resumePendingScans` 续上;回到前台以后才冒出来的(挂起前在途的请求这时才失败),
    /// 那一次续扫已经过去了,这里过几秒自己补续一次。补过一次又停下的、一直开在前台时停下的、Mac 上停下的,
    /// 隔一会儿自己接着扫(见 `recordScanFailure`)。
    func finishScanWithFailure(
        source: MusicSource, error: Error, message: String, scannedCount: Int? = nil,
        sourceManager: SourceManager, library: MusicLibrary, sourceStore: SourcesStore, scraperService: MusicScraperService?
    ) {
        let kind = Self.scanStopKind(of: error)
        let sourceDigest = LogRedactionPolicy.digest(source.id)
        // 记失败会把进度改成这一轮报上来的数(分页走查报 0),通知里写的是停下前扫到哪儿,先取出来。
        let reachedCount = scanStates[source.id]?.scannedCount ?? scannedCount ?? 0
        let isActive = sceneHistory.appKeepsRunning()
        #if os(iOS)
        let secondsSinceReturning = sceneHistory.secondsSinceReturningToForeground
        #else
        let secondsSinceReturning: TimeInterval? = nil
        #endif
        if ScanNoticePolicy.treatsAsInterruption(
            kind: kind, isApplicationActive: isActive, secondsSinceReturningToForeground: secondsSinceReturning
        ), !isActive || sceneHistory.claimResume(for: source.id) {
            let resumesSoon = isActive
            plog("⏸ Scan \(sourceDigest) interrupted reason=\(Self.interruptionReason(of: error)) \(stopDetails(of: source.id)) resume=\(resumesSoon ? "soon" : "foreground"): \(error.localizedDescription)")
            recordScanInterruption(sourceID: source.id, scannedCount: scannedCount)
            guard resumesSoon else { return }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(ScanNoticePolicy.resumeAfterInterruptionDelay))
                guard let self, self.sceneHistory.appKeepsRunning() else { return }
                self.resumePendingScans(
                    context: .foregroundResume, sourceManager: sourceManager, library: library,
                    sourceStore: sourceStore, scraperService: scraperService
                )
            }
            return
        }
        if kind != .interrupted {
            sceneHistory.scanNeedsPerson(source.id)
            plog("⛔ Scan \(sourceDigest) stopped kind=\(kind.rawValue) reason=\(Self.interruptionReason(of: error)) \(stopDetails(of: source.id)): \(error.localizedDescription)")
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

    /// 一轮扫描停在一个错误上。过一会儿自己会好、断点也还在的，隔一会儿自己接着扫（见 `noteTemporaryStop`）；其余记成失败，
    /// 进退避，写在源卡片上。
    /// - Parameters:
    ///   - message: 照失败写的那句话，带着怎么查。
    ///   - advice: 只有怎么查的那一句。不给就照 `error` 写。
    func recordScanFailure(
        sourceID: String, message: String, error: Error? = nil, advice: String? = nil,
        scannedCount: Int? = nil, totalCount: Int? = nil
    ) {
        var state = scanStates[sourceID] ?? ScanState()
        state.isScanning = false
        state.failureMessage = nil
        state.pauseMessage = nil
        state.pauseAdvice = nil
        state.reconciliationMessage = nil
        if let scannedCount { state.scannedCount = scannedCount }
        if let totalCount { state.totalCount = totalCount }
        if let error, canContinueByItself(sourceID, after: error) {
            noteTemporaryStop(of: sourceID, error: error, message: message, advice: advice, in: &state)
        } else {
            if !activeFolderScans.contains(sourceID), let checkpoint = checkpoints[sourceID] {
                var failed = checkpoint.recordingAutomaticResumeFailure()
                // 连接预检也可能直接在这里结束，没有经过 finishScanWithFailure。
                if let error, sceneHistory.resumeTargets?.sourceStore?.source(id: sourceID)?.type.isServerLibrary == true,
                   Self.scanStopKind(of: error) != .interrupted {
                    sceneHistory.scanNeedsPerson(sourceID)
                }
                failed.requiresUserAction = sceneHistory.needsPerson.contains(sourceID)
                if let interval = automaticCatalogRetryInterval(sourceID) {
                    failed.automaticResumeAfter = max(failed.automaticResumeAfter ?? .distantPast, Date().addingTimeInterval(interval))
                }
                checkpoints[sourceID] = failed
                persistCheckpoints(force: true)
            }
            // 自动扫描(启动续扫、目录维护、后台唤醒)碰上连不上、限流这类过一会儿自己会好的
            // 问题，不在源卡片上挂红框：下一次自动扫描照常重来，用户此刻也做不了什么。
            // 用户自己点的扫描、登录失效这类要人处理的失败照旧显示。
            if !userInitiatedScanSourceIDs.contains(sourceID), let error, SourceManager.isTransientScanFailure(error) {
                plog("⏸ Automatic scan of \(LogRedactionPolicy.digest(sourceID)) stopped on a transient failure; not surfacing it: \(error.localizedDescription)")
            } else {
                state.failureMessage = message
            }
        }
        state.hasPendingWork = checkpoints[sourceID] != nil
        scanStates[sourceID] = state
    }

    /// 停在这个错误上的扫描能不能自己接着扫：过一会儿自己会好，断点还在。只重扫一个文件夹的没有断点；密码要解锁设备才读得到的，
    /// 那句话照旧写给用户看。
    private func canContinueByItself(_ sourceID: String, after error: Error) -> Bool {
        if case CloudDriveError.credentialTemporarilyUnavailable = error { return false }
        return !activeFolderScans.contains(sourceID) && checkpoints[sourceID] != nil
            && Self.scanStopKind(of: error) == .interrupted
    }

    /// 停在过一会儿自己会好的错误上：记下连着第几次、隔多久自己接着扫，到时候由 `scheduleForegroundRevisit` 续。
    ///
    /// 还会自己接着扫的，只告诉自己点了扫描的人；试够次数停下来的要人来点「继续扫描」，自动开始的也说，只是还什么都没读到的不说
    /// （那是没连上，之后的自动刷新照常会来）。从来没扫过、这次也什么都没读到的新来源多半是地址、端口填得不对，自己点扫描的照旧
    /// 按失败写明怎么查，等的时候照样自己再试。别的来源什么都没读到，或者试够了次数，在那句话后面接着写该查什么。
    private func noteTemporaryStop(
        of sourceID: String, error: Error, message: String, advice: String?, in state: inout ScanState
    ) {
        guard let checkpoint = checkpoints[sourceID] else { return }
        let cause = Self.isResumableCommitFailure(error) ? nil : ScanPauseReason(error)
        let source = sceneHistory.resumeTargets?.sourceStore?.source(id: sourceID)
        let restartsFromTheTop = source.map {
            ($0.type.isServerLibrary || $0.type == .upnp) && !$0.type.usesPagedCatalogStaging
        } ?? false
        let stops = checkpoint.automaticResumeFailureCount + 1
        var pause = automaticScansAllowed() ? sceneHistory.continuation.pause(
            afterStops: stops, startsOver: restartsFromTheTop || cause == .rateLimited || !sceneHistory.appKeepsRunning(),
            preparation: sceneHistory.run(of: sourceID).preparation
        ) : nil
        if let planned = pause, let asked = (error as? HTTPResponseFailure)?.retryAfter, asked.isFinite {
            pause = max(planned, min(asked, ScanContinuationPolicy.restAfterGivingUp))
        }
        let minimum = automaticCatalogRetryInterval(sourceID) ?? 0
        pause = pause.map { max($0, minimum) }
        checkpoints[sourceID] = checkpoint.recordingInterruption(pause: pause ?? max(ScanContinuationPolicy.restAfterGivingUp, minimum))
        persistCheckpoints(force: true)
        sceneHistory.note(ScanTemporaryStop(
            stoppedAt: Date(), waitsForNetwork: cause == .timeout || cause == .network,
            networkPath: NetworkMonitor.shared.pathGeneration
        ), of: sourceID)

        let startedByPerson = userInitiatedScanSourceIDs.contains(sourceID)
        let next = pause.map { "\(Int($0.rounded()))s" } ?? "tap"
        plog("⏸ Scan \(LogRedactionPolicy.digest(sourceID)) paused reason=\(Self.interruptionReason(of: error)) \(stopDetails(of: sourceID)) stops=\(stops) next=\(next) startedBy=\(startedByPerson ? "person" : "app"): \(error.localizedDescription)")

        // 只看断点写到哪个阶段不行：走查一开始、什么都还没列时就写成扫描中了。
        let hasReadSomething = sceneHistory.run(of: sourceID).hasProgressed || checkpoint.hasReadSomething
        guard startedByPerson || (pause == nil && hasReadSomething) else { return }
        guard hasReadSomething || source?.lastScannedAt != nil else {
            state.failureMessage = message
            return
        }
        // 资料库正忙是 App 自己的事，没有什么要人去查。
        if cause != nil, pause == nil || !hasReadSomething {
            let suggestion = advice ?? source.map { SourceManager.advice(for: error, source: $0).suggestion }
            state.pauseAdvice = suggestion?.isEmpty == false ? suggestion : nil
        }
        let reason = cause?.text ?? PMString("scan.reason.libraryBusy")
        guard pause == nil else {
            state.pauseMessage = PMString("scan.paused.format", reason)
            return
        }
        let explanation = PMString(hasReadSomething ? "scan.stopped.format" : "scan.stopped.nothingRead.format", reason)
        state.pauseMessage = explanation
        if startedByPerson, let source {
            NoticeCenter.shared.post(NoticeDrafts.scanPaused(
                sourceID: sourceID, sourceName: source.name, scannedCount: 0,
                reason: Self.interruptionReason(of: error), explanation: explanation
            ))
        }
    }

    /// 停下那一刻的情形，写日志用：在问音乐源什么、同时问几样，扫到哪儿了，走的什么网络。
    func stopDetails(of sourceID: String) -> String {
        let run = sceneHistory.run(of: sourceID)
        let checkpoint = checkpoints[sourceID]
        let network = NetworkMonitor.shared
        let songs = checkpoint?.subsonicCatalogState?.stagedSongCount
            ?? checkpoint?.scannedSongCount ?? scanStates[sourceID]?.scannedCount ?? 0
        var details = "request=\(run.request.rawValue) atOnce=\(run.requestsAtOnce) songs=\(songs)/\(checkpoint?.totalCount ?? 0)"
        if let folders = checkpoint?.directoryState?.pendingDirectories.count, checkpoint?.subsonicCatalogState == nil {
            details += " foldersLeft=\(folders)"
        }
        details += " readAnything=\(run.hasProgressed)"
        let condition = network.routePathCondition
        details += " network=\(network.isUnsatisfied ? "none" : condition.interfaceClass.rawValue)"
        if condition.usesTunnel { details += "+tunnel" }
        if network.isExpensive { details += "+metered" }
        if network.isConstrained { details += "+lowData" }
        return details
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
            || ScanDirectoryFailureKind.isWorthAnotherTry(error)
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

    /// 日志里停下来的原因。
    nonisolated static func interruptionReason(of error: Error) -> String {
        if let unread = error as? AudiobookshelfNoBookReadableError { return "noBookReadable(\(unread.reason))" }
        return isResumableCommitFailure(error) ? "commit" : ScanPauseReason(error).rawValue
    }
}
