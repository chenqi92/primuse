import Foundation

/// 自动整库上传(这台设备的曲库快照传到 iCloud 私有库,别的设备和 Apple TV 拿它恢复、跟着曲库走)什么时候做、做哪一种(DL6)。
///
/// 一次上传分三段:导出整库快照、整理(过滤、收封面)、传(CloudKit 记录)。前两段吃 CPU(5.5 万首约 9 秒 + 几秒),第三段是
/// 网络(一个 49 MB 的附件)。iOS 给退到后台的 App 的时间不够三段做完,所以:
/// - 整理好的那份留在盘上(「留着的那份」),记下它对应的曲库样子;曲库没变时下一次直接传它,不再导出、整理。
/// - 被打断(回到前台、后台时间到期、挂起后系统取消)不算一次失败:下一个时机就再试一次,不等一小时。同一段连着第二次被打断
///   才按原来的间隔等,免得每次进后台都白导一遍 49 MB(或者在蜂窝网络上一遍遍重传)。
/// - 服务器答了失败(断网、冲突、配置没部署)照原来的间隔等(一小时;本机刚读完一批标签、有别的设备等着用时十五分钟),
///   免得 iCloud 出故障时每次场景切换都重做一遍。
/// - 只有服务器确认收下之后才记「传过的样子」;没确认的永远欠着,不会被当成传过。
public enum AutomaticLibraryUploadPolicy {
    /// 服务器答了失败、或者连着第二次被打断之后,下一次至少隔多久。
    public static let retryInterval: TimeInterval = 60 * 60
    /// 本机刚读完一批标签(别的设备等着拿这份结果省掉读文件)时的间隔。
    public static let readingProgressRetryInterval: TimeInterval = 15 * 60

    /// 一次上传走到了哪一段。
    public enum Stage: String, Sendable, Equatable {
        case export
        case preparation
        case transfer
    }

    /// 这一次要不要上传、上传哪一种。
    public enum Decision: Equatable, Sendable {
        /// 曲库与上一次传上去的样子相同。
        case nothingOwed
        /// 传留着的那份(不导出、不整理)。`isOwedRetry`:这是被打断之后欠着的那一次。
        case uploadKeptPayload(isOwedRetry: Bool)
        /// 导出、整理再传。`isOwedRetry`:这是被打断之后欠着的那一次(不看间隔)。
        case export(isOwedRetry: Bool)
        /// 留着的那份传失败过,到 `until` 之前不再试。
        case waitForKeptPayloadRetry(until: Date)
        /// 上一次导出开始得太近,到 `until` 之前不再导出。
        case waitForExport(until: Date)
    }

    /// 做决定要的事实,都是盘上记着的。
    public struct State: Equatable, Sendable {
        /// 曲库此刻的样子与上一次服务器确认收下的那份相同。
        public var matchesLastUpload: Bool
        /// 留着一份整理好的、对应曲库此刻样子的快照。
        public var hasMatchingKeptPayload: Bool
        /// 留着的那份被打断过一次,欠着一次马上重传。
        public var keptPayloadRetryIsOwed: Bool
        /// 留着的那份到这个时刻之前不再传(服务器答过失败,或者连着两次被打断)。
        public var keptPayloadRetryNotBefore: Date?
        /// 上一次导出开始的时刻(原来的「上一次尝试」)。
        public var lastExportStartedAt: Date?
        /// 上一次导出或整理被打断,欠着一次马上重新导出。
        public var exportRetryIsOwed: Bool
        /// 本机读完了一批标签,还没传成功过。
        public var readingProgressPending: Bool

