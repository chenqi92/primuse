import Foundation

/// 自动整库上传(这台设备的曲库快照传到 iCloud 私有库,别的设备和 Apple TV 拿它恢复、跟着曲库走)什么时候做、做哪一种(DL6–DL8)。
///
/// 一次上传分三段:导出整库快照、整理(过滤、收封面)、传(CloudKit 记录)。前两段吃 CPU(5.5 万首约 9 秒 + 四五十秒),第三段是
/// 网络(一个 49 MB 的附件)。iOS 给退到后台的 App 的时间(一次约 27 秒)不够三段做完,所以(DL7 起按段,DL8 起跨日常听歌保段):
/// - 每做完一段就留在盘上(导出的那份、整理到一半的检查点、整理好的快照、交给系统在传的那次、服务器收下了的本机曲库记录);
///   导出与检查点按歌曲库修订号记,听歌、点喜欢、改歌单、写历史只改小状态,收尾时把新鲜的小状态接在前面,做过的歌与封面不重做。
/// - 歌曲行、封面或歌词真的变了而不得不丢掉留着的段从头做(或者从零开始而一次后台时间做不完),算一次「重起」(`restarted`),
///   不算做完:连着两次重起都没走到快照/交给系统时,照原来的间隔(一小时;刚读完标签十五分钟)冷却,最坏也只是每小时两段后台时间。
/// - 量出来整套导出加整理连一天内的合理退后台段数都放不下的超大曲库,不在普通退后台里白跑,留给系统空闲处理任务(`BGProcessing`)或显式同步。
/// - 只有服务器确认收下之后才记「传过的样子」;没确认的永远欠着,不会被当成传过。
public enum AutomaticLibraryUploadPolicy {
    /// 服务器答了失败、连着第二次没有进展、或者连着两次重起之后,下一次至少隔多久。
    public static let retryInterval: TimeInterval = 60 * 60
    /// 本机刚读完一批标签(别的设备等着拿这份结果省掉读文件)时的间隔。
    public static let readingProgressRetryInterval: TimeInterval = 15 * 60

    /// 一次上传走到了哪一段。
    public enum Stage: String, Sendable, Equatable {
        case export
        case preparation
        case transfer
    }

    /// 盘上留着、仍对得上曲库此刻样子的最新一段(DL7),从前往后。
    public enum KeptStage: String, Sendable, Equatable, CaseIterable {
        /// 导出的整库快照。
        case export
        /// 整理做了一部分(检查点)。
        case preparation
        /// 整理好的快照(DL6 的「留着的那份」)。
        case snapshot
        /// 本机曲库记录交给了系统的长时操作,结果还没拿到。
        case transferInSystem
        /// 本机曲库记录服务器已经收下,还差单例记录(源、电台、设备清单)与凭据。
        case deviceRecordSaved

        /// 从这一段接着做时,下一步在哪一段。
        public var nextStage: Stage {
            switch self {
            case .export, .preparation: return .preparation
            case .snapshot, .transferInSystem, .deviceRecordSaved: return .transfer
            }
        }
    }

    /// 这一次要不要上传、从哪儿做。
    public enum Decision: Equatable, Sendable {
        /// 曲库与上一次传上去的样子相同。
        case nothingOwed
        /// 从留着的那一段接着做(不再导出;到快照为止的也不再整理)。`isOwedRetry`:上一次一段都没存下就被打断了。
        case resume(from: KeptStage, isOwedRetry: Bool)
        /// 导出、整理再传。`isOwedRetry`:上一次一段都没存下就被打断,欠着的那一次(不看间隔)。
        case export(isOwedRetry: Bool)
        /// 等到 `until` 再接着做(服务器答过失败、连着两次没有进展、或者连着两次丢段重起)。
        case waitForRetry(until: Date)
        /// 上一次导出开始得太近,到 `until` 之前不再导出。
        case waitForExport(until: Date)
        /// 量出来靠普通退后台一天也做不完(留给空闲任务或显式上传)。
        case infeasibleInBackground(reason: String)
    }

