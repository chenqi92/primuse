import Foundation
import os
import PrimuseKit
#if os(iOS)
import UIKit
#endif

// MARK: - The automatic upload's export and preparation, stage by stage (DL7, DL8)

/// 真机第 8 轮(5.5 万首,49 MB):导出 5.7–8.9 秒、整理四五十秒,一次后台时间做不完。现在一段一段做、一段一段留(DL7),
/// 并且听歌、点喜欢、改歌单、写历史只改小状态时不丢掉留着的段(DL8):
/// 1. 留着整理好的快照就用它(小状态变过时当场换掉前面的小状态头);
/// 2. 否则留着导出就用它(按歌曲库内容修订号对),没有才导出;
/// 3. 整理一页一页做,收尾把此刻新鲜的小状态头过滤后接在前面,交出的字节与此刻一口气重导重整理的逐字节相同;
/// 4. 再去传(`saveDeviceLibraryRecord`:附件交给系统的长时操作)。
/// 小曲库(导出不到 8 MiB)照 DL6 一口气做完,只留整理好的快照。显式上传不走这里。
extension LibrarySnapshotSync {
    func automaticPreparedUpload() async -> Result<PreparedLibraryUpload, AppleTVTransferFailure> {
        let attempt = automaticAttempt.withLock { $0 }
        guard let fingerprint = automaticUploadFingerprint() else {
            plog("LibrarySnapshotSync: no local library-cache.json")
            return .failure(.snapshotMissing)
        }
        // 1. 整理好的快照(或之后的段):不导出、不整理(只有小状态变了时在 `keptPayload` 里当场换头)。
        if attempt.usesKeptPayload {
            if let kept = keptPayload(matching: fingerprint) {
                automaticAttempt.withLock { $0.reachedSnapshot = true }
                noteAutomaticUploadStage(.transfer, payload: kept.snapshot)
                return .success(kept)
            }
            // 留着的那份读不回来或换不了头(撞过封面预算墙、自定义封面变了):这一次就地重新导出,记一次重起。
            noteAutomaticUpload("the kept snapshot cannot be used; exporting again", event: "kept payload unusable")
            removeKeptSnapshotFiles()
            automaticAttempt.withLock {
                $0.startStage = nil
                $0.discardedKeptWork = true
            }
            automaticUploadDefaults.set(Date(), forKey: Self.automaticUploadLastAttemptKey)
        }
        let smallState = persistedSmallStateSnapshot()
        let exportKey = keptExportKey(for: fingerprint, smallState: smallState)
        let baseKey = baseStageKey(for: fingerprint, exportKey: exportKey)
        let exactKey = exactStageKey(baseStageKey: baseKey, library: fingerprint.library)

        // 2. 导出:留着的对得上歌曲库修订号就用它。
        var exportManifest = keptExportManifest().flatMap { $0.key == exportKey ? $0 : nil }
        var export = exportManifest.flatMap { keptExportData($0) }
        if exportManifest != nil, export == nil {
            noteAutomaticUpload("stage discarded: export — unreadable or the wrong size", event: "discarded: export")
            removeKeptExportAndPreparation()
            automaticAttempt.withLock { $0.discardedKeptWork = true }
            exportManifest = nil
        }
        let smallStateMovedSinceExport = exportManifest?.libraryAtExport.map { $0 != fingerprint.library } ?? false
        if export == nil {
            if case .giveBack(let needed, let left) = verdict(automaticUploadTimings.exportEstimate) {
                return gaveBack("the export needs ≈\(needed) ms, \(left) ms left", stage: .export)
            }
            noteAutomaticUploadStage(.export)
            let exportStarted = ContinuousClock.now
            switch await libraryDataForTransfer() {
            case .success(let data):
                export = data
            case .failure(let failure):
                return .failure(failure)
            }
            let milliseconds = Self.milliseconds(since: exportStarted)
            let bytes = export?.count ?? 0
            var timings = automaticUploadTimings
            timings.exportMilliseconds = milliseconds
            timings.exportBytes = bytes
            automaticUploadTimings = timings
            if bytes >= effectiveKeptStageMinimumBytes, let data = export {
                exportManifest = keepExport(
                    data, key: exportKey, libraryAtExport: fingerprint.library, milliseconds: milliseconds
                )
                if exportManifest != nil {
                    automaticAttempt.withLock { $0.progress = true }
                    noteAutomaticUpload(
                        "stage saved: export bytes=\(bytes) ms=\(milliseconds) disk=\(Self.megabytes(keptUploadDiskBytes))",
                        event: "saved: export"
                    )
                }
            }
        }
        // 导出在它自己的任务里跑完,不看取消;这一次已经被取消了就停在这里(导出留着了)。
        guard !Task.isCancelled, let exportData = export else { return .failure(.cancelled) }

        // 3. 整理。
        noteAutomaticUploadStage(.preparation)
        let excluded = Self.deviceSettings(in: directory).optedOutSourceIDs
        guard let cloudSources = cloudSnapshotSources() else {
            logCloudSnapshotSourceFilteringFailure(
                stage: "stagedSourcesLookup",
                cloudSources: nil,
                excludedSourceIDs: excluded,
                exportData: exportData
            )
            return .failure(.snapshotPreparationFailed)
        }
        guard let keptExport = exportManifest else {
            return await prepareInOneGo(exportData, cloudSources: cloudSources, excluded: excluded, fingerprint: fingerprint)
        }
        let timings = automaticUploadTimings
        let resumeEstimate = timings.nextPageEstimate.map { $0 + (timings.restoreMilliseconds ?? 0) }
        if case .giveBack(let needed, let left) = verdict(resumeEstimate) {
            return gaveBack("the next preparation page needs ≈\(needed) ms, \(left) ms left", stage: .preparation)
        }
        let freshSmallState: PortableSnapshotPreparationRun.FreshSmallState?
        if let revision = fingerprint.songStoreRevision, let smallState {
            freshSmallState = makeFreshSmallState(from: smallState, expectedRevision: revision)
        } else {
            freshSmallState = nil
        }
        let store = PortableSnapshotPreparationStore(
            directory: keptPreparationDirectory,
            exportIdentity: preparationIdentity(export: keptExport, exportBytes: exportData.count, baseStageKey: baseKey)
        )
        let hadCheckpoint = store.hasCheckpoint
        let budget = attempt.budget
        let resumable = PortableSnapshotPreparationRun.Resumable(
            store: store,
            shouldStop: { [self] next, estimate in
                if Task.isCancelled {
                    return automaticAttempt.withLock { $0.cancelReason } ?? "the system cancelled it"
                }
                guard !automaticAttempt.withLock({ $0.joinedByExplicit }),
                      case .giveBack(let needed, let left) = AutomaticUploadTimeBudget.verdict(
                          estimate: estimate, left: budget.leftMilliseconds()
                      ) else { return nil }
                let what = next == .page ? "the next preparation page" : "the last preparation step"
                let reason = "\(what) needs ≈\(needed) ms, \(left) ms left"
                automaticAttempt.withLock { $0.gaveBack = reason }
                return reason
            },
            outputURL: keptPayloadURL,
            restBetweenPages: restBetweenPages(budget: budget)
        )
        guard let run = PortableSnapshotPreparationRun(
            data: exportData, cloudSources: cloudSources, excludedSourceIDs: excluded, assetStore: .shared,
            maximumArtworkBytes: MusicLibrary.portableArtworkBudgetBytes, limits: .standard,
            pageSize: automaticPreparationPageSize, resumable: resumable, freshSmallState: freshSmallState
        ) else {
            plog("LibrarySnapshotSync: the kept export is unreadable")
            return .failure(.snapshotPreparationFailed)
        }
        let before = run.timing.resumedFrom
        if let before {
            if smallStateMovedSinceExport {
                noteAutomaticUpload(
                    "stage reused: preparation (small state changed)",
                    event: "reused: preparation"
                )
            }
            noteAutomaticUpload(
                "resumed: preparation pass=\(before.pass) songs=\(before.songs)\(run.timing.totalSongs.map { "/\($0)" } ?? "")"
                    + " restoreMs=\(run.timing.restoreMilliseconds ?? 0)",
                event: "resumed: preparation"
            )
        } else if hadCheckpoint {
            automaticAttempt.withLock { $0.discardedKeptWork = true }
            noteAutomaticUpload(
                "stage discarded: preparation — the checkpoint does not match (export, sources, covers, lyrics or settings changed)",
                event: "discarded: preparation"
            )
        } else if smallStateMovedSinceExport {
            noteAutomaticUpload(
                "stage reused: export (small state changed)",
                event: "reused: export"
            )
        }
        let outcome = await run.run()
        noteRunTimings(run.timing)
        switch outcome {
        case .finished(nil):
            logCloudSnapshotSourceFilteringFailure(
                stage: "stagedPreparationRun",
                cloudSources: cloudSources,
                excludedSourceIDs: excluded,
                exportData: exportData
            )
            return .failure(.snapshotPreparationFailed)
        case .finished(let prepared?):
            let total = run.timing.totalWorkMilliseconds > 0 ? run.timing.totalWorkMilliseconds : run.timing.workMilliseconds
            let uploadedFingerprint = fingerprint.withCapturedCaches(from: run.finishSummary)
            let kept = writeKeptSnapshotManifest(
                prepared, fingerprint: uploadedFingerprint, baseStageKey: baseKey, exactStageKey: exactKey,
                preparationSummary: run.finishSummary, preparationMilliseconds: total
            )
            if kept {
                removeKeptExportAndPreparation()
                automaticAttempt.withLock {
                    $0.progress = true
                    $0.reachedSnapshot = true
                }
                noteAutomaticUpload(
                    "stage saved: snapshot bytes=\(prepared.data.count) songs=\(prepared.eligibleSongCount)"
                        + " ms=\(Self.milliseconds(since: run.startedAt)) preparationMs=\(total) restedMs=\(run.timing.restedMilliseconds)"
                        + " disk=\(Self.megabytes(keptUploadDiskBytes))",
                    event: "saved: snapshot"
                )
            }
            guard !Task.isCancelled else { return .failure(.cancelled) }
            noteAutomaticUploadStage(.transfer, payload: prepared)
            return .success(PreparedLibraryUpload(
                snapshot: prepared, fingerprint: uploadedFingerprint, keptFileURL: kept ? keptPayloadURL : nil
            ))
        case .stopped(_, let saved):
            let now = (run.timing.pass, run.timing.songsRead)
            let start = before ?? (1, 0)
            if saved, now.0 > start.0 || (now.0 == start.0 && now.1 > start.1) {
                automaticAttempt.withLock { $0.progress = true }
                noteAutomaticUpload(
                    "stage saved: preparation pass=\(now.0) songs=\(now.1)\(run.timing.totalSongs.map { "/\($0)" } ?? "")"
                        + " ms=\(run.timing.workMilliseconds) preparationMs=\(run.timing.totalWorkMilliseconds)"
                        + " checkpointMs=\(run.timing.checkpointMilliseconds ?? 0) disk=\(Self.megabytes(keptUploadDiskBytes))",
                    event: "saved: preparation"
                )
            }
            return .failure(.cancelled)
        }
    }

