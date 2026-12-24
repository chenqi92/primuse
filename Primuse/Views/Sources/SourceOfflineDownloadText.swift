import Foundation
import PrimuseKit

/// 整源下载进度条要画的几个数。
struct SourceCacheProgressState {
    let completedCount: Int
    let failedCount: Int
    let totalCount: Int
    let downloadedKnownBytes: Int64
    let remainingKnownBytes: Int64
    let unknownCount: Int
    let fraction: Double?

    /// 整源缓存这一轮的计数(见 `OfflineSourceCacheTally`):进度条和「N/M」同一个口径。
    init(tally: OfflineSourceCacheTally, inFlightBytes: Int64) {
        completedCount = tally.completedCount
        failedCount = tally.failedCount
        totalCount = tally.totalCount
        downloadedKnownBytes = tally.downloadedBytes(inFlightBytes: inFlightBytes)
        remainingKnownBytes = tally.remainingBytes(inFlightBytes: inFlightBytes)
        unknownCount = tally.unknownCount
        fraction = tally.fraction(inFlightBytes: inFlightBytes)
    }

    init(
        handledCount: Int,
        completedCount: Int,
        failedCount: Int,
        totalCount: Int,
        downloadedKnownBytes: Int64,
        estimatedKnownBytes: Int64,
        unknownCount: Int
    ) {
        self.completedCount = completedCount
        self.failedCount = failedCount
        self.totalCount = totalCount
        self.downloadedKnownBytes = downloadedKnownBytes
        remainingKnownBytes = max(0, estimatedKnownBytes - downloadedKnownBytes)
        self.unknownCount = unknownCount
        if estimatedKnownBytes > 0 {
            fraction = min(1, max(0, Double(downloadedKnownBytes) / Double(estimatedKnownBytes)))
        } else if totalCount > 0 {
            fraction = min(1, max(0, Double(handledCount) / Double(totalCount)))
        } else {
            fraction = nil
        }
    }
}

/// 整源下载确认框、结束提示和进度行里的话。
enum SourceOfflineDownloadText {
    @MainActor
    static func progressMessage(for progress: SourceCacheProgressState) -> String {
        // 断网时这一批停在原地等网络回来(见 `SourceManager.downloadForOfflineBatch`)。
        let network = NetworkMonitor.shared
        if network.hasDeterminedPath, !network.isReachable {
            return String(localized: "source_cache_waiting_network")
        }
        let downloadedSize = sizeDescription(knownBytes: progress.downloadedKnownBytes, unknownCount: 0)
        let remainingSize = sizeDescription(knownBytes: progress.remainingKnownBytes, unknownCount: progress.unknownCount)
        if progress.failedCount > 0 {
            return String(
                format: String(localized: "source_cache_progress_with_failed_format"),
                downloadedSize,
                remainingSize,
                progress.failedCount
            )
        }
        return String(
            format: String(localized: "source_cache_progress_format"),
            downloadedSize,
            remainingSize
        )
    }

    static func confirmationMessage(for request: SourceOfflineDownloadRequest) -> String {
        let size = sizeDescription(
            knownBytes: request.estimate.knownBytes,
            unknownCount: request.estimate.unknownCount
        )

        if request.estimate.alreadyCachedCount > 0 {
            return String(
                format: String(localized: "source_cache_all_message_with_cached_format"),
                request.source.name,
                request.estimate.totalCount,
                size,
                request.estimate.alreadyCachedCount
            )
        }

        return String(
            format: String(localized: "source_cache_all_message_format"),
            request.source.name,
            request.estimate.totalCount,
            size
        )
    }

    static func completionTitle(for result: OfflineDownloadBatchResult) -> String {
        if result.succeeded {
            return String(localized: "source_cache_success_title")
        }
        if result.stopReason != nil {
            return String(localized: "source_cache_stopped_title")
        }
        if result.completedCount == 0 {
            return String(localized: "source_cache_failed_title")
        }
        return String(localized: "source_cache_partial_title")
    }

    static func completionMessage(for completion: SourceOfflineDownloadCompletion) -> String {
        let result = completion.result
        let size = sizeDescription(knownBytes: result.byteCount, unknownCount: 0)
        if result.succeeded {
            return String(
                format: String(localized: "source_cache_success_message_format"),
                completion.sourceName,
                result.completedCount,
                result.requestedCount,
                size
            )
        }

        if let stopReason = result.stopReason {
            let format = switch stopReason {
            case .insufficientStorage: String(localized: "source_cache_stopped_storage_format")
            case .networkUnavailable: String(localized: "source_cache_stopped_network_format")
            case .sourceUnreachable: String(localized: "source_cache_stopped_unreachable_format")
            case .sourceAuthentication: String(localized: "source_cache_stopped_auth_format")
            }
            return String(
                format: format,
                completion.sourceName,
                result.completedCount,
                result.requestedCount,
                size
            )
        }

        let message = String(
            format: String(localized: "source_cache_partial_message_format"),
            completion.sourceName,
            result.completedCount,
            result.requestedCount,
            result.failedCount,
            size
        )
        guard let reasons = failureReasons(result.failureCounts) else { return message }
        return message + "\n" + reasons
    }

    /// 「失败原因：3 首连不上或超时、1 首服务器报错或文件已不在。」没有失败时为 nil。
    static func failureReasons(_ counts: [OfflineBatchFailureCategory: Int]) -> String? {
        let parts: [String] = OfflineBatchFailureCategory.allCases.compactMap { category in
            guard let count = counts[category], count > 0 else { return nil }
            let format = switch category {
            case .connectivity: String(localized: "source_cache_failure_connectivity_format")
            case .authentication: String(localized: "source_cache_failure_auth_format")
            case .accessDenied: String(localized: "source_cache_failure_denied_format")
            case .storage: String(localized: "source_cache_failure_storage_format")
            case .other: String(localized: "source_cache_failure_other_format")
            }
            return String(format: format, count)
        }
        guard !parts.isEmpty else { return nil }
        let joined = ListFormatter.localizedString(byJoining: parts)
        return String(format: String(localized: "source_cache_failure_reasons_format"), joined)
    }

    static func sizeDescription(knownBytes: Int64, unknownCount: Int) -> String {
        let knownSize = ByteCountFormatter.string(fromByteCount: knownBytes, countStyle: .file)
        if knownBytes <= 0, unknownCount > 0 {
            return String(
                format: String(localized: "source_cache_size_unknown_only_format"),
                unknownCount
            )
        }
        if unknownCount > 0 {
            return String(
                format: String(localized: "source_cache_size_known_plus_unknown_format"),
                knownSize,
                unknownCount
            )
        }
        return knownSize
    }
}