    /// 做决定要的事实,都是盘上记着的。
    public struct State: Equatable, Sendable {
        /// 曲库此刻的样子与上一次服务器确认收下的那份相同。
        public var matchesLastUpload: Bool
        /// 留着的、对得上曲库此刻样子的最新一段;nil:没有(或者都对不上了)。
        public var keptStage: KeptStage?
        /// 到这个时刻之前不再自动重试(服务器答过失败、连着两次没有进展、或者连着两次重起冷却)。
        public var retryNotBefore: Date?
        /// 上一次导出开始的时刻(原来的「上一次尝试」)。
        public var lastExportStartedAt: Date?
        /// 连着几次一段都没存下就结束了(被打断或者时间不够)。
        public var attemptsWithoutProgress: Int
        /// 这一轮还没做出快照之前,连着几次从头起或丢掉旧段重起(DL8)。
        public var consecutiveRestarts: Int
        /// 最近一次重起的时刻(隔了一个完整间隔之后再做不算连着重起)。
        public var lastRestartAt: Date?
        /// 本机读完了一批标签,还没传成功过。
        public var readingProgressPending: Bool
        /// 普通退后台下量出来做不完的理由(前台、macOS、系统空闲任务传 nil)。
        public var backgroundInfeasibleReason: String?

        public init(
            matchesLastUpload: Bool,
            keptStage: KeptStage? = nil,
            retryNotBefore: Date? = nil,
            lastExportStartedAt: Date? = nil,
            attemptsWithoutProgress: Int = 0,
            consecutiveRestarts: Int = 0,
            lastRestartAt: Date? = nil,
            readingProgressPending: Bool = false,
            backgroundInfeasibleReason: String? = nil
        ) {
            self.matchesLastUpload = matchesLastUpload
            self.keptStage = keptStage
            self.retryNotBefore = retryNotBefore
            self.lastExportStartedAt = lastExportStartedAt
            self.attemptsWithoutProgress = attemptsWithoutProgress
            self.consecutiveRestarts = consecutiveRestarts
            self.lastRestartAt = lastRestartAt
            self.readingProgressPending = readingProgressPending
            self.backgroundInfeasibleReason = backgroundInfeasibleReason
        }

        public var interval: TimeInterval {
            readingProgressPending ? AutomaticLibraryUploadPolicy.readingProgressRetryInterval
                : AutomaticLibraryUploadPolicy.retryInterval
        }
    }

    public static func decide(_ state: State, now: Date) -> Decision {
        guard !state.matchesLastUpload else { return .nothingOwed }
        if let reason = state.backgroundInfeasibleReason, state.keptStage?.nextStage != .transfer {
            return .infeasibleInBackground(reason: reason)
        }
        // 远超一个间隔(两倍以上)的「之后」是时钟往回拨过,不让它把重试无限期压住(与导出的间隔同一个用意)。
        // 记下的时刻是结束那一刻加一个间隔,比做决定用的 `now` 稍晚一点也照样等;连着两次重起后哪怕没有留着的段也等。
        if let notBefore = state.retryNotBefore, now < notBefore,
           notBefore.timeIntervalSince(now) <= 2 * state.interval {
            return .waitForRetry(until: notBefore)
        }
        if let kept = state.keptStage {
            return .resume(from: kept, isOwedRetry: state.attemptsWithoutProgress == 1)
        }
        if state.attemptsWithoutProgress == 1 { return .export(isOwedRetry: true) }
        guard AutomaticMaintenanceCadencePolicy.isDue(
            lastCompletedAt: state.lastExportStartedAt, now: now, minimumInterval: state.interval
        ) else {
            return .waitForExport(until: (state.lastExportStartedAt ?? now).addingTimeInterval(state.interval))
        }
        return .export(isOwedRetry: false)
    }

    /// 一次上传怎么结束的。
    public enum End: Equatable, Sendable {
        case succeeded
        /// 停下了:回到前台、后台时间到期、系统取消了还没做完的网络操作,或者剩下的时间做不完下一段、主动还回去。
        /// `stage`:停在哪一段(nil:还没开始导出)。`progress`:这一次存下了至少一段(导出、检查点前进了、快照、交给了系统)。
        case stopped(stage: Stage?, progress: Bool)
        /// 本机曲库记录交给了系统的长时操作,App 不必醒着等;结果下次接上时拿(算进展)。
        case handedOver
        /// 没做成。`keepsStages`:服务器答了失败,留着的那一段下次再用(按间隔);false:导出答不了、太大、整理失败 ——
        /// 留着的整理一并丢掉(再用也是同样的结果),按导出的间隔重来。
        case failed(stage: Stage?, keepsStages: Bool)
    }