    /// 小曲库(导出不到 8 MiB,或者导出留不下):照 DL6 一口气整理,只留整理好的快照。
    private func prepareInOneGo(
        _ export: Data, cloudSources: [MusicSource], excluded: Set<String>, fingerprint: AutomaticUploadFingerprint
    ) async -> Result<PreparedLibraryUpload, AppleTVTransferFailure> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard let run = PortableSnapshotPreparationRun(
            data: export, cloudSources: cloudSources, excludedSourceIDs: excluded, assetStore: .shared,
            maximumArtworkBytes: MusicLibrary.portableArtworkBudgetBytes, limits: .standard,
            pageSize: automaticPreparationPageSize, resumable: nil
        ) else {
            logCloudSnapshotSourceFilteringFailure(
                stage: "oneGoPreparationInit",
                cloudSources: cloudSources,
                excludedSourceIDs: excluded,
                exportData: export
            )
            return .failure(.snapshotPreparationFailed)
        }
        guard case .finished(let prepared?) = await run.run() else {
            guard !Task.isCancelled else { return .failure(.cancelled) }
            logCloudSnapshotSourceFilteringFailure(
                stage: "oneGoPreparationRun",
                cloudSources: cloudSources,
                excludedSourceIDs: excluded,
                exportData: export
            )
            return .failure(.snapshotPreparationFailed)
        }
        // 整理好了先留下,再看取消:这一次就停在这里,下一次直接传留着的那份。
        let keptFileURL = keepPreparedPayload(prepared, fingerprint: fingerprint, preparationSummary: run.finishSummary)
        if keptFileURL != nil {
            automaticAttempt.withLock {
                $0.progress = true
                $0.reachedSnapshot = true
            }
        }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        noteAutomaticUploadStage(.transfer, payload: prepared)
        return .success(PreparedLibraryUpload(snapshot: prepared, fingerprint: fingerprint, keptFileURL: keptFileURL))
    }

    #if DEBUG
    /// 测试:当作在后台或前台;设成空数组之后按先后记下每一页之后要歇多少秒(只在真的要歇的场合记)。
    nonisolated(unsafe) static var isAppInBackgroundForTesting: Bool?
    nonisolated(unsafe) static var preparationRestsForTesting: [TimeInterval]?
    #endif

    /// App 在后台、又不限时间地一路整理时(空闲处理任务、放着歌退到后台),每一页之后歇够(REQ-498):几万首的整理
    /// 会把一个核心连着占满几十秒,系统在后台看到一分钟用掉 48 秒就直接结束 App。前台、用户等着的显式上传、
    /// 本来就只有二十几秒的后台时间都不歇。取消会当场叫醒,接着由页与页之间那一问停下。
    private func restBetweenPages(budget: AutomaticUploadBudget) -> @Sendable () async -> Void {
        let pacer = OSAllocatedUnfairLock(initialState: BackgroundCPUPacer())
        return { [self] in
            defer { pacer.withLock { $0.restart() } }
            guard budget.leftMilliseconds() == nil, !automaticAttempt.withLock({ $0.joinedByExplicit }),
                  await Self.isAppInBackground() else { return }
            let rest = pacer.withLock { $0.restNeeded() }
            #if DEBUG
            Self.preparationRestsForTesting?.append(rest)
            #endif
            guard rest > 0 else { return }
            try? await Task.sleep(for: .seconds(rest))
        }
    }

    @MainActor private static func isAppInBackground() -> Bool {
        #if DEBUG
        if let isAppInBackgroundForTesting { return isAppInBackgroundForTesting }
        #endif
        #if os(iOS)
        return UIApplication.shared.applicationState == .background
        #else
        return false
        #endif
    }

    /// 剩下的时间放不放得下估计要 `estimate` 毫秒的一段(显式上传加入了这一次时不看时间:用户等着真结果)。
    func verdict(_ estimate: Int?) -> AutomaticUploadTimeBudget.Verdict {
        let attempt = automaticAttempt.withLock { $0 }
        guard !attempt.joinedByExplicit else { return .go }
        return AutomaticUploadTimeBudget.verdict(estimate: estimate, left: attempt.budget.leftMilliseconds())
    }

    /// 时间不够做下一段:当场还回去(这一次结束,结束的那一行说为什么)。
    func gaveBack(
        _ reason: String, stage: AutomaticLibraryUploadPolicy.Stage
    ) -> Result<PreparedLibraryUpload, AppleTVTransferFailure> {
        automaticAttempt.withLock {
            $0.gaveBack = reason
            $0.stage = stage
        }
        return .failure(.cancelled)
    }

    private func noteRunTimings(_ timing: PortableSnapshotPreparationRun.Timing) {
        var timings = automaticUploadTimings
        if timing.pageMillisecondsMax > 0 { timings.preparationPageMilliseconds = timing.pageMillisecondsMax }
        if let finish = timing.finishMilliseconds { timings.preparationFinishMilliseconds = finish }
        if let checkpoint = timing.checkpointMilliseconds { timings.checkpointMilliseconds = checkpoint }
        if let restore = timing.restoreMilliseconds { timings.restoreMilliseconds = restore }
        if let totalSongs = timing.totalSongs {
            timings.totalSongs = totalSongs
            timings.preparationPageSize = automaticPreparationPageSize
        }
        automaticUploadTimings = timings
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }
}
