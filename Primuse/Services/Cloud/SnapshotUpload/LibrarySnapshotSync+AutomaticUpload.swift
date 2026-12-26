import Foundation
import os
import PrimuseKit
#if os(iOS)
import UIKit
#endif

/// 这一次自动上传在后台时间里还剩多少(DL7)。协调者开始上传时按系统说的剩余后台时间定下截止时刻;前台、macOS、要不到后台
/// 时间、系统空闲处理任务时不限(nil),与以前一样一路做完。
struct AutomaticUploadBudget: Sendable {
    /// 还剩多少毫秒;nil:不限。
    let leftMilliseconds: @Sendable () -> Int?

    static let unlimited = AutomaticUploadBudget { nil }

    /// 截止时刻 = 现在 + `remaining` − `AutomaticUploadTimeBudget.expiryReserve`。
    static func until(remaining: TimeInterval, clock: ContinuousClock = ContinuousClock()) -> AutomaticUploadBudget {
        let deadline = clock.now + .milliseconds(Int((remaining - AutomaticUploadTimeBudget.expiryReserve) * 1_000))
        return AutomaticUploadBudget { max(0, Int((deadline - clock.now) / .milliseconds(1))) }
    }

    var description: String {
        leftMilliseconds().map { "\($0 / 1_000).\(($0 % 1_000) / 100)s" } ?? "unlimited"
    }
}

/// 正在做的那次自动整库上传(进程内,`LibrarySnapshotSync.automaticAttempt`)。
struct AutomaticLibraryUploadAttempt: Sendable {
    /// 谁发起的(场景切换、读完标签、系统空闲任务……);nil:此刻没有自动上传在做。
    var trigger: String?
    /// 从留着的哪一段接着做(DL7);nil:新的导出。
    var startStage: AutomaticLibraryUploadPolicy.KeptStage?
    var stage: AutomaticLibraryUploadPolicy.Stage?
    /// 回到前台、后台时间到期:为什么取消的(写进结束的那一行)。
    var cancelReason: String?
    var payloadBytes = 0
    var songCount = 0
    /// 「传着,不取消」那一行记过了(`.inactive` 与 `.active` 各叫一次取消,只记一行)。
    var continuationNoted = false
    /// 后台时间还剩多少(DL7)。
    var budget = AutomaticUploadBudget.unlimited
    /// 这一次存下了至少一段(导出、检查点前进、快照、交给系统)。
    var progress = false
    /// 这一次丢掉了不再匹配的旧段(旧导出、旧检查点、旧快照,DL8)。
    var discardedKeptWork = false
    /// 这一次已经整理出完整快照(或本就拿着快照进入传输,DL8)。
    var reachedSnapshot = false
    /// 时间不够、主动还回去的理由(结束的那一行用)。
    var gaveBack: String?
    /// 本机曲库记录交给了系统的长时操作,这一次不等结果就结束。
    var handedOver = false
    /// 显式上传(设置里的「立即同步」、发到 Apple TV)加入了这一次:不看后台时间、不提前结束,用户等着真结果。
    var joinedByExplicit = false
    /// 此刻只是在等系统那边的长时操作答(App 醒着也帮不上忙)。
    var waitingForTheSystem = false

    var usesKeptPayload: Bool { startStage.map { $0.nextStage == .transfer } ?? false }

    /// 结束的那一行里「从哪儿做起」。
    var from: String {
        switch startStage {
        case nil: return "export"
        case .export?: return "kept export"
        case .preparation?: return "preparation checkpoint"
        case .snapshot?: return "kept"
        case .transferInSystem?: return "transfer in the system"
        case .deviceRecordSaved?: return "saved device record"
        }
    }
}

// MARK: - Automatic upload: decision, attempt, one line per end (DL6–DL8)

extension LibrarySnapshotSync {
    #if DEBUG
    /// 测试:设成空数组之后按先后记下自动上传的每一步;nil 时不记。
    nonisolated(unsafe) static var automaticUploadEventsForTesting: [String]?
    /// 测试:设成空数组之后每读一次决定用的盘上事实记一笔(哪个曲库目录、是不是在主线程上);nil 时不记。
    static let automaticUploadFactsReadOnMainForTesting = OSAllocatedUnfairLock<[(directory: String, onMain: Bool)]?>(
        initialState: nil
    )
    #endif

    /// 一行 `☁️ automatic library upload <message>`(测试里同时记一笔)。
    func noteAutomaticUpload(_ message: String, event: String) {
        plog("☁️ automatic library upload \(message)")
        #if DEBUG
        Self.automaticUploadEventsForTesting?.append(event)
        #endif
    }