    /// 结束之后盘上要记的。
    public struct Bookkeeping: Equatable, Sendable {
        /// 记下「传过的样子」、删掉留着的一切(只在服务器确认之后)。
        public var recordsUpload = false
        /// 之后连着几次没有进展。
        public var attemptsWithoutProgress = 0
        /// 之后连着几次重起(DL8)。
        public var consecutiveRestarts = 0
        public var lastRestartAt: Date?
        /// 到这个时刻之前不再接着做;nil:不限。
        public var retryNotBefore: Date?
        /// 丢掉留着的导出与整理(本地失败:再用也是同样的结果)。
        public var discardsKeptStages = false

        public init(
            recordsUpload: Bool = false, attemptsWithoutProgress: Int = 0,
            consecutiveRestarts: Int = 0, lastRestartAt: Date? = nil,
            retryNotBefore: Date? = nil, discardsKeptStages: Bool = false
        ) {
            self.recordsUpload = recordsUpload
            self.attemptsWithoutProgress = attemptsWithoutProgress
            self.consecutiveRestarts = consecutiveRestarts
            self.lastRestartAt = lastRestartAt
            self.retryNotBefore = retryNotBefore
            self.discardsKeptStages = discardsKeptStages
        }
    }

    /// `attemptsWithoutProgress`:这一次之前连着几次没有进展。`restarted`:这一次丢掉了不匹配的旧段重来,或者没留着的段从零开始
    /// 却没在一次时间里走到快照/传输(DL8)。`cooldownServed`:这一次开始前已经等完了上一轮 `retryNotBefore` 冷却。
    public static func bookkeeping(
        after end: End,
        attemptsWithoutProgress: Int,
        consecutiveRestarts: Int = 0,
        lastRestartAt: Date? = nil,
        restarted: Bool = false,
        cooldownServed: Bool = false,
        hasKeptStage: Bool,
        interval: TimeInterval,
        now: Date
    ) -> Bookkeeping {
        let withinWindow = lastRestartAt.map { now.timeIntervalSince($0) < interval && $0.timeIntervalSinceReferenceDate <= now.addingTimeInterval(60).timeIntervalSinceReferenceDate } ?? true
        let priorRestarts = (cooldownServed || !withinWindow) ? 0 : consecutiveRestarts
        switch end {
        case .succeeded:
            return Bookkeeping(recordsUpload: true)
        case .handedOver:
            return Bookkeeping()
        case .stopped(let stage, true):
            // 已经整理出快照进入传输段:导出与整理都做完了,重起计数归零。
            if stage == .transfer {
                return Bookkeeping()
            }
            guard restarted else {
                // 顺着留着的段往前推了一截(没丢旧活):保持本轮已有的重起次数,不冷却。
                return Bookkeeping(consecutiveRestarts: priorRestarts, lastRestartAt: priorRestarts > 0 ? lastRestartAt : nil)
            }
            let restarts = priorRestarts + 1
            return Bookkeeping(
                consecutiveRestarts: restarts,
                lastRestartAt: now,
                retryNotBefore: restarts >= 2 && hasKeptStage ? now.addingTimeInterval(interval) : nil
            )
        case .stopped(_, false):
            let count = attemptsWithoutProgress + 1
            let restarts = restarted ? priorRestarts + 1 : priorRestarts
            let restartTimestamp = restarted ? now : (priorRestarts > 0 ? lastRestartAt : nil)
            return Bookkeeping(
                attemptsWithoutProgress: count,
                consecutiveRestarts: restarts,
                lastRestartAt: restartTimestamp,
                retryNotBefore: (count >= 2 || restarts >= 2) && hasKeptStage ? now.addingTimeInterval(interval) : nil
            )
        case .failed(_, true):
            return Bookkeeping(retryNotBefore: hasKeptStage ? now.addingTimeInterval(interval) : nil)
        case .failed(_, false):
            return Bookkeeping(discardsKeptStages: true)
        }
    }
}
