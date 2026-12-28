import Foundation
import PrimuseKit

extension RangeFetchPriority {
    /// Maps playback vs background range fetch priority onto `RequestExecutor`'s
    /// admission lane and `URLSessionTask.priority`.
    var executorPriority: RequestExecutor.Priority {
        switch self {
        case .userInitiated: .high
        case .background: .background
        }
    }
}

extension BaiduPanSource {
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, priority: .userInitiated)
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        try await withCdnURLRetry(path: path, label: "fetchRange") { cdnURL in
            plog("☁️ Baidu fetchRange got CDN URL for \(path) → \(cdnURL.host ?? "?")\(cdnURL.path.prefix(80))")
            let data = try await self.helper.rangeRequest(
                url: cdnURL, offset: offset, length: length,
                userAgent: Self.dlinkUserAgent, referer: Self.dlinkReferer,
                resourceTimeoutSeconds: 600, priority: priority, session: self.rangeSession
            )
            plog("☁️ Baidu fetchRange got \(data.count) bytes for \(path) [offset=\(offset)]")
            return data
        }
    }
}

extension DrimeSource {
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, priority: .userInitiated)
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        try await fetchRangeWithStaleURLRetry(
            path: path,
            offset: offset,
            length: length,
            priority: priority
        )
    }
}

/// 记录每个云盘 Range 请求实际复用了哪条连接、协商出什么协议。用来证实/证伪
/// "iOS 把 5 路 Range 多路复用坍缩到单条 TCP(HTTP/2 connection coalescing)"
/// —— 若真坍缩成单连接, `httpMaximumConnectionsPerHost=6` 形同虚设, 需要改走
/// 降并发方案。只对 OneDrive/SharePoint host 打日志, 避免刷屏。
final class CloudRangeConnectionMetrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let host = task.originalRequest?.url?.host ?? "?"
        guard host.contains("microsoft") || host.contains("sharepoint")
                || host.contains("1drv") || host.contains("onedrive") else { return }
        guard let t = metrics.transactionMetrics.last else { return }
        let dur = metrics.taskInterval.duration
        plog(String(format: "🔌 range conn host=%@ reused=%@ proto=%@ dur=%.2fs",
                    host,
                    t.isReusedConnection ? "Y" : "N",
                    t.networkProtocolName ?? "?",
                    dur))
    }
}