    /// 决定要用的盘上事实。
    struct AutomaticUploadFacts {
        var fingerprint: AutomaticUploadFingerprint?
        var state: AutomaticLibraryUploadPolicy.State
        var stages: KeptUploadStages
    }

    #if DEBUG
    private static let didResetUploadCadenceForLaunchEnv = OSAllocatedUnfairLock(initialState: false)
    nonisolated(unsafe) static var portableSnapshotByteLimitForTesting: Int?
    #endif

    static let automaticUploadTooLargeExportKey = "primuse.librarySnapshot.automaticUploadTooLargeExport.v1"

    private struct ExportLimitProbeKey: Hashable {
        let catalogPath: String
        let songStoreRevision: Int64
        let byteLimit: Int
    }

    private struct RecordedTooLargeExport: Codable, Equatable {
        let exportKey: KeptExportKey
        let byteLimit: Int
        // 旧记录只有导出键与上限。旧库的导出键只含文件身份，另存修订号以免掩盖目录更新。
        let songStoreRevision: Int64?
        let formatVersion: Int?
        let library: FileIdentity?
        let headerBytes: Int?
    }

    private static let lastHeaderMeasurement = OSAllocatedUnfairLock<(path: String, library: FileIdentity, bytes: Int)?>(
        initialState: nil
    )
    private static let exportLimitProbeCache = OSAllocatedUnfairLock<[ExportLimitProbeKey: Int?]>(initialState: [:])

