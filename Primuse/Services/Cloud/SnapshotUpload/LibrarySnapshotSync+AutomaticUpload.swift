import Foundation
import PrimuseKit

/// 正在做的那次自动整库上传(进程内,`LibrarySnapshotSync.automaticAttempt`)。
struct AutomaticLibraryUploadAttempt: Sendable {
    /// 谁发起的(场景切换、读完标签……);nil:此刻没有自动上传在做。
    var trigger: String?
    var usesKeptPayload = false
    var stage: AutomaticLibraryUploadPolicy.Stage?
    /// 回到前台、后台时间到期:为什么取消的(写进结束的那一行)。
    var cancelReason: String?
    var payloadBytes = 0
    var songCount = 0
    /// 「传着,不取消」那一行记过了(`.inactive` 与 `.active` 各叫一次取消,只记一行)。
    var continuationNoted = false
}

// MARK: - Automatic upload: decision, attempt, one line per end (DL6)

/// 真机第 7 轮:整库快照导出之后进程 0.6 秒就挂起了,之后既没有「传成功」也没有「传失败」—— 回到前台时 `.inactive` 取消了
/// 正在整理的那次,取消的那条路不记日志;下一次要等一小时再整份导出。现在:要不要传、传哪一份由
/// `AutomaticLibraryUploadPolicy` 定(留着的那份、被打断的欠一次、服务器失败按间隔等),每一种结束都记一行
/// `☁️ automatic library upload …`,只在服务器确认之后记「传过的样子」。
extension LibrarySnapshotSync {
    #if DEBUG
    /// 测试:设成空数组之后按先后记下自动上传的每一步(`skipped: …`、`started: kept|export`、`done: …`、
    /// `cancelled: <段>`、`failed: <段>`、`continues: transfer`);nil 时不记。
    nonisolated(unsafe) static var automaticUploadEventsForTesting: [String]?
    #endif

    /// 一行 `☁️ automatic library upload <message>`(测试里同时记一笔)。
    func noteAutomaticUpload(_ message: String, event: String) {
        plog("☁️ automatic library upload \(message)")
        #if DEBUG
        Self.automaticUploadEventsForTesting?.append(event)
        #endif
    }

    /// 决定要用的盘上事实,外加留着的那份的清单。
    struct AutomaticUploadFacts {
        var state: AutomaticLibraryUploadPolicy.State
        var manifest: KeptLibraryUploadManifest?
    }

    func automaticUploadFacts() -> AutomaticUploadFacts {
        let defaults = automaticUploadDefaults
        let current = automaticUploadFingerprint()
        let manifest = keptUploadManifest()
        let keyMatches = current.map { manifest?.key == keptUploadKey(for: $0) } ?? false
        return AutomaticUploadFacts(
            state: AutomaticLibraryUploadPolicy.State(
                // 没有本地快照文件时没有可传的(与以前的 `hasPendingAutomaticUpload` 相同)。
                matchesLastUpload: current == nil || lastUploadedFingerprint() == current,
                hasMatchingKeptPayload: keyMatches,
                keptPayloadRetryIsOwed: keyMatches && manifest?.retryIsOwed == true,
                keptPayloadRetryNotBefore: keyMatches ? manifest?.retryNotBefore : nil,
                lastExportStartedAt: defaults.object(forKey: Self.automaticUploadLastAttemptKey) as? Date,
                exportRetryIsOwed: defaults.bool(forKey: Self.automaticUploadExportRetryOwedKey),
                readingProgressPending: defaults.bool(forKey: Self.readingProgressPendingKey)
            ),
            manifest: manifest
        )
    }

    func hasPendingAutomaticUpload() -> Bool {
        !automaticUploadFacts().state.matchesLastUpload
    }

    /// Automatic lifecycle retries are intentionally rate-limited. A CloudKit
    /// outage must not make every foreground/background transition rebuild and
    /// recompress the complete library. Explicit user-triggered uploads still
    /// call `uploadNowResult()` directly and bypass this cadence.
    /// DL6:被打断的那一次(回到前台、后台时间到期)欠着、下一个时机就做;曲库没变时传留着的那份,不再整份导出。
    func shouldAttemptAutomaticUpload(now: Date = Date()) -> Bool {
        switch AutomaticLibraryUploadPolicy.decide(automaticUploadFacts().state, now: now) {
        case .uploadKeptPayload, .export: return true
        case .nothingOwed, .waitForExport, .waitForKeptPayloadRetry: return false
        }
    }