        public init(
            matchesLastUpload: Bool,
            hasMatchingKeptPayload: Bool = false,
            keptPayloadRetryIsOwed: Bool = false,
            keptPayloadRetryNotBefore: Date? = nil,
            lastExportStartedAt: Date? = nil,
            exportRetryIsOwed: Bool = false,
            readingProgressPending: Bool = false
        ) {
            self.matchesLastUpload = matchesLastUpload
            self.hasMatchingKeptPayload = hasMatchingKeptPayload
            self.keptPayloadRetryIsOwed = keptPayloadRetryIsOwed
            self.keptPayloadRetryNotBefore = keptPayloadRetryNotBefore
            self.lastExportStartedAt = lastExportStartedAt
            self.exportRetryIsOwed = exportRetryIsOwed
            self.readingProgressPending = readingProgressPending
        }

        public var interval: TimeInterval {
            readingProgressPending ? AutomaticLibraryUploadPolicy.readingProgressRetryInterval
                : AutomaticLibraryUploadPolicy.retryInterval
        }
    }

    public static func decide(_ state: State, now: Date) -> Decision {
        guard !state.matchesLastUpload else { return .nothingOwed }
        if state.hasMatchingKeptPayload {
            if state.keptPayloadRetryIsOwed { return .uploadKeptPayload(isOwedRetry: true) }
            // 远超一个间隔(两倍以上)的「之后」是时钟往回拨过,不让它把重传无限期压住(与导出的间隔同一个用意)。
            // 记下的时刻是结束那一刻加一个间隔,比做决定用的 `now` 稍晚一点也照样等。
            if let notBefore = state.keptPayloadRetryNotBefore, now < notBefore,
               notBefore.timeIntervalSince(now) <= 2 * state.interval {
                return .waitForKeptPayloadRetry(until: notBefore)
            }
            return .uploadKeptPayload(isOwedRetry: false)
        }
        if state.exportRetryIsOwed { return .export(isOwedRetry: true) }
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
        /// 被打断:回到前台、后台时间到期、系统取消了还没做完的网络操作。`stage`:停在哪一段(nil:还没开始导出)。
        case cancelled(stage: Stage?)
        /// 没做成:导出答不了、太大、整理失败、服务器答了失败。
        case failed(stage: Stage?)
    }

    /// 结束之后盘上要记的。
    public struct Bookkeeping: Equatable, Sendable {
        /// 记下「传过的样子」、删掉留着的那份(只在服务器确认之后)。
        public var recordsUpload = false
        /// 留着的那份(如果有)欠着一次马上重传。
        public var keptPayloadRetryIsOwed = false
        /// 留着的那份到这个时刻之前不再传;nil:不限。
        public var keptPayloadRetryNotBefore: Date?
        /// 欠着一次马上重新导出。
        public var exportRetryIsOwed = false

        public init(
            recordsUpload: Bool = false, keptPayloadRetryIsOwed: Bool = false,
            keptPayloadRetryNotBefore: Date? = nil, exportRetryIsOwed: Bool = false
        ) {
            self.recordsUpload = recordsUpload
            self.keptPayloadRetryIsOwed = keptPayloadRetryIsOwed
            self.keptPayloadRetryNotBefore = keptPayloadRetryNotBefore
            self.exportRetryIsOwed = exportRetryIsOwed
        }
    }

    /// `wasOwedRetry`:这一次本身就是被打断之后欠着的那一次。`hasKeptPayload`:结束时盘上留着一份整理好的。
    public static func bookkeeping(
        after end: End, wasOwedRetry: Bool, hasKeptPayload: Bool, interval: TimeInterval, now: Date
    ) -> Bookkeeping {
        switch end {
        case .succeeded:
            return Bookkeeping(recordsUpload: true)
        case .cancelled where !wasOwedRetry:
            // 第一次被打断:下一个时机再试。整理好了就传留着的那份,没整理完就重新导出。
            return hasKeptPayload ? Bookkeeping(keptPayloadRetryIsOwed: true) : Bookkeeping(exportRetryIsOwed: true)
        case .cancelled, .failed:
            // 服务器答了失败、或者欠着的那一次又被打断:按间隔等。导出的间隔从导出开始那一刻算(已经记下了)。
            return Bookkeeping(keptPayloadRetryNotBefore: hasKeptPayload ? now.addingTimeInterval(interval) : nil)
        }
    }
}