    private static let minimumEncodedSongBytesForLimitCheck: Int = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return (try? MusicLibrary.minimumEncodedSongBytes(encoder)) ?? 120
    }()

    private var effectivePortableSnapshotByteLimit: Int {
        #if DEBUG
        if let limit = Self.portableSnapshotByteLimitForTesting { return limit }
        #endif
        return Self.maxLibraryRawBytes
    }

    func automaticUploadFacts(forBackgroundGrant: Bool = false) -> AutomaticUploadFacts {
        #if DEBUG
        let isMain = Thread.isMainThread, path = self.directory.path
        Self.automaticUploadFactsReadOnMainForTesting.withLock { $0?.append((path, isMain)) }
        if ProcessInfo.processInfo.environment["PRIMUSE_RESET_UPLOAD_CADENCE"] == "1",
           Self.didResetUploadCadenceForLaunchEnv.withLock({ state in defer { state = true }; return !state }) {
            let defaults = automaticUploadDefaults
            defaults.removeObject(forKey: Self.automaticUploadLastAttemptKey)
            defaults.removeObject(forKey: Self.automaticUploadRetryNotBeforeKey)
            defaults.removeObject(forKey: Self.automaticUploadConsecutiveRestartsKey)
            defaults.removeObject(forKey: Self.automaticUploadLastRestartAtKey)
            defaults.removeObject(forKey: Self.automaticUploadAttemptsWithoutProgressKey)
            defaults.removeObject(forKey: Self.automaticUploadTooLargeExportKey)
        }
        #endif
        let defaults = automaticUploadDefaults
        let current = automaticUploadFingerprint()
        let stages = keptUploadStages(fingerprint: current)
        let infeasibleReason: String?
        if forBackgroundGrant {
            switch automaticUploadTimings.backgroundFeasibility(
                hasKeptExport: stages.export != nil,
                hasPreparedSnapshot: stages.snapshot != nil
            ) {
            case .feasible:
                // 旧库的文件大小不能证明重新编码也会超限，仅在普通退后台时避开。
                if stages.newest == nil, let current, current.songStoreRevision == nil,
                   current.library.size > Int64(effectivePortableSnapshotByteLimit), persistedSmallStateSnapshot() == nil {
                    infeasibleReason = "legacy library exceeds background export budget"
                } else {
                    infeasibleReason = nil
                }
            case .infeasible(let reason):
                infeasibleReason = reason
            }
        } else {
            infeasibleReason = nil
        }
        return AutomaticUploadFacts(
            fingerprint: current,
            state: AutomaticLibraryUploadPolicy.State(
                matchesLastUpload: current == nil || lastUploadedFingerprint() == current,
                keptStage: stages.newest,
                retryNotBefore: defaults.object(forKey: Self.automaticUploadRetryNotBeforeKey) as? Date,
                lastExportStartedAt: defaults.object(forKey: Self.automaticUploadLastAttemptKey) as? Date,
                attemptsWithoutProgress: automaticUploadAttemptsWithoutProgress,
                consecutiveRestarts: defaults.integer(forKey: Self.automaticUploadConsecutiveRestartsKey),
                lastRestartAt: defaults.object(forKey: Self.automaticUploadLastRestartAtKey) as? Date,
                readingProgressPending: defaults.bool(forKey: Self.readingProgressPendingKey),
                backgroundInfeasibleReason: infeasibleReason
            ),
            stages: stages
        )
    }

    func hasPendingAutomaticUpload() -> Bool {
        !automaticUploadFacts().state.matchesLastUpload
    }

    /// Automatic lifecycle retries are intentionally rate-limited.
    /// `forBackgroundGrant`:普通场景退后台(二十几秒一段)时传 true,超大曲库在那里做不完就跳过并记一行原因。
    func shouldAttemptAutomaticUpload(now: Date = Date(), forBackgroundGrant: Bool = false) -> Bool {
        let facts = automaticUploadFacts(forBackgroundGrant: forBackgroundGrant)
        switch automaticUploadDecision(facts, now: now) {
        case .resume, .export:
            return true
        case .infeasibleInBackground(let reason):
            noteAutomaticUploadInfeasibleOnce(reason: reason, fingerprint: facts.fingerprint,
                                             trigger: forBackgroundGrant ? "background" : "automatic")
            return false
        case .nothingOwed, .waitForExport, .waitForRetry:
            return false
        }
    }

    /// 留着一段对得上的(进后台时不用再等 8 秒,场景收尾跑完就接着做)。
    func hasMatchingKeptStage() -> Bool {
        automaticUploadFacts().stages.newest != nil
    }

    /// 场景切换时协调者要问的三样(DL9)。以前是三次各自读盘(`shouldAttemptAutomaticUpload()`、
    /// `shouldAttemptAutomaticUpload(forBackgroundGrant: true)`、`hasMatchingKeptStage()`),都在主线程上:
    /// 每次都开两回曲库目录、读源清单与留着的各段;37 万首的真机上退到后台那一拍主线程被它卡了 3.6 秒(目录正忙时
    /// 开目录要等它的忙等超时)。现在盘上事实只读一次,三样的答案与原来那三次相同。
    struct AutomaticUploadOutlook: Equatable, Sendable {
        /// 有要传的(到点的导出、留着的那份),或者正在传、要 App 醒着的那次(同 `shouldAttemptAutomaticUpload()`)。
        var isOwed: Bool
        /// 普通退后台(二十几秒一段)也做(同 `shouldAttemptAutomaticUpload(forBackgroundGrant: true)`);
        /// 不是为退后台问的时候与 `isOwed` 相同。
        var isBackgroundGrantFeasible: Bool
        /// 留着一段对得上的(同 `hasMatchingKeptStage()`)。
        var hasKeptStage: Bool
        /// 仅内存里有待落盘的小状态变更(盘上指纹尚未变、`isOwed == false`)时，普通退后台时间是否仍可行。
        var allowsBackgroundGrantForPendingSmallState: Bool

        init(
            isOwed: Bool,
            isBackgroundGrantFeasible: Bool,
            hasKeptStage: Bool,
            allowsBackgroundGrantForPendingSmallState: Bool? = nil
        ) {
            self.isOwed = isOwed
            self.isBackgroundGrantFeasible = isBackgroundGrantFeasible
            self.hasKeptStage = hasKeptStage
            self.allowsBackgroundGrantForPendingSmallState =
                allowsBackgroundGrantForPendingSmallState ?? (!isOwed || isBackgroundGrantFeasible)
        }
    }

    /// 读盘、开曲库目录:不在主线程上调,协调者用 `automaticUploadOutlookOffTheMain`。
    func automaticUploadOutlook(forBackgroundGrant: Bool, now: Date = Date()) -> AutomaticUploadOutlook {
        let facts = automaticUploadFacts(forBackgroundGrant: forBackgroundGrant)
        let hasKeptStage = facts.stages.newest != nil
        if hasAutomaticUploadInFlight {
            // 正在做的那次只在等系统那边的长时操作时,App 醒着也帮不上忙:不为它要时间(DL7)。
            let needsTime = hasAutomaticUploadNeedingBackgroundTime
            return AutomaticUploadOutlook(
                isOwed: needsTime,
                isBackgroundGrantFeasible: needsTime,
                hasKeptStage: hasKeptStage,
                allowsBackgroundGrantForPendingSmallState: needsTime
            )
        }
        var anyTime = facts
        anyTime.state.backgroundInfeasibleReason = nil
        let unrestricted = automaticUploadDecision(anyTime, now: now)
        let isOwed = Self.attempts(unrestricted)
        guard forBackgroundGrant else {
            return AutomaticUploadOutlook(
                isOwed: isOwed,
                isBackgroundGrantFeasible: isOwed,
                hasKeptStage: hasKeptStage,
                allowsBackgroundGrantForPendingSmallState: true
            )
        }
        let decision = facts.state.backgroundInfeasibleReason == nil
            ? unrestricted : AutomaticLibraryUploadPolicy.decide(facts.state, now: now)
        if case .infeasibleInBackground(let reason) = decision {
            noteAutomaticUploadInfeasibleOnce(reason: reason, fingerprint: facts.fingerprint, trigger: "background")
        }
        return AutomaticUploadOutlook(
            isOwed: isOwed,
            isBackgroundGrantFeasible: Self.attempts(decision),
            hasKeptStage: hasKeptStage,
            allowsBackgroundGrantForPendingSmallState: facts.state.backgroundInfeasibleReason == nil
        )
    }

    private static func attempts(_ decision: AutomaticLibraryUploadPolicy.Decision) -> Bool {
        switch decision {
        case .resume, .export: return true
        case .nothingOwed, .waitForExport, .waitForRetry, .infeasibleInBackground: return false
        }
    }

    // MARK: Off the main thread (DL9)

    /// `automaticUploadOutlook` 在全局队列上算完再回来。
    func automaticUploadOutlookOffTheMain(forBackgroundGrant: Bool) async -> AutomaticUploadOutlook {
        await Self.offTheMain { self.automaticUploadOutlook(forBackgroundGrant: forBackgroundGrant) }
    }

    /// `noteAutomaticUploadSkipped(trigger:)`(读盘、清掉对不上的旧段)在全局队列上做。
    func noteAutomaticUploadSkippedOffTheMain(trigger: String) async {
        await Self.offTheMain { self.noteAutomaticUploadSkipped(trigger: trigger) }
    }

    /// `shouldAttemptAutomaticUpload()` 在全局队列上算(场景收尾排空闲唤醒、系统空闲处理任务问它)。
    func shouldAttemptAutomaticUploadOffTheMain() async -> Bool {
        await Self.offTheMain { self.shouldAttemptAutomaticUpload() }
    }

    /// 读盘、开目录这类同步的活在全局队列上做(不占着协作线程池等目录的忙等超时)。
    private static func offTheMain<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: body()) }
        }
    }

    /// 此刻有一次自动上传在做(还没结束)。
    var hasAutomaticUploadInFlight: Bool {
        automaticAttempt.withLock { $0.trigger != nil }
    }

    /// 此刻有一次自动上传在做、而且要 App 醒着(再退到后台时为它要后台时间)。只在等系统那边长时操作的不算(DL7)。
    var hasAutomaticUploadNeedingBackgroundTime: Bool {
        automaticAttempt.withLock { $0.trigger != nil && !$0.waitingForTheSystem }
    }

    func noteLibraryReadingProgress() {
        automaticUploadDefaults.set(true, forKey: Self.readingProgressPendingKey)
    }

    /// 场景收尾什么都不排时记一行为什么,并把对不上的旧段一并清掉。
    func noteAutomaticUploadSkipped(trigger: String, now: Date = Date()) {
        let facts = automaticUploadFacts(forBackgroundGrant: trigger == "background")
        _ = discardStaleKeptStages(
            facts.stages, reason: facts.state.matchesLastUpload ? "the library matches the last upload" : "the library changed"
        )
        noteAutomaticUploadSkipped(
            automaticUploadDecision(facts, now: now),
            fingerprint: facts.fingerprint, trigger: trigger, now: now
        )
    }

    private func noteAutomaticUploadInfeasibleOnce(
        reason: String, fingerprint: AutomaticUploadFingerprint?, trigger: String
    ) {
        let token = "\(fingerprint?.songStoreRevision ?? -1)|\(reason)"
        guard automaticUploadDefaults.string(forKey: Self.automaticUploadInfeasibleLoggedKey) != token else { return }
        automaticUploadDefaults.set(token, forKey: Self.automaticUploadInfeasibleLoggedKey)
        noteAutomaticUpload(
            "skipped: \(reason) trigger=\(trigger)",
            event: "skipped: background infeasible"
        )
    }

    private func noteAutomaticUploadSkipped(
        _ decision: AutomaticLibraryUploadPolicy.Decision,
        fingerprint: AutomaticUploadFingerprint?, trigger: String, now: Date
    ) {
        switch decision {
        case .nothingOwed:
            noteAutomaticUpload("skipped: nothing changed since the last upload trigger=\(trigger)", event: "skipped: nothing owed")
        case .waitForExport(let until):
            let last = automaticUploadDefaults.object(forKey: Self.automaticUploadLastAttemptKey) as? Date
            let ago = last.map { "\(Self.minutes(now.timeIntervalSince($0))) min ago" } ?? "recently"
            noteAutomaticUpload(
                "skipped: the last export began \(ago); the next one in \(Self.minutes(until.timeIntervalSince(now))) min"
                    + " trigger=\(trigger)",
                event: "skipped: export cadence"
            )
        case .waitForRetry(let until):
            noteAutomaticUpload(
                "skipped: the kept stage is resumed in \(Self.minutes(until.timeIntervalSince(now))) min"
                    + " (cooldown after server failure, two attempts without progress, or two restarts) trigger=\(trigger)",
                event: "skipped: kept stage retry later"
            )
        case .infeasibleInBackground(let reason):
            noteAutomaticUploadInfeasibleOnce(reason: reason, fingerprint: fingerprint, trigger: trigger)
        case .resume, .export:
            break
        }
    }

    /// 自动上传的入口(场景切换、读完标签、系统空闲任务、传输在系统那边结束)。
    @discardableResult
    func uploadAutomaticallyIfNeeded(
        now: Date = Date(), trigger: String = "lifecycle", budget: AutomaticUploadBudget = .unlimited
    ) async -> Bool {
        let began = automaticAttempt.withLock { attempt -> Bool in
            guard attempt.trigger == nil else { return false }
            attempt = AutomaticLibraryUploadAttempt(trigger: trigger, budget: budget)
            return true
        }
        guard began else {
            noteAutomaticUpload("joined: one is already in progress trigger=\(trigger)", event: "joined")
            while hasAutomaticUploadNeedingBackgroundTime, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
            }
            return false
        }
        let isFiniteBackgroundGrant = trigger == "background" && budget.leftMilliseconds() != nil
        let facts = automaticUploadFacts(forBackgroundGrant: isFiniteBackgroundGrant)
        let decision = automaticUploadDecision(facts, now: now)
        let discardedStale = discardStaleKeptStages(
            facts.stages, reason: facts.state.matchesLastUpload ? "the library matches the last upload" : "the library changed"
        )
        if discardedStale {
            automaticAttempt.withLock { $0.discardedKeptWork = true }
        }
        let cooldownServed = facts.state.retryNotBefore.map { now.timeIntervalSinceReferenceDate >= $0.timeIntervalSinceReferenceDate } ?? false
        let isOwedRetry: Bool
        switch decision {
        case .resume(let stage, let owed):
            isOwedRetry = owed
            automaticAttempt.withLock { $0.startStage = stage }
        case .export(let owed):
            isOwedRetry = owed
            automaticUploadDefaults.set(now, forKey: Self.automaticUploadLastAttemptKey)
        case .nothingOwed, .waitForExport, .waitForRetry, .infeasibleInBackground:
            automaticAttempt.withLock { $0 = AutomaticLibraryUploadAttempt() }
            noteAutomaticUploadSkipped(decision, fingerprint: facts.fingerprint, trigger: trigger, now: now)
            return false
        }
        let from = automaticAttempt.withLock { $0.from }
        noteAutomaticUpload(
            "started trigger=\(trigger) from=\(from)\(isOwedRetry ? " retry=owed" : "") timeLeft=\(budget.description)",
            event: "started: \(from)"
        )
        let started = ContinuousClock.now
        let result = await uploadNowResult(owner: .automatic)
        let attempt = automaticAttempt.withLock { attempt -> AutomaticLibraryUploadAttempt in
            defer { attempt = AutomaticLibraryUploadAttempt() }
            return attempt
        }
        let end: AutomaticLibraryUploadPolicy.End
        switch result {
        case .success:
            end = .succeeded
            automaticUploadDefaults.removeObject(forKey: Self.automaticUploadTooLargeExportKey)
        case .failure(.cancelled) where attempt.handedOver:
            end = .handedOver
        case .failure(.cancelled):
            end = .stopped(stage: attempt.stage, progress: attempt.progress)
        case .failure(.libraryTooLarge):
            recordTooLargeExport(for: facts.fingerprint)
            end = .failed(stage: attempt.stage, keepsStages: false)
        case .failure:
            end = .failed(stage: attempt.stage, keepsStages: attempt.stage == .transfer)
        }
        let restarted = (attempt.discardedKeptWork || attempt.startStage == nil)
            && !attempt.reachedSnapshot && end != .succeeded && end != .handedOver
        let after = automaticUploadFacts()
        let bookkeeping = AutomaticLibraryUploadPolicy.bookkeeping(
            after: end,
            attemptsWithoutProgress: facts.state.attemptsWithoutProgress,
            consecutiveRestarts: facts.state.consecutiveRestarts,
            lastRestartAt: facts.state.lastRestartAt,
            restarted: restarted,
            cooldownServed: cooldownServed,
            hasKeptStage: after.stages.newest != nil,
            interval: facts.state.interval,
            now: now
        )
        applyAutomaticUploadBookkeeping(bookkeeping)
        if trigger == "background-processing", attempt.reachedSnapshot || end == .handedOver || end == .succeeded {
            noteAutomaticUpload(
                "prepared in idle background processing task stage=\(after.stages.newest?.rawValue ?? "done")",
                event: "prepared: idle task"
            )
        }
        noteAutomaticUploadEnd(
            end, result: result, attempt: attempt, bookkeeping: bookkeeping,
            restarted: restarted, now: now, interval: facts.state.interval,
            elapsed: ContinuousClock.now - started
        )
        // 整理与上传放掉的几十 MB 在这一轮结束时还给系统一次(成功、失败、取消都一样;不在每一页里做)。
        // 后台且不在播放时先放掉期间打开的曲库目录页缓存,再归还空页;放歌时不归还空页以免抢 malloc 锁断音。
        await releaseMemoryAfterAutomaticUploadAttempt(trigger: trigger)
        if case .success = result { return true }
        return false
    }

    /// 时间不够可以留给系统空闲任务，导出字节上限却对所有自动入口都一样。
    /// 先看上传间隔与已完成的阶段，只有确实要从头导出才探测目录。
    private func automaticUploadDecision(
        _ facts: AutomaticUploadFacts, now: Date
    ) -> AutomaticLibraryUploadPolicy.Decision {
        let decision = AutomaticLibraryUploadPolicy.decide(facts.state, now: now)
        guard case .export = decision, let fingerprint = facts.fingerprint else { return decision }
        let byteLimit = effectivePortableSnapshotByteLimit
        if matchesRejectedExport(fingerprint, byteLimit: byteLimit)
            || authoritativeCatalogSongCountPastLimit(fingerprint: fingerprint, byteLimit: byteLimit) != nil {
            return .infeasibleInBackground(reason: "library exceeds portable snapshot limit")
        }
        return decision
    }

    private func authoritativeCatalogSongCountPastLimit(
        fingerprint: AutomaticUploadFingerprint,
        byteLimit: Int
    ) -> Int? {
        let catalogPath = catalogURL.standardizedFileURL.path
        let minimumPerSong = Self.minimumEncodedSongBytesForLimitCheck
        if let revision = fingerprint.songStoreRevision {
            let key = ExportLimitProbeKey(catalogPath: catalogPath, songStoreRevision: revision, byteLimit: byteLimit)
            if let cached = Self.exportLimitProbeCache.withLock({ $0[key] }) {
                return cached
            }
            let measured = LibraryCatalog.authoritativeExportSongCountPastLimit(
                atCatalogPath: catalogPath,
                minimumEncodedSongBytes: minimumPerSong,
                byteLimit: byteLimit
            )
            Self.exportLimitProbeCache.withLock { cache in
                if cache.count >= 8, cache[key] == nil, let evicted = cache.keys.first {
                    cache.removeValue(forKey: evicted)
                }
                cache[key] = .some(measured)
            }
            return measured
        }
        return LibraryCatalog.authoritativeExportSongCountPastLimit(
            atCatalogPath: catalogPath,
            minimumEncodedSongBytes: minimumPerSong,
            byteLimit: byteLimit
        )
    }

    private func recordedTooLargeExport() -> RecordedTooLargeExport? {
        automaticUploadDefaults.data(forKey: Self.automaticUploadTooLargeExportKey)
            .flatMap { try? JSONDecoder().decode(RecordedTooLargeExport.self, from: $0) }
    }

    private func matchesRejectedExport(_ fingerprint: AutomaticUploadFingerprint, byteLimit: Int) -> Bool {
        guard let revision = fingerprint.songStoreRevision, let record = recordedTooLargeExport(),
              record.byteLimit == byteLimit,
              (record.songStoreRevision ?? record.exportKey.songStoreRevision) == revision,
              record.formatVersion == nil || record.formatVersion == fingerprint.formatVersion else { return false }
        if record.exportKey.songStoreRevision == nil { return record.library == fingerprint.library }
        guard record.exportKey == keptExportKey(for: fingerprint) else { return false }
        if record.library == fingerprint.library { return true }
        // 早期版本的记录可能只凭抽样估算写下，也没有曲库文件与头的大小：不算数，升级后照实际编码再量一次。
        // 真的超限会按现在的格式重新记下，不会反复导出。
        guard let previous = record.headerBytes,
              let current = portableHeaderBytes(for: fingerprint.library) else { return false }
        return current >= previous
    }

    // 歌单等小状态可能只改了增量文件。只有首次超限或文件身份改变时才量合并后的头，不编码歌曲。
    private func portableHeaderBytes(for library: FileIdentity) -> Int? {
        let path = libraryCacheURL.path
        if let last = Self.lastHeaderMeasurement.withLock({ $0 }), last.path == path, last.library == library {
            return last.bytes
        }
        guard let state = persistedSmallStateSnapshot(),
              let bytes = try? PortableSnapshotPreparationRun.encoder().encode(state.snapshot).count,
              Self.fileIdentity(at: libraryCacheURL) == library else { return nil }
        Self.lastHeaderMeasurement.withLock { $0 = (path, library, bytes) }
        return bytes
    }

    private func recordTooLargeExport(for fingerprint: AutomaticUploadFingerprint?) {
        guard let fingerprint, let revision = fingerprint.songStoreRevision,
              Self.fileIdentity(at: libraryCacheURL) == fingerprint.library else { return }
        let key = keptExportKey(for: fingerprint)
        let record = RecordedTooLargeExport(
            exportKey: key,
            byteLimit: effectivePortableSnapshotByteLimit,
            songStoreRevision: revision,
            formatVersion: fingerprint.formatVersion,
            library: fingerprint.library,
            headerBytes: key.songStoreRevision == nil ? nil : portableHeaderBytes(for: fingerprint.library)
        )
        guard let data = try? JSONEncoder().encode(record) else { return }
        automaticUploadDefaults.set(data, forKey: Self.automaticUploadTooLargeExportKey)
    }

    private func releaseMemoryAfterAutomaticUploadAttempt(trigger: String) async {
        #if os(iOS)
        let isBackgroundAttempt = trigger == "background" || trigger == "background-processing"
        let (inBackground, isPlaybackActive) = await MainActor.run {
            (
                UIApplication.shared.applicationState == .background,
                AppServices.shared.playerService.isPlaybackActive
            )
        }
        if isBackgroundAttempt, inBackground, !isPlaybackActive {
            if self === Self.shared {
                await AppServices.shared.musicLibrary.releaseDatabaseMemoryAndWait()
            }
            await MusicLibrary.returnFreedMemoryToSystem()
            return
        }
        guard !isPlaybackActive else { return }
        #endif
        await MusicLibrary.returnFreedMemoryToSystem()
    }

    /// 结束之后的记账写进本机设置(「传过的样子」在服务器确认时已经记了)。
    func applyAutomaticUploadBookkeeping(_ bookkeeping: AutomaticLibraryUploadPolicy.Bookkeeping) {
        let defaults = automaticUploadDefaults
        defaults.removeObject(forKey: Self.automaticUploadExportRetryOwedKey)
        defaults.set(bookkeeping.attemptsWithoutProgress, forKey: Self.automaticUploadAttemptsWithoutProgressKey)
        defaults.set(bookkeeping.consecutiveRestarts, forKey: Self.automaticUploadConsecutiveRestartsKey)
        if let lastRestartAt = bookkeeping.lastRestartAt {
            defaults.set(lastRestartAt, forKey: Self.automaticUploadLastRestartAtKey)
        } else {
            defaults.removeObject(forKey: Self.automaticUploadLastRestartAtKey)
        }
        if let notBefore = bookkeeping.retryNotBefore {
            defaults.set(notBefore, forKey: Self.automaticUploadRetryNotBeforeKey)
        } else {
            defaults.removeObject(forKey: Self.automaticUploadRetryNotBeforeKey)
        }
        if bookkeeping.discardsKeptStages { removeKeptExportAndPreparation() }
    }

    /// 连着几次没有进展(DL6 留下的「欠着一次导出」算一次)。
    var automaticUploadAttemptsWithoutProgress: Int {
        let defaults = automaticUploadDefaults
        if defaults.object(forKey: Self.automaticUploadAttemptsWithoutProgressKey) == nil {
            return defaults.bool(forKey: Self.automaticUploadExportRetryOwedKey) ? 1 : 0
        }
        return defaults.integer(forKey: Self.automaticUploadAttemptsWithoutProgressKey)
    }

    private func noteAutomaticUploadEnd(
        _ end: AutomaticLibraryUploadPolicy.End, result: Result<Void, AppleTVTransferFailure>,
        attempt: AutomaticLibraryUploadAttempt, bookkeeping: AutomaticLibraryUploadPolicy.Bookkeeping,
        restarted: Bool, now: Date, interval: TimeInterval, elapsed: Duration
    ) {
        let trigger = attempt.trigger ?? "?"
        let from = attempt.from
        let ms = Int(elapsed / .milliseconds(1))
        let stage = attempt.stage?.rawValue ?? "waiting"
        let restartNote = restarted ? "; restart=\(bookkeeping.consecutiveRestarts)" : ""
        let next: String
        if case .failure(.libraryTooLarge) = result {
            next = "size will be rechecked before a new automatic export"
        } else if let notBefore = bookkeeping.retryNotBefore {
            let reason = bookkeeping.consecutiveRestarts >= 2 ? " (cooldown after two restarts)" : ""
            next = "the kept stage is resumed in \(Self.minutes(notBefore.timeIntervalSince(now))) min\(reason)"
        } else if hasMatchingKeptStage() {
            next = bookkeeping.attemptsWithoutProgress == 1
                ? "retry owed at the next opportunity (the kept stage)" : "continues at the next opportunity"
        } else if bookkeeping.attemptsWithoutProgress == 1 {
            next = "retry owed at the next opportunity (a new export)"
        } else {
            let last = automaticUploadDefaults.object(forKey: Self.automaticUploadLastAttemptKey) as? Date
            let wait = last.map { $0.addingTimeInterval(interval).timeIntervalSince(now) } ?? 0
            next = "the next export in \(Self.minutes(max(0, wait))) min"
        }
        switch (end, result) {
        case (.succeeded, _):
            noteAutomaticUpload(
                "done trigger=\(trigger) from=\(from) songs=\(attempt.songCount) bytes=\(attempt.payloadBytes) ms=\(ms)",
                event: "done: \(from)"
            )
        case (.handedOver, _):
            noteAutomaticUpload(
                "gave back background time: the transfer continues in the system (\(attempt.gaveBack ?? "not waiting"))"
                    + " stage=transfer trigger=\(trigger) from=\(from) ms=\(ms); re-attached at the next launch or return",
                event: "gave back: transfer"
            )
        case (.stopped(_, let progress), _) where attempt.gaveBack != nil:
            noteAutomaticUpload(
                "gave back background time: \(attempt.gaveBack ?? "") stage=\(stage) trigger=\(trigger) from=\(from) ms=\(ms);"
                    + " \(progress ? "progress saved" : "nothing saved")\(restartNote); \(next)",
                event: "gave back: \(stage)"
            )
        case (.stopped(_, let progress), _):
            noteAutomaticUpload(
                "cancelled: \(attempt.cancelReason ?? "the system cancelled it") stage=\(stage) trigger=\(trigger) from=\(from)"
                    + " ms=\(ms); \(progress ? "progress saved" : "nothing saved")\(restartNote); \(next)",
                event: "cancelled: \(stage)"
            )
        case (.failed, .failure(let failure)):
            noteAutomaticUpload(
                "failed: \(failure.diagnosticCode) stage=\(stage) trigger=\(trigger) from=\(from) ms=\(ms); \(next)",
                event: "failed: \(stage)"
            )
        case (.failed, .success):
            break
        }
    }

    func noteAutomaticUploadStage(
        _ stage: AutomaticLibraryUploadPolicy.Stage, payload: MusicLibrary.PortableSnapshotTransferData? = nil
    ) {
        automaticAttempt.withLock { attempt in
            guard attempt.trigger != nil else { return }
            attempt.stage = stage
            if let payload {
                attempt.payloadBytes = payload.data.count
                attempt.songCount = payload.eligibleSongCount
            }
        }
    }

    func automaticUploadMayBeCancelled(reason: String) -> Bool {
        let (stage, firstNote) = automaticAttempt.withLock { attempt -> (AutomaticLibraryUploadPolicy.Stage?, Bool) in
            guard attempt.trigger != nil else { return (nil, false) }
            guard attempt.stage == .transfer else {
                if attempt.cancelReason == nil { attempt.cancelReason = reason }
                return (attempt.stage, false)
            }
            defer { attempt.continuationNoted = true }
            return (.transfer, !attempt.continuationNoted)
        }
        guard stage == .transfer else { return true }
        if firstNote { noteAutomaticUpload("continues: \(reason) stage=transfer", event: "continues: transfer") }
        return false
    }

    static func minutes(_ interval: TimeInterval) -> Int {
        max(0, Int((interval / 60).rounded(.up)))
    }
}