    /// 此刻有一次自动上传在做(还没结束)。再退到后台时为它要后台时间。
    var hasAutomaticUploadInFlight: Bool {
        automaticAttempt.withLock { $0.trigger != nil }
    }

    /// 这台设备刚读完一批标签(一次扫描或一轮补读收尾)。同账号的别的 iPhone / iPad /
    /// Mac 会拿这份结果省掉自己读文件,所以下一次成功上传之前,自动上传的间隔从一小时
    /// 缩到十五分钟。
    func noteLibraryReadingProgress() {
        automaticUploadDefaults.set(true, forKey: Self.readingProgressPendingKey)
    }

    /// 场景收尾什么都不排时记一行为什么(以前这里不说话,真机日志看不出是没变、没到点还是没排上)。
    func noteAutomaticUploadSkipped(trigger: String, now: Date = Date()) {
        let facts = automaticUploadFacts()
        noteAutomaticUploadSkipped(AutomaticLibraryUploadPolicy.decide(facts.state, now: now), trigger: trigger, now: now)
    }

    private func noteAutomaticUploadSkipped(
        _ decision: AutomaticLibraryUploadPolicy.Decision, trigger: String, now: Date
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
        case .waitForKeptPayloadRetry(let until):
            noteAutomaticUpload(
                "skipped: the kept snapshot is sent again in \(Self.minutes(until.timeIntervalSince(now))) min"
                    + " (the last transfer failed) trigger=\(trigger)",
                event: "skipped: kept payload retry later"
            )
        case .uploadKeptPayload, .export:
            break
        }
    }

    /// 自动上传的入口(场景切换、读完标签)。要不要传、传哪一份、结束之后记什么,见类型说明。
    @discardableResult
    func uploadAutomaticallyIfNeeded(now: Date = Date(), trigger: String = "lifecycle") async -> Bool {
        // 先占住「正在做」再看盘上的事实:另一个时机的自动上传正在做(场景切换和读完标签同时到,或者上一次还在传)时
        // 什么都不动 —— 它可能正拿留着的那份当附件在传 —— 等它做完,结束的那一行由它记。
        let began = automaticAttempt.withLock { attempt -> Bool in
            guard attempt.trigger == nil else { return false }
            attempt = AutomaticLibraryUploadAttempt(trigger: trigger)
            return true
        }
        guard began else {
            noteAutomaticUpload("joined: one is already in progress trigger=\(trigger)", event: "joined")
            // 等它做完(再退到后台时要来的后台时间撑的就是它);不另起一次。
            while hasAutomaticUploadInFlight, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
            }
            return false
        }
        let facts = automaticUploadFacts()
        let decision = AutomaticLibraryUploadPolicy.decide(facts.state, now: now)
        let usesKeptPayload: Bool
        let isOwedRetry: Bool
        switch decision {
        case .uploadKeptPayload(let owed):
            usesKeptPayload = true
            isOwedRetry = owed
            updateKeptManifest { $0.retryIsOwed = false }
        case .export(let owed):
            usesKeptPayload = false
            isOwedRetry = owed
            // 留着的那份是曲库别的样子时的:不用了。
            if facts.manifest != nil { removeKeptPayload() }
            automaticUploadDefaults.set(now, forKey: Self.automaticUploadLastAttemptKey)
            automaticUploadDefaults.removeObject(forKey: Self.automaticUploadExportRetryOwedKey)
        case .nothingOwed, .waitForExport, .waitForKeptPayloadRetry:
            if case .nothingOwed = decision, facts.manifest != nil { removeKeptPayload() }
            automaticAttempt.withLock { $0 = AutomaticLibraryUploadAttempt() }
            noteAutomaticUploadSkipped(decision, trigger: trigger, now: now)
            return false
        }
        automaticAttempt.withLock { $0.usesKeptPayload = usesKeptPayload }
        let payload = usesKeptPayload ? "kept" : "export"
        noteAutomaticUpload(
            "started trigger=\(trigger) payload=\(payload)\(isOwedRetry ? " retry=owed" : "")", event: "started: \(payload)"
        )
        let started = ContinuousClock.now
        let result = await uploadNowResult(owner: .automatic)
        let attempt = automaticAttempt.withLock { attempt -> AutomaticLibraryUploadAttempt in
            defer { attempt = AutomaticLibraryUploadAttempt() }
            return attempt
        }
        let end: AutomaticLibraryUploadPolicy.End
        switch result {
        case .success: end = .succeeded
        case .failure(.cancelled): end = .cancelled(stage: attempt.stage)
        case .failure: end = .failed(stage: attempt.stage)
        }
        let manifest = keptUploadManifest()
        let bookkeeping = AutomaticLibraryUploadPolicy.bookkeeping(
            after: end, wasOwedRetry: isOwedRetry, hasKeptPayload: manifest != nil,
            interval: facts.state.interval, now: Date()
        )
        if bookkeeping.exportRetryIsOwed {
            automaticUploadDefaults.set(true, forKey: Self.automaticUploadExportRetryOwedKey)
        }
        if manifest != nil, !bookkeeping.recordsUpload {
            updateKeptManifest {
                $0.retryIsOwed = bookkeeping.keptPayloadRetryIsOwed
                $0.retryNotBefore = bookkeeping.keptPayloadRetryNotBefore
            }
        }
        noteAutomaticUploadEnd(
            end, result: result, attempt: attempt, bookkeeping: bookkeeping, interval: facts.state.interval,
            elapsed: ContinuousClock.now - started
        )
        if case .success = result { return true }
        return false
    }

    /// 结束的那一行:做成了(多少首、多少字节、多久)、被打断了(为什么、停在哪一段、下一次什么时候)、没做成(哪一段、原因码)。
    private func noteAutomaticUploadEnd(
        _ end: AutomaticLibraryUploadPolicy.End, result: Result<Void, AppleTVTransferFailure>,
        attempt: AutomaticLibraryUploadAttempt, bookkeeping: AutomaticLibraryUploadPolicy.Bookkeeping,
        interval: TimeInterval, elapsed: Duration
    ) {
        let trigger = attempt.trigger ?? "?"
        let payload = attempt.usesKeptPayload ? "kept" : "export"
        let ms = Int(elapsed / .milliseconds(1))
        let stage = attempt.stage?.rawValue ?? "waiting"
        let next: String
        if bookkeeping.keptPayloadRetryIsOwed {
            next = "retry owed at the next opportunity with the kept snapshot"
        } else if bookkeeping.exportRetryIsOwed {
            next = "retry owed at the next opportunity (a new export)"
        } else if let notBefore = bookkeeping.keptPayloadRetryNotBefore {
            next = "the kept snapshot is sent again in \(Self.minutes(notBefore.timeIntervalSinceNow)) min"
        } else {
            let last = automaticUploadDefaults.object(forKey: Self.automaticUploadLastAttemptKey) as? Date
            let wait = last.map { $0.addingTimeInterval(interval).timeIntervalSinceNow } ?? 0
            next = "the next export in \(Self.minutes(max(0, wait))) min"
        }
        switch (end, result) {
        case (.succeeded, _):
            noteAutomaticUpload(
                "done trigger=\(trigger) payload=\(payload) songs=\(attempt.songCount) bytes=\(attempt.payloadBytes) ms=\(ms)",
                event: "done: \(payload)"
            )
        case (.cancelled, _):
            noteAutomaticUpload(
                "cancelled: \(attempt.cancelReason ?? "the system cancelled it") stage=\(stage) trigger=\(trigger)"
                    + " payload=\(payload) ms=\(ms); \(next)",
                event: "cancelled: \(stage)"
            )
        case (.failed, .failure(let failure)):
            noteAutomaticUpload(
                "failed: \(failure.diagnosticCode) stage=\(stage) trigger=\(trigger) payload=\(payload) ms=\(ms); \(next)",
                event: "failed: \(stage)"
            )
        case (.failed, .success):
            break
        }
    }

    /// 进入下一段(只记自动上传的;显式上传不看这个)。进入「传」时记下这份的大小与歌数,结束的那一行用。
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

    /// 回到前台或后台时间到期时这次自动上传要不要取消:导出、整理照原来的做法停下(不让 CPU 活漏进场景切换);
    /// 已经在传的那次不取消 —— 只剩网络,回到前台照样传完,到期时进程挂起、回来接着等结果。false 时记一行。
    func automaticUploadMayBeCancelled(reason: String) -> Bool {
        let (stage, firstNote) = automaticAttempt.withLock { attempt -> (AutomaticLibraryUploadPolicy.Stage?, Bool) in
            guard attempt.trigger != nil else { return (nil, false) }
            guard attempt.stage == .transfer else {
                // 先到的理由算数:到期取消之后,回来时的 `.inactive` 再叫一次,不把「到期」改写成「回到前台」。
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
