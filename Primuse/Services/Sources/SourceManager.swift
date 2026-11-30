import CryptoKit
import Darwin
import Foundation
import Network
import NIOCore
import PrimuseKit
#if canImport(UIKit)
import UIKit
#endif

@MainActor
enum SourceCacheReclamationQueue {
    private static var tail: Task<Void, Never>?

    /// 排在同一条串行队列里。`priority` 默认是 `.utility`:用户删除、停用音乐源之后的回收用它。
    /// 后台优先级(`.background`)的磁盘操作会被系统限速,低电量模式下还会整个暂停,
    /// 用户删了源、空间却迟迟不还。目录在入队前已经改名挪出命名空间,优先级只决定空间
    /// 什么时候释放,不影响正确性;让路给播放靠的是 `CacheCleanupPacer` 的分批与停顿,
    /// 不靠优先级。启动时的例行整理仍然传 `.background`。
    /// 高优先级的任务排在低优先级的后面时,等待会把前面那个提上来,先后顺序不变。
    static func enqueue(
        priority: TaskPriority = .utility,
        _ work: @escaping @Sendable () async -> Void
    ) {
        let previous = tail
        tail = Task.detached(priority: priority) {
            await previous?.value
            await work()
        }
    }
}

extension SourceFileDeletionFailureReason {
    nonisolated static func classify(_ error: Error, depth: Int = 0) -> Self {
        if case EmbeddedMetadataCoordinatedWritebackError.accessDenied(_, _, let reason) = error {
            return classify(reason, depth: depth)
        }
        if let refusal = error as? MusicServerDeletionError {
            return refusal.deletionFailureReason
        }
        if let gatewayError = error as? FnConnectGatewayError {
            switch gatewayError {
            case .missingCredential, .accessCodeRequired, .accessCodeRejected,
                 .authenticationFailed, .ipBanned, .twoFactorRequired,
                 .twoFactorSetupRequired, .invalidTwoFactorCode:
                return .authenticationRequired
            case .entryTokenUnavailable, .invalidResponse, .unreachable:
                return .unavailable
            }
        }
        switch error {
        case SourceFileMutationError.permissionDenied: return .permissionDenied
        case SourceFileMutationError.readOnly: return .readOnly
        case SourceError.authenticationFailed, SourceError.credentialUnavailable: return .authenticationRequired
        case CloudDriveError.notAuthenticated, CloudDriveError.tokenExpired,
             CloudDriveError.tokenRefreshFailed: return .authenticationRequired
        case CloudDriveError.permissionDenied: return .permissionDenied
        default: break
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            if ns.code == Int(EACCES) || ns.code == Int(EPERM) { return .permissionDenied }
            if ns.code == Int(EROFS) { return .readOnly }
        }
        if ns.domain == NSCocoaErrorDomain {
            if ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError {
                return .permissionDenied
            }
            if ns.code == NSFileWriteVolumeReadOnlyError { return .readOnly }
        }
        if depth < 8, let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            let reason = classify(underlying, depth: depth + 1)
            if reason != .other { return reason }
        }
        if error is URLError || error is SourceConnectionTerminalError { return .unavailable }
        if case SourceError.connectionFailed = error { return .unavailable }
        if case SourceError.pathNotFound = error { return .unavailable }
        return .other
    }
}

struct SongFileDeletionResult: Sendable {
    struct Failure: Sendable {
        let path: String
        let message: String
        var reason: SourceFileDeletionFailureReason = .other

        init(path: String, message: String, reason: SourceFileDeletionFailureReason = .other) {
            self.path = path
            self.message = message
            self.reason = reason
        }

        init(path: String, error: Error) {
            self.init(path: path, message: error.localizedDescription, reason: .classify(error))
        }
    }

    var deletedPaths: [String] = []
    var missingPaths: [String] = []
    var failedPaths: [Failure] = []
    var sidecarWarnings: [Failure] = []
    var audioStatus: SourceAudioDeletionStatus = .failed

    var hasFailures: Bool { !failedPaths.isEmpty }
    var shouldRemoveLibraryRecord: Bool {
        SourceFileDeletionPolicy.shouldRemoveLibraryRecord(
            after: audioStatus,
            sidecarWarningCount: sidecarWarnings.count
        )
    }

    mutating func merge(_ other: SongFileDeletionResult) {
        deletedPaths.append(contentsOf: other.deletedPaths)
        missingPaths.append(contentsOf: other.missingPaths)
        failedPaths.append(contentsOf: other.failedPaths)
        sidecarWarnings.append(contentsOf: other.sidecarWarnings)
        audioStatus = other.audioStatus
    }
}

struct SongFileDeletionOutcome: Sendable {
    let song: Song
    let result: SongFileDeletionResult
}

enum TagMetadataPersistenceMode: Sendable, Equatable {
    case embedded
    case serverAPI
    case sidecarOnly
    case localOnly

    var capability: AudioMetadataWritebackCapability {
        switch self {
        case .embedded: .embedded
        case .serverAPI: .serverAPI
        case .sidecarOnly: .sidecarOnly
        case .localOnly: .localOnly
        }
    }
}

struct OfflineDownloadBatchResult: Sendable {
    let requestedCount: Int
    let completedCount: Int
    let failedCount: Int
    let inProgressCount: Int
    let byteCount: Int64
    /// 用户中途点了停止(整源缓存)。这时没下完的不算失败,不用弹「部分失败」。
    var wasCancelled = false
    /// 源连不上、断网太久或空间不够时这一批提前停下了。
    var stopReason: OfflineBatchStopReason?
    /// 提前停下时还没开始的歌。不算失败:下了一半的留着,再点「缓存」接着下。
    var skippedCount = 0
    /// 失败的歌按原因分的首数。
    var failureCounts: [OfflineBatchFailureCategory: Int] = [:]

    var succeeded: Bool {
        requestedCount > 0 && completedCount == requestedCount && failedCount == 0
            && inProgressCount == 0 && skippedCount == 0
    }
}

#if os(iOS) || os(macOS)
/// A capacity reservation for one incoming peer-to-peer cache file. The
/// staging path lives on the cache volume so the verified file can be moved
/// into place atomically without copying a second full payload.
struct AudioCacheSyncImportReservation: Sendable {
    let id: UUID
    let songID: String
    let sourceID: String
    let filePath: String
    let cacheFileName: String
    let relativePath: String
    let stagingURL: URL
    let targetURL: URL
    let expectedByteCount: Int64
    let maximumByteCount: Int64
    let lease: AudioCachePathLease
}

enum AudioCacheSyncImportError: Error, Sendable {
    case invalidRequest
    case songChanged
    case sourceUnavailable
    case alreadyCached
    case artifactBusy
    case incomplete
}
#endif

struct AlwaysDownloadDesiredSong: Sendable {
    let song: Song
    let playlistIDs: Set<String>
    let contentSignature: String
    /// 账号作用域（不含线路）。下载来历与内容签名都按它算：只增改内外网地址时
    /// 它不变，已离线的歌不会被当成来历不明而重下。
    let sourceIdentitySignature: String
    /// 含线路的完整作用域，只用来判断来源级重试冷却要不要作废，也是旧版
    /// 记录下载来历时用的那个值。
    let sourceEndpointSignature: String
    let artifactPath: String
    let artifactSignature: String
    /// 旧版按含线路指纹算出的签名，只用来把旧 journal 里的记录换算过来。
    let legacyContentSignature: String
    let legacyArtifactSignature: String

    init(
        song: Song,
        playlistIDs: Set<String>,
        contentSignature: String,
        sourceIdentitySignature: String,
        sourceEndpointSignature: String? = nil,
        artifactPath: String,
        artifactSignature: String,
        legacyContentSignature: String? = nil,
        legacyArtifactSignature: String? = nil
    ) {
        self.song = song
        self.playlistIDs = playlistIDs
        self.contentSignature = contentSignature
        self.sourceIdentitySignature = sourceIdentitySignature
        self.sourceEndpointSignature = sourceEndpointSignature ?? sourceIdentitySignature
        self.artifactPath = artifactPath
        self.artifactSignature = artifactSignature
        self.legacyContentSignature = legacyContentSignature ?? contentSignature
        self.legacyArtifactSignature = legacyArtifactSignature ?? artifactSignature
    }

    func addingPlaylistIDs(_ ids: Set<String>) -> AlwaysDownloadDesiredSong {
        AlwaysDownloadDesiredSong(
            song: song,
            playlistIDs: playlistIDs.union(ids),
            contentSignature: contentSignature,
            sourceIdentitySignature: sourceIdentitySignature,
            sourceEndpointSignature: sourceEndpointSignature,
            artifactPath: artifactPath,
            artifactSignature: artifactSignature,
            legacyContentSignature: legacyContentSignature,
            legacyArtifactSignature: legacyArtifactSignature
        )
    }
}

enum AutomaticOfflineRefreshDisposition: String, Codable, Sendable {
    case none
    case preserveExisting
    case discardUntrusted

    static func strongest(
        _ lhs: AutomaticOfflineRefreshDisposition,
        _ rhs: AutomaticOfflineRefreshDisposition
    ) -> AutomaticOfflineRefreshDisposition {
        if lhs == .discardUntrusted || rhs == .discardUntrusted { return .discardUntrusted }
        if lhs == .preserveExisting || rhs == .preserveExisting { return .preserveExisting }
        return .none
    }
}

enum AutomaticOfflineFailureKind: String, Sendable {
    case authentication
    case sourceAccessDenied
    case rateLimited
    case sourceUnavailable
    case resourceDeferred
    case resourceMissing
    case transient

    var authenticationRequired: Bool { self == .authentication }
    var requiresSourceCooldown: Bool { self != .transient && self != .resourceMissing }

    /// 手动整源缓存里，这一类失败重试有没有意义。
    /// 凭据错误和权限拒绝要用户先去改设置，重试只是拿同一份错凭据反复敲服务端。
    var allowsBatchRetry: Bool {
        switch self {
        case .authentication, .sourceAccessDenied, .resourceMissing:
            return false
        case .rateLimited, .sourceUnavailable, .resourceDeferred, .transient:
            return true
        }
    }
}

extension OfflineBatchFailureCategory {
    /// 手动批量下载按这次失败的错误归类(见 `OfflineBatchFailureBreaker`)。
    /// 连接层的错误、超时和手机整个断网算连不上; 服务器答了话、只是这一首不行的
    /// (文件不在、单首报错) 算单首问题, 不让熔断把还通着的源停掉。
    nonisolated static func classify(
        _ error: Error,
        kind: AutomaticOfflineFailureKind,
        deviceIsOffline: Bool
    ) -> Self {
        if case OfflineTransferValidationError.insufficientCapacity(_, _) = error { return .storage }
        switch kind {
        case .authentication: return .authentication
        case .sourceAccessDenied: return .accessDenied
        case .rateLimited, .sourceUnavailable, .resourceDeferred, .resourceMissing, .transient: break
        }
        if deviceIsOffline || SourceNetworkFailurePolicy.isNetworkFailure(error) { return .connectivity }
        if case SourceError.timeout = error { return .connectivity }
        return .other
    }
}

enum AutomaticOfflineFailureClassifier {
    static func classify(_ error: Error) -> AutomaticOfflineFailureKind {
        if SourceManager.isMissingFileError(error) { return .resourceMissing }
        if let failure = error as? HTTPResponseFailure {
            if failure.isRateLimited || failure.retryAfter != nil || [429, 503].contains(failure.statusCode) { return .rateLimited }
            if [400, 404].contains(failure.statusCode) { return .sourceUnavailable }
            return classify(RemoteMediaHTTPError(service: "Cloud", statusCode: failure.statusCode,
                                                retryAfter: failure.retryAfter))
        }
        if let httpError = error as? RemoteMediaHTTPError {
            switch httpError.statusCode {
            case 401: return .authentication
            case 403: return .sourceAccessDenied
            case 429: return .rateLimited
            case 408, 500...599: return .sourceUnavailable
            default: return .transient
            }
        }
        if let validationError = error as? OfflineTransferValidationError {
            switch validationError {
            case .invalidContentRange, .oversized:
                // A server that violates its advertised range or the hard
                // response bound will normally do so for every song. Stop the
                // rest of that source instead of probing thousands of jobs.
                return .sourceUnavailable
            case .insufficientCapacity:
                // Capacity is a device resource gate, not an authentication or
                // per-song integrity failure. A source-wide delay prevents the
                // queue from immediately repeating the same failed admission.
                return .resourceDeferred
            case .invalidChunk, .incomplete:
                return .transient
            }
        }
        if let deferral = error as? AutomaticOfflineTransferDeferralError {
            switch deferral {
            case .artifactLeased:
                return .transient
            case .unboundedAutomaticTransfer:
                return .sourceUnavailable
            }
        }
        if let error = error as? FnConnectGatewayError {
            switch error {
            case .missingCredential, .accessCodeRequired, .accessCodeRejected,
                 .authenticationFailed, .ipBanned, .twoFactorRequired,
                 .twoFactorSetupRequired, .invalidTwoFactorCode:
                return .authentication
            case .entryTokenUnavailable, .invalidResponse, .unreachable:
                return .sourceUnavailable
            }
        }
        if let error = error as? SongloftServiceError {
            switch error {
            case .missingCredential, .authenticationFailed: return .authentication
            case .badServerResponse(403): return .sourceAccessDenied
            case .badServerResponse(429): return .rateLimited
            default: return .sourceUnavailable
            }
        }
        if let error = error as? AudiobookshelfServiceError {
            switch error {
            case .missingCredential, .authenticationFailed: return .authentication
            case .badServerResponse(403): return .sourceAccessDenied
            case .badServerResponse(429): return .rateLimited
            default: return .sourceUnavailable
            }
        }
        if let error = error as? TingReaderServiceError {
            switch error {
            case .missingCredential, .authenticationFailed: return .authentication
            case .badServerResponse(403): return .sourceAccessDenied
            case .badServerResponse(429): return .rateLimited
            default: return .sourceUnavailable
            }
        }
        if let error = error as? SynologyAudioStationError {
            switch error {
            case .missingCredential, .invalidCredentials, .twoFactorRequired, .invalidOneTimePassword,
                 .accountDisabled, .passwordExpired, .ipBlocked:
                return .authentication
            case .noAudioStationPermission, .operationNotPermitted, .badServerResponse(403):
                return .sourceAccessDenied
            case .serverBusy, .badServerResponse(429):
                return .rateLimited
            case .sessionExpired, .rangeNotSupported, .transcodeRequired:
                return .transient
            default:
                return .sourceUnavailable
            }
        }
        if let sourceError = error as? SourceError {
            switch sourceError {
            case .authenticationFailed, .credentialUnavailable:
                return .authentication
            case .connectionFailed, .timeout:
                return .sourceUnavailable
            case .pathNotFound, .fileNotFound:
                return .transient
            }
        }
        if error is SourceConnectionTerminalError { return .authentication }
        if let urlError = error as? URLError {
            return urlError.code == .cancelled ? .transient : .sourceUnavailable
        }
        guard let cloudError = error as? CloudDriveError else { return .transient }
        switch cloudError {
        case .notAuthenticated,
             .credentialTemporarilyUnavailable,
             .credentialReadFailed,
             .tokenExpired,
             .tokenRefreshFailed,
             .tokenPersistenceFailed:
            return .authentication
        case .permissionDenied:
            return .sourceAccessDenied
        case .apiError(let statusCode, _):
            switch statusCode {
            case 401: return .authentication
            case 403: return .sourceAccessDenied
            case 408, 500...599: return .sourceUnavailable
            case 429: return .rateLimited
            default: return .transient
            }
        case .rateLimited:
            return .rateLimited
        case .downloadQuotaExceeded:
            return .sourceAccessDenied
        case .invalidResponse:
            return .sourceUnavailable
        case .fileNotFound:
            return .transient
        }
    }
}

enum BackgroundAudioCacheTaskWaiter {
    /// Cancelling one consumer must release it without stopping a transfer
    /// that playback or another offline requester may still need.
    static func wait(for task: Task<Void, Never>) async {
        let race = CancellableResultRace<Void>()
        let observer = Task {
            await task.value
            race.resolve(.success(()))
        }
        defer { observer.cancel() }
        try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
            }
        } onCancel: {
            race.cancel()
        }
    }

    /// Waits for a transfer that was just cancelled to wind down, but never
    /// longer than `timeout`: playback must not stall on a transport that is
    /// slow to honour cancellation.
    static func wait(for task: Task<Void, Never>, timeout: Duration) async {
        let race = CancellableResultRace<Void>()
        let observer = Task {
            await task.value
            race.resolve(.success(()))
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            race.resolve(.success(()))
        }
        defer {
            observer.cancel()
            timer.cancel()
        }
        try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
            }
        } onCancel: {
            race.cancel()
        }
    }
}

enum AutomaticOfflineTaskJoinPolicy {
    static func canJoin(
        existingArtifactSignature: String?,
        existingDisposition: AutomaticOfflineRefreshDisposition,
        requestedArtifactSignature: String?,
        requestedDisposition: AutomaticOfflineRefreshDisposition
    ) -> Bool {
        // A manual request carries no scope provenance. It may coalesce only
        // with another manual transfer; joining any automatic task could keep
        // a superseded account-scoped transfer alive after its worker is
        // cancelled, even when its refresh disposition is `.none`.
        guard let requestedArtifactSignature else {
            return existingDisposition == .none
                && existingArtifactSignature == nil
        }
        // Automatic callers may only adopt a task bound to the exact desired
        // artifact and an equal or stronger refresh policy.
        return existingArtifactSignature == requestedArtifactSignature
            && AutomaticOfflineRefreshDisposition.strongest(
                existingDisposition,
                requestedDisposition
            ) == existingDisposition
    }
}

enum AutomaticOfflineCachedReadPolicy {
    static func allows(path: String, blockedPaths: Set<String>) -> Bool {
        !blockedPaths.contains(path)
    }
}

enum SourceAudioCacheScopePolicy {
    enum Reconciliation: Equatable {
        case allowExisting
        /// The recorded bytes belong to this account and content root; only the
        /// address that reaches them changed. Keep them and re-record the new
        /// signature.
        case adoptRouteChange
        case adoptLegacy
        case quarantineExisting
    }

    static func reconciliation(
        recordedSignature: String?,
        currentSignature: String,
        legacyAdoptionAllowed: Bool,
        recordedCredentialSignature: String? = nil,
        currentCredentialSignature: String? = nil
    ) -> Reconciliation {
        if recordedSignature == currentSignature {
            return .allowExisting
        }
        // A recorded full signature is what proves the bytes were written under
        // a known scope. Without it there is nothing to compare a credential
        // scope against, so legacy adoption keeps its own answer.
        if recordedSignature != nil,
           let recordedCredentialSignature,
           let currentCredentialSignature,
           recordedCredentialSignature == currentCredentialSignature {
            return .adoptRouteChange
        }
        if recordedSignature == nil, legacyAdoptionAllowed {
            return .adoptLegacy
        }
        return .quarantineExisting
    }

    static func allowsRead(
        sourceID: String,
        validatedSourceIDs: Set<String>,
        blockedSourceIDs: Set<String>
    ) -> Bool {
        validatedSourceIDs.contains(sourceID) && !blockedSourceIDs.contains(sourceID)
    }
}

enum SourceConnectorScopePolicy {
    static func allows(
        requestedFingerprint: String,
        requiredFingerprint: String?,
        validationPending: Bool
    ) -> Bool {
        guard !validationPending else { return false }
        return requiredFingerprint.map { $0 == requestedFingerprint } ?? true
    }

    static func canReuse(
        cachedFingerprint: String?,
        requestedFingerprint: String,
        requiredFingerprint: String?,
        validationPending: Bool
    ) -> Bool {
        cachedFingerprint == requestedFingerprint
            && allows(
                requestedFingerprint: requestedFingerprint,
                requiredFingerprint: requiredFingerprint,
                validationPending: validationPending
            )
    }

    static func canEstablishDuringPendingValidation(
        previousModifiedAt: Date?,
        requestedModifiedAt: Date
    ) -> Bool {
        guard let previousModifiedAt else {
            // A newly added source has no reusable pre-notification connector
            // and may be used immediately by the scan kicked off by its save.
            return true
        }
        // Existing sources must present the post-notification value. This
        // keeps a caller holding the old model from repopulating the cache.
        return requestedModifiedAt > previousModifiedAt
    }
}

enum AutomaticOfflineContentChangePolicy {
    static func protectedPaths(
        candidates: Set<String>,
        livePlaylistPaths: Set<String>,
        persistedPlaylistPaths: Set<String>,
        blockedUntrustedPaths: Set<String>
    ) -> Set<String> {
        livePlaylistPaths
            .union(persistedPlaylistPaths)
            .intersection(candidates)
            .subtracting(blockedUntrustedPaths)
    }
}

enum OfflineTransferSizePolicy {
    static let oversizeToleranceBytes: Int64 = 4 * 1_024

    static func minimumAllowedBytes(expectedSize: Int64) -> Int64 {
        guard expectedSize > 0 else { return 0 }
        return expectedSize - (expectedSize / 20)
    }

    static func maximumAllowedBytes(expectedSize: Int64) -> Int64 {
        guard expectedSize > 0 else { return 0 }
        let result = expectedSize.addingReportingOverflow(oversizeToleranceBytes)
        return result.overflow ? .max : result.partialValue
    }

    static func maximumAllowedBytes(
        expectedSize: Int64,
        cacheLimitBytes: Int64,
        availableDiskBytes: Int64,
        otherReservedBytes: Int64 = 0,
        otherConfiguredCacheReservedBytes: Int64? = nil
    ) -> Int64 {
        let physicalReserved = max(0, otherReservedBytes)
        let configuredReserved = max(
            0,
            otherConfiguredCacheReservedBytes ?? physicalReserved
        )
        let physicalBudget = max(0, availableDiskBytes - physicalReserved)
        let diskBudget = max(
            0,
            physicalBudget - AutomaticOfflineDownloadPolicy.diskHeadroomBytes
        )
        let configuredBudget = cacheLimitBytes > 0
            ? max(0, cacheLimitBytes - configuredReserved)
            : diskBudget
        let metadataBound = expectedSize > 0
            ? maximumAllowedBytes(expectedSize: expectedSize)
            : configuredBudget
        return min(metadataBound, min(configuredBudget, diskBudget))
    }

    static func validate(
        actualSize: Int64,
        expectedSize: Int64,
        maximumBytes: Int64? = nil
    ) throws {
        guard actualSize > 0 else {
            throw OfflineTransferValidationError.incomplete(
                actual: actualSize,
                expected: max(1, expectedSize)
            )
        }
        let minimum = minimumAllowedBytes(expectedSize: expectedSize)
        guard actualSize >= minimum else {
            throw OfflineTransferValidationError.incomplete(
                actual: actualSize,
                expected: expectedSize
            )
        }
        let maximum = maximumBytes ?? maximumAllowedBytes(expectedSize: expectedSize)
        guard maximum > 0 || actualSize == 0 else {
            throw OfflineTransferValidationError.oversized(
                actual: actualSize,
                maximum: max(0, maximum)
            )
        }
        guard actualSize <= maximum else {
            throw OfflineTransferValidationError.oversized(
                actual: actualSize,
                maximum: maximum
            )
        }
    }
}

struct OfflineHTTPContentRange: Equatable {
    let start: Int64
    let end: Int64
    let total: Int64
}

enum OfflineHTTPContentRangePolicy {
    static func parse(_ header: String?) -> OfflineHTTPContentRange? {
        guard let header else { return nil }
        let pieces = header.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard pieces.count == 2,
              pieces[0].lowercased() == "bytes" else { return nil }
        let rangeAndTotal = pieces[1].split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard rangeAndTotal.count == 2,
              rangeAndTotal[1] != "*",
              let total = Int64(rangeAndTotal[1]),
              total > 0 else { return nil }
        let bounds = rangeAndTotal[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = Int64(bounds[0]),
              let end = Int64(bounds[1]),
              start >= 0,
              end >= start,
              end < total else { return nil }
        return OfflineHTTPContentRange(start: start, end: end, total: total)
    }

    static func validate(
        header: String?,
        expectedStart: Int64,
        contentLength: Int64,
        maximumBytes: Int64
    ) throws -> OfflineHTTPContentRange {
        guard let range = parse(header),
              range.start == expectedStart,
              range.end == range.total - 1,
              range.total <= maximumBytes else {
            throw OfflineTransferValidationError.invalidContentRange
        }
        let interval = range.end.subtractingReportingOverflow(range.start)
        guard !interval.overflow else {
            throw OfflineTransferValidationError.invalidContentRange
        }
        let bodyLength = interval.partialValue.addingReportingOverflow(1)
        guard !bodyLength.overflow,
              contentLength <= 0 || bodyLength.partialValue == contentLength else {
            throw OfflineTransferValidationError.invalidContentRange
        }
        return range
    }
}

enum OfflineDirectDownloadRetryPolicy {
    static func shouldRefreshSignedURL(after error: Error) -> Bool {
        guard let cloudError = error as? CloudDriveError,
              case .apiError(let statusCode, _) = cloudError else { return false }
        return statusCode == 401
            || statusCode == 403
            || statusCode == 404
            || statusCode == 410
    }
}

enum OfflineRangeDownloadRetry {
    static let maximumAttempts = 3
    static let maximumRetryDelay: TimeInterval = 30

    static func delay(after error: Error, failedAttempts: Int) -> TimeInterval? {
        guard failedAttempts > 0, failedAttempts < maximumAttempts,
              !(error is CancellationError) else { return nil }
        let backoff = TimeInterval(failedAttempts)
        if let http = error as? HTTPResponseFailure {
            guard http.isRetryable ?? (http.isRateLimited || CloudHTTPRetryPolicy.shouldRetry(statusCode: http.statusCode)) else { return nil }
            let delay = max(backoff, http.retryAfter ?? backoff)
            return delay.isFinite && delay <= maximumRetryDelay ? delay : nil
        }
        if let http = error as? RemoteMediaHTTPError {
            guard CloudHTTPRetryPolicy.shouldRetry(statusCode: http.statusCode) else { return nil }
            let delay = max(backoff, http.retryAfter ?? backoff)
            // Leave long server cooldowns for a later attempt instead of
            // stalling this batch or retrying before Retry-After permits it.
            return delay.isFinite && delay <= maximumRetryDelay ? delay : nil
        }
        if let cloud = error as? CloudDriveError {
            switch cloud {
            case .apiError(let status, _):
                return CloudHTTPRetryPolicy.shouldRetry(statusCode: status) ? backoff : nil
            case .rateLimited:
                return max(5, backoff)
            default:
                return nil
            }
        }
        if let source = error as? SourceError, case .timeout = source { return backoff }
        if let validation = error as? OfflineTransferValidationError,
           case .invalidChunk(let actual, let expected) = validation {
            return actual >= 0 && Int64(actual) < expected ? backoff : nil
        }
        let underlying = error as NSError
        if underlying.domain == NSURLErrorDomain {
            return CloudHTTPRetryPolicy.shouldRetry(urlErrorCode: underlying.code) ? backoff : nil
        }
        if SourceNetworkFailurePolicy.isNetworkFailure(error) { return backoff }
        return nil
    }

    static func fetch(
        offset: Int64,
        length: Int64,
        wait: @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        },
        request: @Sendable (Int64, Int64) async throws -> Data
    ) async throws -> Data {
        var failedAttempts = 0
        while true {
            try Task.checkCancellation()
            do {
                let data = try await request(offset, length)
                try Task.checkCancellation()
                guard Int64(data.count) == length else {
                    throw OfflineTransferValidationError.invalidChunk(actual: data.count, expected: length)
                }
                return data
            } catch {
                try Task.checkCancellation()
                failedAttempts += 1
                guard let delay = delay(after: error, failedAttempts: failedAttempts) else { throw error }
                plog("Offline range retry attempt=\(failedAttempts + 1) offset=\(offset) delay=\(delay): \(error.localizedDescription)")
                try await wait(delay)
            }
        }
    }
}

enum OfflineTransferValidationError: Error, LocalizedError {
    case invalidChunk(actual: Int, expected: Int64)
    case incomplete(actual: Int64, expected: Int64)
    case oversized(actual: Int64, maximum: Int64)
    case invalidContentRange
    case insufficientCapacity(required: Int64, available: Int64)

    var errorDescription: String? {
        String(localized: "offline_download_failed")
    }
}

enum AutomaticOfflineTransferDeferralError: Error, LocalizedError {
    case artifactLeased
    case unboundedAutomaticTransfer

    var errorDescription: String? {
        String(localized: "offline_download_failed")
    }
}

enum OfflineSTRMConnectorMaterializationPolicy {
    /// Connector materialization has no cross-connector byte-limit contract.
    /// Only an already-local source can be sized before the copy starts.
    /// Remote STRM targets must use the bounded external-HTTP route instead.
    static func permitsConnectorMaterialization(sourceType: MusicSourceType) -> Bool {
        sourceType == .local || sourceType == .appleMusicLibrary
    }
}

enum AutomaticOfflineUntrustedCleanupPolicy {
    static func canonicalURLs(for canonical: URL) -> [URL] {
        let partial = URL(fileURLWithPath: canonical.path + ".partial")
        return [
            canonical,
            URL(fileURLWithPath: canonical.path + ".installing"),
            partial,
            URL(fileURLWithPath: partial.path + CloudPlaybackSource.prewarmMarkerSuffix),
            URL(fileURLWithPath: canonical.path + ".offline"),
            // 从来历不明的原文件转出来的副本同样来历不明。
            OfflineCompactArtifact.url(forCanonical: canonical),
        ]
    }


    static func recoverableAllocatedBytes(for canonical: URL) -> Int64 {
        canonicalURLs(for: canonical).reduce(into: Int64(0)) { total, url in
            let values = try? url.resourceValues(forKeys: [
                .totalFileAllocatedSizeKey,
                .fileAllocatedSizeKey,
            ])
            let allocated = Int64(
                values?.totalFileAllocatedSize
                    ?? values?.fileAllocatedSize
                    ?? 0
            )
            let result = total.addingReportingOverflow(max(0, allocated))
            total = result.overflow ? .max : result.partialValue
        }
    }
}

enum OfflineCacheAtomicReplacement {
    static func replace(staging: URL, canonical: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: canonical.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if fileManager.fileExists(atPath: canonical.path) {
            _ = try fileManager.replaceItemAt(
                canonical,
                withItemAt: staging,
                backupItemName: nil,
                options: []
            )
        } else {
            try fileManager.moveItem(at: staging, to: canonical)
        }
    }

    static func install(source: URL, target: URL, move: Bool) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard source.standardizedFileURL != target.standardizedFileURL else { return }

        let staging = URL(fileURLWithPath: target.path + ".installing")
        try? fileManager.removeItem(at: staging)
        do {
            if move {
                try fileManager.moveItem(at: source, to: staging)
            } else {
                try fileManager.copyItem(at: source, to: staging)
            }
            try replace(staging: staging, canonical: target)
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
    }
}

enum AutomaticOfflineDownloadResult: Sendable {
    case completed
    case cancelled
    case failed(kind: AutomaticOfflineFailureKind, message: String)
}

struct OfflineDownloadSongResult: Sendable {
    let song: Song
    let snapshot: OfflineAudioCacheSnapshot
    let fallbackByteCount: Int64
    /// 最后一次尝试失败在哪一类; 下完或取消时为 nil。
    let failureCategory: OfflineBatchFailureCategory?
}

enum OfflineDownloadPinIntent: Sendable {
    case manual
    case playlists(Set<String>)
}

private struct OfflineCompactionTaskRecord {
    let id: UUID
    /// 转换省下的字节数; 没有转换时为 nil。
    let task: Task<Int64?, Never>
}

private enum OfflineDownloadTransferResult: Sendable {
    case completed(byteCount: Int64?)
    case cancelled
    case failed(
        kind: AutomaticOfflineFailureKind,
        message: String,
        category: OfflineBatchFailureCategory = .other
    )
}

private struct OfflineDownloadTaskRecord {
    let id: UUID
    let task: Task<OfflineDownloadTransferResult, Never>
    var requestsOfflineCopy: [UUID: Bool]
    let refreshDisposition: AutomaticOfflineRefreshDisposition
    let artifactSignature: String?
}

private struct OfflineDownloadTaskHandle: Sendable {
    let task: Task<OfflineDownloadTransferResult, Never>
    let requesterID: UUID
    let taskKey: String
}

private struct BackgroundAudioCacheTaskRecord {
    let id: UUID
    let sourceID: String
    let taskKey: String
    let task: Task<Void, Never>
    /// Position in the upcoming queue (0 = next song); nil for cache work
    /// that is not a queue prefetch.
    let queueRank: Int?
    /// What the transfer is doing now; decides whether playback joins it.
    var phase: UpcomingPlaybackPrefetchPolicy.InFlightPhase = .queued
}

/// 一次 MV 后台缓存下载。`target` 决定这次下载写到哪个 namespace 目录,
/// 复用登记时必须比对它。
private struct MusicVideoCacheRun: KeyedRunCancellable {
    let task: Task<URL, Error>
    let target: URL

    func cancelRun() { task.cancel() }
}

/// 一次「缓存整个源」的批量离线下载。
struct OfflineSourceCacheBatchRun: KeyedRunCancellable {
    let task: Task<OfflineDownloadBatchResult, Never>

    func cancelRun() { task.cancel() }
}

/// Per-song observation node for the offline badge. A single dictionary on
/// SourceManager caused every visible SongRowView to refresh whenever one
/// newly-visible song finished its disk probe or one download advanced.
@MainActor
@Observable
final class OfflineAudioSnapshotEntry {
    private(set) var snapshot: OfflineAudioCacheSnapshot
    /// 菜单与可播放状态只观察这个值，不订阅下载进度和字节数。
    private(set) var state: OfflineAudioCacheState

    init(snapshot: OfflineAudioCacheSnapshot) {
        self.snapshot = snapshot
        self.state = snapshot.state
    }

    func update(_ snapshot: OfflineAudioCacheSnapshot) {
        guard self.snapshot != snapshot else { return }
        self.snapshot = snapshot
        if state != snapshot.state {
            state = snapshot.state
        }
    }
}

private final class OfflineDirectDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let partial: URL
    private let initialBytes: Int64
    private let expectedTotalBytes: Int64?
    private let maximumBytes: Int64
    private let onProgress: @Sendable (Int64, Int64?) -> Void
    private let trustDelegate = SmartSSLDelegate()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var response: HTTPURLResponse?
    private var downloadedBytes: Int64
    private var totalBytes: Int64?
    private var expectedResponseEndExclusive: Int64?
    private var terminalError: Error?
    private var isFinished = false
    private var lastProgressAt = Date.distantPast

    init(
        partial: URL,
        initialBytes: Int64,
        expectedTotalBytes: Int64?,
        maximumBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) {
        self.partial = partial
        self.initialBytes = initialBytes
        self.expectedTotalBytes = expectedTotalBytes
        self.maximumBytes = maximumBytes
        self.onProgress = onProgress
        self.downloadedBytes = initialBytes
        self.totalBytes = expectedTotalBytes
    }

    func run(request: URLRequest, configuration: URLSessionConfiguration) async throws -> HTTPURLResponse {
        try Task.checkCancellation()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<HTTPURLResponse, Error>) in
                lock.lock()
                guard !Task.isCancelled else {
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                continuation = cont
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
                self.session = session
                let task = session.dataTask(with: request)
                self.task = task
                lock.unlock()
                task.resume()
                if Task.isCancelled {
                    cancelRequest()
                }
            }
        } onCancel: { [weak self] in
            self?.cancelRequest()
        }
    }

    private func cancelRequest() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await trustDelegate.urlSession(session, didReceive: challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await trustDelegate.urlSession(session, task: task, didReceive: challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        trustDelegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: request,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            terminalError = SourceError.connectionFailed("Offline download returned a non-HTTP response")
            completionHandler(.cancel)
            return
        }

        guard http.statusCode == 200 || http.statusCode == 206 else {
            terminalError = CloudDriveError.apiError(http.statusCode, "Offline direct download failed")
            completionHandler(.cancel)
            return
        }

        do {
            let bodyLength = response.expectedContentLength
            let shouldAppend: Bool
            if http.statusCode == 206 {
                let range = try OfflineHTTPContentRangePolicy.validate(
                    header: http.value(forHTTPHeaderField: "Content-Range"),
                    expectedStart: initialBytes,
                    contentLength: bodyLength,
                    maximumBytes: maximumBytes
                )
                if let expectedTotalBytes {
                    try OfflineTransferSizePolicy.validate(
                        actualSize: range.total,
                        expectedSize: expectedTotalBytes,
                        maximumBytes: maximumBytes
                    )
                }
                shouldAppend = initialBytes > 0
                totalBytes = range.total
                expectedResponseEndExclusive = range.end + 1
            } else {
                if bodyLength > maximumBytes {
                    throw OfflineTransferValidationError.oversized(
                        actual: bodyLength,
                        maximum: maximumBytes
                    )
                }
                if bodyLength > 0, let expectedTotalBytes {
                    try OfflineTransferSizePolicy.validate(
                        actualSize: bodyLength,
                        expectedSize: expectedTotalBytes,
                        maximumBytes: maximumBytes
                    )
                }
                shouldAppend = false
                totalBytes = bodyLength > 0 ? bodyLength : expectedTotalBytes
                expectedResponseEndExclusive = bodyLength > 0 ? bodyLength : nil
            }
            try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: partial.path) {
                FileManager.default.createFile(atPath: partial.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: partial)
            if shouldAppend {
                try handle.seekToEnd()
                downloadedBytes = initialBytes
            } else {
                try handle.truncate(atOffset: 0)
                downloadedBytes = 0
            }
            self.handle = handle
            self.response = http
            onProgress(downloadedBytes, totalBytes)
            completionHandler(.allow)
        } catch {
            if initialBytes > 0, error is OfflineTransferValidationError {
                try? FileManager.default.removeItem(at: partial)
            }
            terminalError = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard terminalError == nil else {
            dataTask.cancel()
            return
        }
        do {
            let nextSize = downloadedBytes.addingReportingOverflow(Int64(data.count))
            let responseLimit = min(expectedResponseEndExclusive ?? .max, maximumBytes)
            guard !nextSize.overflow, nextSize.partialValue <= responseLimit else {
                throw OfflineTransferValidationError.oversized(
                    actual: nextSize.overflow ? .max : nextSize.partialValue,
                    maximum: responseLimit
                )
            }
            try handle?.write(contentsOf: data)
            downloadedBytes = nextSize.partialValue
            let now = Date()
            if downloadedBytes >= totalBytes ?? Int64.max || now.timeIntervalSince(lastProgressAt) >= 0.25 {
                lastProgressAt = now
                onProgress(downloadedBytes, totalBytes)
            }
        } catch {
            terminalError = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        session.finishTasksAndInvalidate()
        if let terminalError {
            finish(throwing: terminalError)
        } else if let error {
            finish(throwing: error)
        } else if let expectedResponseEndExclusive,
                  downloadedBytes != expectedResponseEndExclusive {
            finish(throwing: OfflineTransferValidationError.incomplete(
                actual: downloadedBytes,
                expected: expectedResponseEndExclusive
            ))
        } else if let response {
            onProgress(downloadedBytes, totalBytes)
            finish(returning: response)
        } else {
            finish(throwing: SourceError.connectionFailed("Offline download completed without a response"))
        }
    }

    private func finish(returning response: HTTPURLResponse) {
        finish { $0.resume(returning: response) }
    }

    private func finish(throwing error: Error) {
        finish { $0.resume(throwing: error) }
    }

    private func finish(_ resume: (CheckedContinuation<HTTPURLResponse, Error>) -> Void) {
        lock.lock()
        guard !isFinished, let continuation else {
            lock.unlock()
            return
        }
        isFinished = true
        self.continuation = nil
        lock.unlock()
        resume(continuation)
    }
}

enum SourceDiagnosticStatus: Sendable {
    case running
    case skipped
    case passed
    case warning
    case failed
}

struct SourceDiagnosticCheck: Identifiable, Sendable {
    let id: UUID
    let status: SourceDiagnosticStatus
    let title: String
    let message: String
    let suggestion: String

    init(id: UUID = UUID(), status: SourceDiagnosticStatus, title: String, message: String, suggestion: String = "") {
        self.id = id
        self.status = status
        self.title = title
        self.message = message
        self.suggestion = suggestion
    }
}

struct SourceDiagnosticProgress: Sendable {
    var checks: [SourceDiagnosticCheck] = []
    var totalChecks: Int = 0

    var completedChecks: Int { checks.filter { $0.status != .running }.count }
}

struct SourceDiagnosticConnectionResult: Sendable {
    let title: String
    let isAvailable: Bool
}

protocol SourceDiagnosticConnectionPreparing: MusicSourceConnector {
    func prepareDiagnosticConnection() async throws
}

extension FnMusicSource: SourceDiagnosticConnectionPreparing {}
extension SynologySource: SourceDiagnosticConnectionPreparing {}
extension SynologyAudioStationSource: SourceDiagnosticConnectionPreparing {}

/// 下载额度和列目录分开算的源:体检时在所选目录里挑一首歌要一次下载链接。
/// 返回 false 表示没找到可以试的歌。
protocol SourceDiagnosticDownloadProbing: MusicSourceConnector {
    func diagnosticDownloadProbe(roots: [String]) async throws -> Bool
}

extension Pan123Source: SourceDiagnosticDownloadProbing {}

struct SourceDiagnosticReport: Identifiable, Sendable {
    let id: UUID
    let sourceID: String
    let sourceName: String
    let startedAt: Date
    let finishedAt: Date
    let checks: [SourceDiagnosticCheck]
    let wasCancelled: Bool
    let connections: [SourceDiagnosticConnectionResult]

    init(
        source: MusicSource,
        startedAt: Date,
        checks: [SourceDiagnosticCheck],
        wasCancelled: Bool = false,
        connections: [SourceDiagnosticConnectionResult] = []
    ) {
        self.id = UUID()
        self.sourceID = source.id
        self.sourceName = source.name
        self.startedAt = startedAt
        self.finishedAt = Date()
        self.checks = checks
        self.wasCancelled = wasCancelled
        self.connections = connections
    }

    var blockingFailure: SourceDiagnosticCheck? {
        checks.first { $0.status == .failed }
    }

    var summaryStatus: SourceDiagnosticStatus {
        if wasCancelled { return .warning }
        if !connections.isEmpty {
            guard connections.contains(where: \.isAvailable) else { return .failed }
            if connections.contains(where: { !$0.isAvailable }) { return .warning }
        }
        if checks.contains(where: { $0.status == .failed }) { return .failed }
        if checks.contains(where: { $0.status == .warning }) { return .warning }
        return .passed
    }
}

private struct SourceDiagnosticAdvice: Sendable {
    let title: String
    let message: String
    let suggestion: String
}

struct RoutedConnectorCandidate: Sendable {
    let kind: SourceConnectionCandidateKind
    let endpoint: SourceConnectionEndpoint?
    let connector: any MusicSourceConnector
}

/// Owns route selection for one source. Read operations may move to the next
/// candidate after a transport failure. Mutations are never replayed because a
/// lost response cannot prove whether the remote write or deletion took effect.
actor SourceConnectionRouter {
    nonisolated let directoryListingConcurrency: Int
    private struct HandshakeDeadlineExceeded: Error {}
    private struct EndpointProbeFailure: Error {
        let underlying: any Error
        let generation: UInt64
        let selectionRevision: UInt64
    }

    private let sourceID: String
    private let runtime: SourceConnectionRuntime
    private let candidates: [RoutedConnectorCandidate]
    private let endpointProbe: SourceNetworkFailurePolicy.EndpointProbe
    private let handshakeTimeout: @Sendable (SourceConnectionCandidateKind, [SourceConnectionCandidateKind]) -> TimeInterval?
    private let routeDidChange: @MainActor @Sendable (SourceConnectionCandidateKind?) -> Void
    private var selectionRevision: UInt64 = 0
    private var activeIndex: Int? {
        didSet { selectionRevision &+= 1 }
    }
    private var routeGeneration: UInt64?
    /// The candidate the concurrent probe just proved reachable, so the
    /// handshake does not repeat that probe.
    private var probeVerifiedIndex: Int?

    /// Head start for the preferred candidate before the alternatives are
    /// probed — RFC 8305's connection attempt delay. A LAN handshake is a few
    /// milliseconds, so the private route keeps winning on its own merit, while a
    /// private route that cannot answer no longer delays the one that can. The
    /// cost is bounded: a candidate that is refused outright still waits out this
    /// delay before the next one starts.
    static let probeRaceHeadStart: TimeInterval = 0.25

    init(
        sourceID: String,
        candidates: [RoutedConnectorCandidate],
        runtime: SourceConnectionRuntime = .shared,
        endpointProbe: @escaping SourceNetworkFailurePolicy.EndpointProbe = SourceConnectionPreflight.check,
        handshakeTimeout: @escaping @Sendable (SourceConnectionCandidateKind, [SourceConnectionCandidateKind]) -> TimeInterval?
            = SourceConnectionHandshakePolicy.timeout,
        routeDidChange: @escaping @MainActor @Sendable (SourceConnectionCandidateKind?) -> Void
    ) {
        self.sourceID = sourceID
        self.runtime = runtime
        self.endpointProbe = endpointProbe
        self.handshakeTimeout = handshakeTimeout
        self.candidates = candidates
        self.directoryListingConcurrency = candidates.map { $0.connector.directoryListingConcurrency }.min() ?? 1
        self.routeDidChange = routeDidChange
    }

    func connect() async throws {
        _ = try await connectedIndex()
    }

    func disconnect() async {
        activeIndex = nil
        probeVerifiedIndex = nil
        await routeDidChange(nil)
        for candidate in candidates {
            await candidate.connector.disconnect()
        }
    }

    func withRead<T: Sendable>(
        _ operation: @Sendable (any MusicSourceConnector) async throws -> T
    ) async throws -> T {
        let routed = try await withReadAndRoute(operation)
        return routed.value
    }

    func streamingURL(for path: String, transcode plan: SourceTranscodePlan) async throws -> URL? {
        try await withRead { connector in
            guard plan.isTranscode else {
                return try await connector.streamingURL(for: path)
            }
            guard let adaptive = connector as? any NetworkAdaptiveTranscodingConnector else {
                throw SourceError.connectionFailed("Server transcoding unavailable")
            }
            return try await adaptive.streamingURL(for: path, transcode: plan)
        }
    }

    func withReadAndRoute<T: Sendable>(
        _ operation: @Sendable (any MusicSourceConnector) async throws -> T
    ) async throws -> (value: T, routeIndex: Int) {
        let initialIndex = try await connectedIndex()
        do {
            return (try await operation(candidates[initialIndex].connector), initialIndex)
        } catch {
            guard await canLeaveRoute(after: error, at: initialIndex) else { throw error }
            await retireFailedRoute(at: initialIndex, error: error)
            return try await attemptRead(
                operation,
                excluding: [initialIndex],
                initialError: error
            )
        }
    }

    /// A walk records drift on whichever candidate served it, and the route
    /// may have moved since. Ask every candidate: each one clears its own flag,
    /// and a flag left behind would only cost the next scan its removals.
    func endCatalogEnrichment(scanID: UUID) async {
        for candidate in candidates {
            await (candidate.connector as? any ServerCatalogEnrichingConnector)?.endCatalogEnrichment(scanID: scanID)
        }
    }

    func takeCatalogDriftObservation() async -> Bool {
        var observed = false
        for candidate in candidates {
            guard let reporter = candidate.connector as? any CatalogDriftReportingConnector else {
                continue
            }
            if await reporter.takeCatalogDriftObservation() { observed = true }
        }
        return observed
    }

    /// 走查读到的服务端评分同样留在当时走的那条线路上;每条都取一遍、合在一起。
    func takeObservedServerRatings() async -> [String: Int] {
        var ratings: [String: Int] = [:]
        for candidate in candidates {
            guard let observer = candidate.connector as? any ServerRatingObservingConnector else { continue }
            ratings.merge(await observer.takeObservedServerRatings()) { _, latest in latest }
        }
        return ratings
    }

    /// 同上,歌曲所属的服务端专辑。
    func takeObservedSongAlbumIDs() async -> [String: String] {
        var albums: [String: String] = [:]
        for candidate in candidates {
            guard let observer = candidate.connector as? any ServerRatingObservingConnector else { continue }
            albums.merge(await observer.takeObservedSongAlbumIDs()) { _, latest in latest }
        }
        return albums
    }

    /// 走查读过的库留在当时走的那条线路上;哪条有就取哪条。
    func takeObservedServerLibraries() async -> [ServerLibraryDescriptor]? {
        var observed: [ServerLibraryDescriptor]?
        for candidate in candidates {
            guard let lister = candidate.connector as? any ServerLibraryListingConnector else { continue }
            if let libraries = await lister.takeObservedServerLibraries() { observed = libraries }
        }
        return observed
    }

    func withMutation<T: Sendable>(
        _ operation: @Sendable (any MusicSourceConnector) async throws -> T
    ) async throws -> T {
        let index = try await connectedIndex()
        do {
            return try await operation(candidates[index].connector)
        } catch {
            // A mutation is never replayed; a failed route is only retired so
            // the caller's next operation uses the alternative.
            if await canLeaveRoute(after: error, at: index) {
                await retireFailedRoute(at: index, error: error)
            }
            throw error
        }
    }

    /// AsyncThrowingStream errors occur after the method that created the
    /// stream has returned, so `withRead` cannot observe them. Never splice a
    /// second endpoint into a partially-consumed byte or scan stream; simply
    /// retire the failed route so the caller's next safe retry uses fallback.
    func noteDeferredReadFailure(_ error: Error, routeIndex: Int) async {
        guard candidates.indices.contains(routeIndex) else { return }
        guard await canLeaveRoute(after: error, at: routeIndex) else { return }
        await retireFailedRoute(at: routeIndex, error: error)
    }

    private func connectedIndex(excluding excluded: Set<Int> = []) async throws -> Int {
        try Task.checkCancellation()
        let currentGeneration = await runtime.routeGeneration()
        if routeGeneration != currentGeneration {
            // Do not disconnect a route here. A scanner may still be consuming
            // an AsyncThrowingStream from it; switching future reads is safe,
            // cancelling the partially-consumed stream is not.
            if activeIndex != nil {
                activeIndex = nil
                await routeDidChange(nil)
            }
            probeVerifiedIndex = nil
            routeGeneration = currentGeneration
        }

        // The runtime already steers away from a private route inside its
        // handshake cooldown, and that verdict is shared with every other
        // connector instance of this source.
        let preferredKind = await runtime.preferredKind(
            for: sourceID,
            availableKinds: candidates.map(\.kind)
        )

        if let currentIndex = activeIndex,
           excluded.contains(currentIndex) == false {
            if let preferredKind,
               candidates[currentIndex].kind != preferredKind,
               let preferredIndex = candidates.firstIndex(where: { $0.kind == preferredKind }),
               excluded.contains(preferredIndex) == false {
                // Probe the newly preferred route while the known-good fallback
                // stays alive. This makes Wi-Fi fail back to LAN without risking
                // an active scan or playback stream.
                do {
                    try await connectCandidate(at: preferredIndex)
                    activeIndex = preferredIndex
                    await runtime.record(
                        preferredKind,
                        for: sourceID
                    )
                    await routeDidChange(preferredKind)
                    return preferredIndex
                } catch {
                    try await prepareConnectionFallback(after: error, at: preferredIndex)
                    await runtime.record(
                        candidates[currentIndex].kind,
                        for: sourceID
                    )
                }
            }
            return currentIndex
        }

        var lastError: Error?
        let orderedIndices = await racedCandidateOrder(
            preferredKind: preferredKind,
            excluding: excluded
        )
        // The race awaits, so another request may have settled on a route in the
        // meantime. Reuse it instead of opening a second connection.
        if let currentIndex = activeIndex, excluded.contains(currentIndex) == false {
            probeVerifiedIndex = nil
            return currentIndex
        }
        for index in orderedIndices {
            let kind = candidates[index].kind
            do {
                try await connectCandidate(at: index)
                activeIndex = index
                await runtime.record(
                    kind,
                    for: sourceID
                )
                await routeDidChange(kind)
                return index
            } catch {
                lastError = error is HandshakeDeadlineExceeded
                    ? SourceError.timeout : (error as? EndpointProbeFailure)?.underlying ?? error
                try await prepareConnectionFallback(after: error, at: index)
            }
        }
        throw lastError ?? SourceError.connectionFailed(
            String(localized: "source_connection_no_route")
        )
    }

    /// Orders the candidates by probing them concurrently rather than by
    /// trusting the interface type.
    ///
    /// `preferredKind` only decides the head start now. Tailscale, WireGuard and
    /// system VPNs are `utun` tunnels that `NWPath` reports as `.other`, so the
    /// old interface check demoted the private candidate whenever one was up and
    /// sent requests to the public address first — which then had to time out
    /// before the reachable private route was tried at all.
    private func racedCandidateOrder(
        preferredKind: SourceConnectionCandidateKind?,
        excluding excluded: Set<Int>
    ) async -> [Int] {
        // A private route inside its handshake cooldown already won TCP races
        // it could not follow through on — a VPN or proxy answers that
        // handshake on the device itself. It stays only as the last resort.
        let localBackedOff = await runtime.isLocalRouteBackedOff(for: sourceID)
        func isBackedOff(_ index: Int) -> Bool {
            localBackedOff && candidates[index].kind == .localAddress
        }
        let baseline = candidates.indices
            .filter { excluded.contains($0) == false }
            .sorted { lhs, rhs in
                if isBackedOff(lhs) != isBackedOff(rhs) { return isBackedOff(rhs) }
                if candidates[lhs].kind == preferredKind { return true }
                if candidates[rhs].kind == preferredKind { return false }
                return lhs < rhs
            }
        let probeable = baseline.filter {
            candidates[$0].endpoint?.normalized.isUsable == true && !isBackedOff($0)
        }
        if baseline.contains(where: { candidates[$0].kind.isAlternative }) {
            let routes = baseline.map { SourceConnectionCandidate(kind: candidates[$0].kind, endpoint: candidates[$0].endpoint) }
            if let kind = await runtime.probeAdditionalRoutes(routes, for: sourceID, probe: endpointProbe),
               let winner = baseline.first(where: { candidates[$0].kind == kind }) {
                probeVerifiedIndex = winner
                return [winner] + baseline.filter { $0 != winner }
            }
            return baseline
        }
        if let backedOffIndex = baseline.first(where: isBackedOff) {
            guard !probeable.isEmpty, !Task.isCancelled else { return baseline }
            if let winner = await firstReachableCandidate(among: probeable, minimumTargets: 1) {
                return [winner] + baseline.filter { $0 != winner }
            }
            // Nothing else answers either (at home without NAT hairpinning, for
            // example). Then the private route is still the best bet.
            let unprobeable = baseline.filter {
                $0 != backedOffIndex && candidates[$0].endpoint?.normalized.isUsable != true
            }
            guard unprobeable.isEmpty, !Task.isCancelled else { return baseline }
            return [backedOffIndex] + baseline.filter { $0 != backedOffIndex }
        }
        guard probeable.count > 1, !Task.isCancelled else { return baseline }
        guard let winner = await firstReachableCandidate(among: probeable) else { return baseline }
        probeVerifiedIndex = winner
        return [winner] + baseline.filter { $0 != winner }
    }

    /// A TCP probe carries no credentials and no service side effects, so racing
    /// the endpoints is safe. The winner still has to complete its own
    /// authenticated handshake before the route counts as usable.
    private func firstReachableCandidate(among indices: [Int], minimumTargets: Int = 2) async -> Int? {
        let probe = endpointProbe
        let headStart = Self.probeRaceHeadStart
        let targets: [(index: Int, endpoint: SourceConnectionEndpoint)] = indices.compactMap { index in
            guard let endpoint = candidates[index].endpoint else { return nil }
            return (index, endpoint)
        }
        guard targets.count >= minimumTargets else { return nil }
        return await withTaskGroup(of: Int?.self, returning: Int?.self) { group in
            for (offset, target) in targets.enumerated() {
                let delay = Double(offset) * headStart
                group.addTask {
                    if delay > 0 {
                        do {
                            try await Task.sleep(
                                nanoseconds: (delay * 1_000_000_000).finiteUInt64(or: 300_000_000)
                            )
                        } catch {
                            return nil
                        }
                    }
                    do {
                        try await probe(target.endpoint)
                        return target.index
                    } catch {
                        return nil
                    }
                }
            }
            for await result in group {
                if let result {
                    group.cancelAll()
                    return result
                }
            }
            return nil
        }
    }

    private func connectCandidate(at index: Int) async throws {
        try Task.checkCancellation()
        let candidate = candidates[index]
        let provenReachable = probeVerifiedIndex == index
        probeVerifiedIndex = nil
        if candidate.kind == .localAddress, let endpoint = candidate.endpoint, !provenReachable {
            let revision = selectionRevision
            let generation = await runtime.routeGeneration()
            do {
                try await endpointProbe(endpoint)
            } catch {
                throw EndpointProbeFailure(underlying: error, generation: generation, selectionRevision: revision)
            }
        }
        try Task.checkCancellation()
        // TCP reachability is deliberately not treated as success. Each
        // connector must still complete its authenticated, protocol-specific
        // handshake before the route is recorded or shown as active.
        if let timeout = handshakeTimeout(candidate.kind, candidates.map(\.kind)) {
            do {
                try await Self.withHandshakeTimeout(seconds: timeout) {
                    try await candidate.connector.connect()
                }
            } catch is HandshakeDeadlineExceeded {
                // Record the cooldown before tearing the login down: another
                // caller may have joined this login, and the cancellation it
                // receives must already find the verdict in the runtime.
                if candidate.kind == .localAddress, candidates.count > 1 {
                    let interval = await runtime.recordLocalHandshakeFailure(for: sourceID)
                    plog("Source local handshake failed; using alternative route source=\(sourceID.prefix(8)) reason=deadline backoff=\(Int(interval))s")
                }
                await candidate.connector.disconnect()
                plog("Source route handshake deadline source=\(sourceID.prefix(8)) kind=\(candidate.kind.rawValue)")
                throw HandshakeDeadlineExceeded()
            } catch {
                if let sourceError = error as? SourceError, case .timeout = sourceError {
                    await candidate.connector.disconnect()
                    plog(
                        "⏱️ Source route handshake timed out source="
                            + "\(sourceID.prefix(8))… kind=\(candidate.kind.rawValue)"
                    )
                }
                throw error
            }
        } else {
            try await candidate.connector.connect()
        }
        try Task.checkCancellation()
    }

    /// Decides whether a failed handshake may move on to the next candidate.
    ///
    /// A handshake is not a business operation, so trying another route cannot
    /// replay anything. A private route that stalled, dropped or failed TLS
    /// while an alternative exists moves on whatever a TCP probe says — a VPN
    /// or proxy in TUN mode completes that probe on the device itself — and
    /// its cooldown is recorded in the shared runtime so the playback, scan
    /// and write-back connectors all skip it. Authentication, trust decisions
    /// and cancellation still end the attempt.
    private func prepareConnectionFallback(after error: Error, at index: Int) async throws {
        try Task.checkCancellation()
        let candidate = candidates[index]
        let hasAlternative = candidates.indices.contains { $0 != index }
        // The deadline path recorded its cooldown and disconnected already.
        if error is HandshakeDeadlineExceeded { return }
        if let probeFailure = error as? EndpointProbeFailure {
            let underlying = probeFailure.underlying
            guard isTransportFailure(underlying) else { throw underlying }
            let generation = await runtime.routeGeneration()
            let hasCurrentProbeFailure = probeFailure.generation == generation
                && probeFailure.selectionRevision == selectionRevision
            if !hasCurrentProbeFailure {
                guard await canFailOver(after: underlying, at: index) else { throw underlying }
            }
            try Task.checkCancellation()
            await candidate.connector.disconnect()
            await recordNetworkFailure(of: candidate.kind, error: underlying)
            return
        }
        if candidate.kind == .localAddress, hasAlternative {
            if isStalledHandshake(error) {
                await noteLocalHandshakeStall(at: index, error: error)
                return
            }
            // Another caller's handshake deadline tears down a login this
            // caller had joined; that cancellation is its verdict, not ours.
            let nsError = error as NSError
            if error is CancellationError
                || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled),
               await runtime.isLocalRouteBackedOff(for: sourceID) {
                return
            }
        }
        guard isTransportFailure(error) else { throw error }
        try Task.checkCancellation()
        await candidate.connector.disconnect()
        if hasAlternative {
            let failure = error as NSError
            plog("Source route handshake failed; trying next route source=\(sourceID.prefix(8)) kind=\(candidate.kind.rawValue) error=\(failure.domain)/\(failure.code)")
            // Remote routes: only forget this route as the active one. Their
            // ordering is not throttled by a cooldown.
            await runtime.recordFailure(
                of: candidate.kind,
                for: sourceID,
                reason: SourceRouteFailureReason.classify(error)
            )
        }
    }

    private func noteLocalHandshakeStall(at index: Int, error: Error) async {
        let interval = await runtime.recordLocalHandshakeFailure(for: sourceID)
        await candidates[index].connector.disconnect()
        let failure = error as NSError
        let reason = "\(failure.domain)/\(failure.code)"
        plog("Source local handshake failed; using alternative route source=\(sourceID.prefix(8)) reason=\(reason) backoff=\(Int(interval))s")
    }

    /// A connector's own timeout, a dropped connection, a TLS failure or a
    /// transport error during the handshake.
    private func isStalledHandshake(_ error: Error) -> Bool {
        guard !Task.isCancelled else { return false }
        if let sourceError = error as? SourceError, case .timeout = sourceError { return true }
        if error is FnMusicSource.LoginTimeoutError { return true }
        return isTransportFailure(error) || SourceNetworkFailurePolicy.isStalledHandshake(error)
    }

    /// A task-group timeout waits for a non-cooperative losing child before it
    /// can return. This one-shot race returns immediately, then cancellation and
    /// the router's normal `disconnect()` path tear down the losing connector.
    private nonisolated static func withHandshakeTimeout(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        let race = CancellableResultRace<Void>()
        let operationTask = Task<Void, Never> {
            do {
                _ = race.resolve(.success(try await operation()))
            } catch {
                _ = race.resolve(.failure(error))
            }
        }
        let timeoutTask = Task<Void, Never> {
            do {
                let nanoseconds = (max(0.1, seconds) * 1_000_000_000)
                    .finiteUInt64(or: 100_000_000)
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            // A connector may be waiting for service work or a trust prompt.
            // Its overall deadline is not proof that the network is unreachable.
            if race.resolve(.failure(HandshakeDeadlineExceeded())) {
                operationTask.cancel()
            }
        }

        try await withTaskCancellationHandler {
            defer { timeoutTask.cancel() }
            return try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                if Task.isCancelled, race.cancel() {
                    operationTask.cancel()
                    timeoutTask.cancel()
                }
            }
        } onCancel: {
            if race.cancel() {
                operationTask.cancel()
                timeoutTask.cancel()
            }
        }
    }

    private func attemptRead<T: Sendable>(
        _ operation: @Sendable (any MusicSourceConnector) async throws -> T,
        excluding initialExcluded: Set<Int>,
        initialError: Error
    ) async throws -> (value: T, routeIndex: Int) {
        var excluded = initialExcluded
        var lastError = initialError

        while excluded.count < candidates.count {
            let index: Int
            do {
                index = try await connectedIndex(excluding: excluded)
            } catch {
                throw error
            }

            do {
                return (try await operation(candidates[index].connector), index)
            } catch {
                lastError = error
                guard await canLeaveRoute(after: error, at: index) else { throw error }
                await retireFailedRoute(at: index, error: error)
                excluded.insert(index)
            }
        }
        throw lastError
    }

    private func retireFailedRoute(at index: Int, error: any Error) async {
        let kind = candidates[index].kind
        if activeIndex == index {
            activeIndex = nil
            await routeDidChange(nil)
        }
        await candidates[index].connector.disconnect()
        await recordNetworkFailure(of: kind, error: error)
    }

    private func recordNetworkFailure(of kind: SourceConnectionCandidateKind, error: any Error) async {
        let failure = error as NSError
        let reason = SourceRouteFailureReason.classify(error)
        plog("Source route network failure source=\(sourceID.prefix(8)) kind=\(kind.rawValue) error=\(failure.domain)/\(failure.code) reason=\(reason.rawValue) endpointProbe=unreachable")
        await runtime.recordFailure(of: kind, for: sourceID, reason: reason)
    }

    /// Request-stage decision. A private route with an alternative leaves on
    /// any transport failure or stalled exchange (-1001/-1005/-1200) of its
    /// own endpoint, whatever a TCP probe says: a VPN or proxy in TUN mode
    /// answers that probe on the device itself, and a connector whose session
    /// was already established skips the handshake that would have caught it.
    /// Public and relay routes, and single-route sources, still need an
    /// independent probe, because a CDN, a transcoder or one lost socket can
    /// fail a request on a healthy route.
    private func canLeaveRoute(after error: Error, at index: Int) async -> Bool {
        if isStalledLocalRequest(error, at: index) {
            let interval = await runtime.recordLocalHandshakeFailure(for: sourceID)
            let failure = error as NSError
            plog("Source local route stalled; using alternative route source=\(sourceID.prefix(8)) error=\(failure.domain)/\(failure.code) backoff=\(Int(interval))s")
            return true
        }
        return await canFailOver(after: error, at: index)
    }

    private func isStalledLocalRequest(_ error: Error, at index: Int) -> Bool {
        guard !Task.isCancelled,
              candidates[index].kind == .localAddress,
              candidates.indices.contains(where: { $0 != index }) else { return false }
        // A failure reported for another host (artwork CDN, redirect target)
        // says nothing about the private route.
        if let failingURL = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL,
           let failingHost = failingURL.host,
           let endpointHost = candidates[index].endpoint?.normalized.host,
           NetworkHostAuthority.canonicalHost(failingHost).lowercased()
            != NetworkHostAuthority.canonicalHost(endpointHost).lowercased() {
            return false
        }
        return isTransportFailure(error) || SourceNetworkFailurePolicy.isStalledHandshake(error)
    }

    private func canFailOver(after error: Error, at index: Int) async -> Bool {
        guard isTransportFailure(error) else { return false }
        let revision = selectionRevision
        let generation = await runtime.routeGeneration()
        let unreachable = await SourceNetworkFailurePolicy.endpointIsUnreachable(
            candidates[index].endpoint,
            probe: endpointProbe
        )
        let currentGeneration = await runtime.routeGeneration()
        guard revision == selectionRevision, generation == currentGeneration else { return false }
        if !unreachable, !Task.isCancelled {
            let failure = error as NSError
            plog("Source request failed; route retained source=\(sourceID.prefix(8)) kind=\(candidates[index].kind.rawValue) error=\(failure.domain)/\(failure.code)")
        }
        return unreachable
    }

    private func isTransportFailure(_ error: Error) -> Bool {
        guard !Task.isCancelled else { return false }
        return SourceTransportFailure.isTransportFailure(error)
    }
}

/// Connection-level failures of a source request, including the NIO errors
/// thrown by the plain-socket transport. Shared by route failover and the
/// playback chunk retry so both agree on what a dropped connection is.
enum SourceTransportFailure {
    static func isTransportFailure(_ error: any Error) -> Bool {
        if let ioError = error as? IOError {
            return SourceNetworkFailurePolicy.isNetworkFailure(
                NSError(domain: NSPOSIXErrorDomain, code: Int(ioError.errnoCode))
            )
        }
        if let channelError = error as? ChannelError {
            switch channelError {
            case .connectTimeout, .writeHostUnreachable, .eof: return true
            default: return false
            }
        }
        if let addressError = error as? SocketAddressError, case .unknown = addressError {
            return true
        }
        return SourceNetworkFailurePolicy.isNetworkFailure(error)
    }
}

protocol RoutedConnectorProxy: MusicSourceConnector {
    var routing: SourceConnectionRouter { get }
    var routedSupportsSidecarWriting: Bool { get }
    var routedPreferredDeleteBatchSize: Int { get }
}

extension RoutedConnectorProxy {
    var supportsSidecarWriting: Bool { routedSupportsSidecarWriting }
    var directoryListingConcurrency: Int { routing.directoryListingConcurrency }
    var preferredDeleteBatchSize: Int { routedPreferredDeleteBatchSize }

    func canRenameSongFile(_ song: Song) async -> Bool {
        (try? await routing.withRead { await $0.canRenameSongFile(song) }) ?? false
    }

    func renameSongFile(_ song: Song, stem: String) async throws -> SongFileRenameResult {
        try await routing.withMutation { try await $0.renameSongFile(song, stem: stem) }
    }

    func canMutateDirectories() async -> Bool {
        (try? await routing.withRead { await $0.canMutateDirectories() }) ?? false
    }

    func fileMutationRootPath() async throws -> String? {
        try await routing.withRead { try await $0.fileMutationRootPath() }
    }

    func renameDirectory(at path: String, to newPath: String) async throws {
        try await routing.withMutation { try await $0.renameDirectory(at: path, to: newPath) }
    }

    func deleteDirectory(at path: String) async throws {
        try await routing.withMutation { try await $0.deleteDirectory(at: path) }
    }

    func moveItem(at path: String, to newPath: String, isDirectory: Bool) async throws {
        try await routing.withMutation { try await $0.moveItem(at: path, to: newPath, isDirectory: isDirectory) }
    }

    func copyFileWithoutReplacing(at path: String, to newPath: String) async throws {
        try await routing.withMutation { try await $0.copyFileWithoutReplacing(at: path, to: newPath) }
    }

    func fetchServerCatalogScanStatus(changedSince: Date?) async throws -> ServerCatalogScanStatus {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerCatalogChangeDetectingConnector else {
                throw SourceError.connectionFailed("Server catalogue status unavailable")
            }
            return try await provider.fetchServerCatalogScanStatus(changedSince: changedSince)
        }
    }

    func searchServerSongs(query: String, limit: Int) async throws -> [Song] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerSongSearchingConnector else {
                return []
            }
            return try await provider.searchServerSongs(query: query, limit: limit)
        }
    }

    func takeCatalogDriftObservation() async -> Bool {
        await routing.takeCatalogDriftObservation()
    }

    /// 支持往服务端歌单加歌的源, 它们的代理都靠这一份转发; 代理只需要声明
    /// `ServerPlaylistAppendingConnector`。漏声明时双地址的源加歌会被当成「不支持」。
    func appendToServerPlaylist(id: String, itemIDs: [String]) async throws -> ServerPlaylist {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerPlaylistAppendingConnector else {
                throw SourceError.connectionFailed("Server playlist connector unavailable")
            }
            return try await provider.appendToServerPlaylist(id: id, itemIDs: itemIDs)
        }
    }

    func createServerPlaylist(named name: String) async throws -> ServerPlaylist {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerPlaylistCreatingConnector else {
                throw ServerPlaylistAppendError.creationUnsupported
            }
            return try await provider.createServerPlaylist(named: name)
        }
    }

    func takeObservedServerRatings() async -> [String: Int] {
        await routing.takeObservedServerRatings()
    }

    func takeObservedServerLibraries() async -> [ServerLibraryDescriptor]? {
        await routing.takeObservedServerLibraries()
    }

    func connect() async throws { try await routing.connect() }
    func disconnect() async { await routing.disconnect() }

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        try await routing.withRead { try await $0.listFiles(at: path) }
    }

    func localURL(for path: String) async throws -> URL {
        try await routing.withRead { try await $0.localURL(for: path) }
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let routed = try await routing.withReadAndRoute { try await $0.streamData(for: path) }
        return observingDeferredReadErrors(in: routed.value, routeIndex: routed.routeIndex)
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        let routed = try await routing.withReadAndRoute { try await $0.scanAudioFiles(from: path) }
        return observingDeferredReadErrors(in: routed.value, routeIndex: routed.routeIndex)
    }

    func scanCueSheets(from path: String) async throws -> AsyncThrowingStream<RemoteCueSheetItem, Error> {
        let routed = try await routing.withReadAndRoute { try await $0.scanCueSheets(from: path) }
        return observingDeferredReadErrors(in: routed.value, routeIndex: routed.routeIndex)
    }

    func streamingURL(for path: String) async throws -> URL? {
        try await routing.withRead { try await $0.streamingURL(for: path) }
    }

    func streamingURL(for path: String, transcode plan: SourceTranscodePlan) async throws -> URL? {
        try await routing.streamingURL(for: path, transcode: plan)
    }

    func imageURL(for path: String) async throws -> URL? {
        try await routing.withRead { try await $0.imageURL(for: path) }
    }

    func originalArtworkURL(for path: String) async throws -> URL? {
        try await routing.withRead { try await $0.originalArtworkURL(for: path) }
    }

    func fetchArtworkData(
        for reference: String,
        maximumBytes: Int,
        purpose: ArtworkFetchPurpose
    ) async throws -> Data? {
        try await routing.withRead {
            try await $0.fetchArtworkData(
                for: reference,
                maximumBytes: maximumBytes,
                purpose: purpose
            )
        }
    }

    func writeFile(data: Data, to path: String) async throws {
        try await routing.withMutation { try await $0.writeFile(data: data, to: path) }
    }

    func writeFile(data: Data, to path: String, priority: RangeFetchPriority) async throws {
        try await routing.withMutation {
            try await $0.writeFile(data: data, to: path, priority: priority)
        }
    }

    func writeLyricsSidecar(
        data: Data,
        target: LyricsSidecarTarget,
        priority: RangeFetchPriority
    ) async throws -> LyricsSidecarWriteReceipt {
        try await routing.withMutation {
            try await $0.writeLyricsSidecar(
                data: data,
                target: target,
                priority: priority
            )
        }
    }

    func verifySidecarWrite(data: Data, at path: String) async throws {
        try await routing.withRead {
            try await $0.verifySidecarWrite(data: data, at: path)
        }
    }

    func writeEmbeddedMetadata(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit,
        writesTextTags: Bool
    ) async throws -> EmbeddedMetadataWritebackResult {
        try await routing.withMutation {
            try await $0.writeEmbeddedMetadata(
                original: original,
                updated: updated,
                coverData: coverData,
                lyrics: lyrics,
                writesTextTags: writesTextTags
            )
        }
    }

    func writeEmbeddedPictures(_ edits: [String: Data], for song: Song) async throws -> EmbeddedMetadataWritebackResult {
        try await routing.withMutation { try await $0.writeEmbeddedPictures(edits, for: song) }
    }

    func writeEmbeddedComment(
        _ comment: EmbeddedLyricsEdit,
        for song: Song
    ) async throws -> EmbeddedMetadataWritebackResult {
        try await routing.withMutation {
            try await $0.writeEmbeddedComment(comment, for: song)
        }
    }

    func writeEmbeddedAssets(
        original: Song,
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit,
        policy: EmbeddedAssetWritePolicy
    ) async throws -> EmbeddedMetadataWritebackResult {
        try await routing.withMutation {
            try await $0.writeEmbeddedAssets(original: original, coverData: coverData, lyrics: lyrics, policy: policy)
        }
    }

    func embeddedMetadataSnapshot(for path: String) async throws -> EmbeddedMetadataFileSnapshot {
        try await routing.withMutation { try await $0.embeddedMetadataSnapshot(for: path) }
    }

    func deleteFile(at path: String) async throws {
        try await routing.withMutation { try await $0.deleteFile(at: path) }
    }

    func deleteFiles(at paths: [String]) async throws {
        try await routing.withMutation { try await $0.deleteFiles(at: paths) }
    }

    func countAudioFiles(in path: String) async throws -> Int {
        try await routing.withRead { try await $0.countAudioFiles(in: path) }
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await routing.withRead {
            try await $0.fetchRange(path: path, offset: offset, length: length)
        }
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        try await routing.withRead {
            try await $0.fetchRange(
                path: path,
                offset: offset,
                length: length,
                priority: priority
            )
        }
    }

    func fetchMetadataRange(
        path: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        try await routing.withRead {
            try await $0.fetchMetadataRange(
                path: path,
                offset: offset,
                length: length,
                intent: intent
            )
        }
    }

    func prefetchMetadata(paths: [String]) async {
        _ = try? await routing.withRead { connector in
            await connector.prefetchMetadata(paths: paths)
        }
    }

    func observingDeferredReadErrors<Element: Sendable>(
        in stream: AsyncThrowingStream<Element, Error>,
        routeIndex: Int
    ) -> AsyncThrowingStream<Element, Error> {
        let routing = routing
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await element in stream {
                        try Task.checkCancellation()
                        continuation.yield(element)
                    }
                    continuation.finish()
                } catch {
                    await routing.noteDeferredReadFailure(error, routeIndex: routeIndex)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }
}

private struct RoutedMusicSourceConnector: RoutedConnectorProxy, OpenListSTRMResolvingConnector,
    LyricsSidecarTargetResolving, CatalogDriftReportingConnector {
    let sourceID: String
    let routing: SourceConnectionRouter
    let routedSupportsSidecarWriting: Bool
    let routedPreferredDeleteBatchSize: Int

    func lyricsSidecarTarget(
        for song: Song,
        request: LyricsDocumentRequest
    ) async throws -> LyricsSidecarTarget {
        try await routing.withRead { connector in
            if let resolver = connector as? any LyricsSidecarTargetResolving {
                return try await resolver.lyricsSidecarTarget(for: song, request: request)
            }
            return try await LyricsSidecarTargetPolicy.resolve(
                for: song,
                using: connector,
                request: request
            )
        }
    }

    func openListSTRMURL(for reference: String) async throws -> URL? {
        try await routing.withRead { connector in
            guard let resolver = connector as? any OpenListSTRMResolvingConnector else {
                return nil
            }
            return try await resolver.openListSTRMURL(for: reference)
        }
    }

    func localOpenListSTRMURL(for reference: String) async throws -> URL {
        try await routing.withRead { connector in
            guard let resolver = connector as? any OpenListSTRMResolvingConnector else {
                throw SourceError.connectionFailed("OpenList STRM transport unavailable")
            }
            return try await resolver.localOpenListSTRMURL(for: reference)
        }
    }

    func downloadBoundedOpenListSTRM(
        for reference: String,
        maximumBytes: Int64
    ) async throws -> URL {
        try await routing.withRead { connector in
            guard let resolver = connector as? any OpenListSTRMResolvingConnector else {
                throw SourceError.connectionFailed("OpenList STRM transport unavailable")
            }
            return try await resolver.downloadBoundedOpenListSTRM(
                for: reference,
                maximumBytes: maximumBytes
            )
        }
    }

    func fetchOpenListSTRMMetadataRange(
        for reference: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        try await routing.withRead { connector in
            guard let resolver = connector as? any OpenListSTRMResolvingConnector else {
                throw SourceError.connectionFailed("OpenList STRM transport unavailable")
            }
            return try await resolver.fetchOpenListSTRMMetadataRange(
                for: reference,
                offset: offset,
                length: length,
                intent: intent
            )
        }
    }
}

private actor RoutedCatalogEnrichmentContext {
    private var current: (id: UUID, revision: String?)?
    func set(scanID: UUID, revision: String?) { current = (scanID, revision) }
    func clear(scanID: UUID) { if current?.id == scanID { current = nil } }
    func prepare(_ connector: any MusicSourceConnector) async throws {
        guard let current else { return }
        try await (connector as? any ServerCatalogEnrichingConnector)?.beginCatalogEnrichment(scanID: current.id, revision: current.revision)
    }
}

/// 服务器管理在带线路的连接器上转发给真正的那一个。
protocol RoutedServerAdminForwarding: RoutedConnectorProxy, ServerAdminConnector {}

extension RoutedServerAdminForwarding {
    func serverAdminAccess() async throws -> ServerAdmin.Access? {
        try await routing.withRead { connector in
            guard let admin = connector as? any ServerAdminConnector else { return nil }
            return try await admin.serverAdminAccess()
        }
    }

    func serverAdminUsers() async throws -> [ServerAdmin.User] {
        try await routing.withRead { connector in
            guard let admin = connector as? any ServerAdminConnector else { throw ServerAdmin.Failure.unavailable }
            return try await admin.serverAdminUsers()
        }
    }

    func serverAdminLibraries() async throws -> [ServerAdmin.Library]? {
        try await routing.withRead { connector in
            guard let admin = connector as? any ServerAdminConnector else { throw ServerAdmin.Failure.unavailable }
            return try await admin.serverAdminLibraries()
        }
    }

    func createServerAdminUser(_ draft: ServerAdmin.Draft) async throws {
        try await routing.withMutation { connector in
            guard let admin = connector as? any ServerAdminConnector else { throw ServerAdmin.Failure.unavailable }
            try await admin.createServerAdminUser(draft)
        }
    }

    func updateServerAdminUser(id: String, _ draft: ServerAdmin.Draft) async throws {
        try await routing.withMutation { connector in
            guard let admin = connector as? any ServerAdminConnector else { throw ServerAdmin.Failure.unavailable }
            try await admin.updateServerAdminUser(id: id, draft)
        }
    }

    func deleteServerAdminUser(id: String) async throws {
        try await routing.withMutation { connector in
            guard let admin = connector as? any ServerAdminConnector else { throw ServerAdmin.Failure.unavailable }
            try await admin.deleteServerAdminUser(id: id)
        }
    }
}

extension RoutedSubsonicConnector: RoutedServerAdminForwarding {}
extension RoutedMediaServerConnector: RoutedServerAdminForwarding {}

protocol RoutedServerSongPathForwarding: RoutedConnectorProxy, ServerSongPathProvidingConnector {}

extension RoutedServerSongPathForwarding {
    func fetchServerFilePath(for path: String) async throws -> String? {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerSongPathProvidingConnector else { return nil }
            return try await provider.fetchServerFilePath(for: path)
        }
    }
}

extension RoutedSubsonicConnector: RoutedServerSongPathForwarding {}
extension RoutedMediaServerConnector: RoutedServerSongPathForwarding {}
extension RoutedFnMusicConnector: RoutedServerSongPathForwarding {}
extension RoutedDaoLiYuConnector: RoutedServerSongPathForwarding {}
extension RoutedAudiobookshelfConnector: RoutedServerSongPathForwarding {}
extension RoutedTingReaderConnector: RoutedServerSongPathForwarding {}
extension RoutedSongloftConnector: RoutedServerSongPathForwarding {}
extension RoutedSynologyAudioStationConnector: RoutedServerSongPathForwarding {}

private struct RoutedSubsonicConnector: RoutedConnectorProxy, NetworkAdaptiveTranscodingConnector,
    RefreshingMetadataSongConnector, TemporaryAudioProcessingConnector,
    ServerCatalogChangeDetectingConnector, ServerCatalogScanRequestingConnector, ServerSongSearchingConnector,
    ServerCatalogEnrichingConnector, ResumablePagedSongCatalogConnector, CatalogDriftReportingConnector, ServerRatingObservingConnector,
    ServerScrobblingConnector, ServerLyricsConnector, ServerPlaylistConnector, ServerPlaylistDescriptionConnector,
    ServerPlaylistCreatingConnector, ServerPlaylistRemovingConnector, ServerPlaylistReorderingConnector,
    ServerMediaSharingConnector, ServerFavoriteConnector,
    ServerRadioConnector, ServerListeningStatsConnector, ServerRatingConnector,
    ServerCollectionFavoriteConnector, ServerAlbumRatingConnector, ServerLibraryListingConnector,
    ServerInsightReadingConnector {
    func removeFromServerPlaylist(id: String, itemIDs: Set<String>) async throws -> ServerPlaylistRemovalResult {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerPlaylistRemovingConnector else { throw URLError(.unsupportedURL) }
            return try await provider.removeFromServerPlaylist(id: id, itemIDs: itemIDs)
        }
    }

    func serverPlaylistForReordering(id: String) async throws -> ServerPlaylist {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerPlaylistReorderingConnector else { throw URLError(.unsupportedURL) }
            return try await provider.serverPlaylistForReordering(id: id)
        }
    }

    func reorderServerPlaylist(
        id: String,
        expectedTrackIDs: [String],
        orderedTrackIDs: [String]
    ) async throws -> ServerPlaylistReorderResult {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerPlaylistReorderingConnector else { throw URLError(.unsupportedURL) }
            return try await provider.reorderServerPlaylist(
                id: id, expectedTrackIDs: expectedTrackIDs, orderedTrackIDs: orderedTrackIDs
            )
        }
    }

    private let enrichmentContext = RoutedCatalogEnrichmentContext()
    let sourceID: String
    let routing: SourceConnectionRouter
    let routedSupportsSidecarWriting: Bool
    let routedPreferredDeleteBatchSize: Int

    func serverInsightOverview(
        _ kind: LibraryInsightKind,
        subjectName: String,
        for song: Song
    ) async throws -> String? {
        try await routing.withRead { connector in
            guard let reader = connector as? any ServerInsightReadingConnector else { return nil }
            return try await reader.serverInsightOverview(kind, subjectName: subjectName, for: song)
        }
    }

    func temporaryAudioProcessingURL(for path: String) async throws -> URL {
        try await routing.withRead { connector in
            guard let processor = connector as? any TemporaryAudioProcessingConnector else {
                throw SourceError.connectionFailed("Audio processing stream unavailable")
            }
            return try await processor.temporaryAudioProcessingURL(for: path)
        }
    }

    func beginCatalogEnrichment(scanID: UUID, revision: String?) async throws {
        await enrichmentContext.set(scanID: scanID, revision: revision)
        try await routing.withRead { connector in
            try await enrichmentContext.prepare(connector)
        }
    }

    func finishCatalogEnrichment(scanID: UUID, progress: (@Sendable (Int) async -> Void)?) async throws -> ServerCatalogEnrichment? {
        try await routing.withRead { connector in
            try await enrichmentContext.prepare(connector)
            return try await (connector as? any ServerCatalogEnrichingConnector)?.finishCatalogEnrichment(scanID: scanID, progress: progress)
        }
    }

    func endCatalogEnrichment(scanID: UUID) async {
        await enrichmentContext.clear(scanID: scanID)
        await routing.endCatalogEnrichment(scanID: scanID)
    }

    func takeObservedSongAlbumIDs() async -> [String: String] {
        await routing.takeObservedSongAlbumIDs()
    }

    func fetchServerLibraries() async throws -> [ServerLibraryDescriptor] {
        try await routing.withRead { connector in
            guard let lister = connector as? any ServerLibraryListingConnector else {
                throw SourceError.connectionFailed("Server library listing unavailable")
            }
            return try await lister.fetchServerLibraries()
        }
    }

    func fetchRatedServerAlbums() async throws -> [String: Int]? {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerAlbumRatingConnector else {
                throw SourceError.connectionFailed("Server album rating connector unavailable")
            }
            return try await provider.fetchRatedServerAlbums()
        }
    }

    func fetchServerAlbumRating(albumID: String) async throws -> Int? {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerAlbumRatingConnector else {
                throw SourceError.connectionFailed("Server album rating connector unavailable")
            }
            return try await provider.fetchServerAlbumRating(albumID: albumID)
        }
    }

    func setServerAlbumRating(albumID: String, rating: Int?) async throws -> Int? {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerAlbumRatingConnector else {
                throw SourceError.connectionFailed("Server album rating connector unavailable")
            }
            return try await provider.setServerAlbumRating(albumID: albumID, rating: rating)
        }
    }

    func fetchServerCollectionFavorites() async throws -> [ServerCollectionFavorite] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerCollectionFavoriteConnector else {
                throw SourceError.connectionFailed("Server collection favorite connector unavailable")
            }
            return try await provider.fetchServerCollectionFavorites()
        }
    }

    func serverCollectionMembership(songItemID: String) async throws -> ServerCollectionMembership {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerCollectionFavoriteConnector else {
                throw SourceError.connectionFailed("Server collection favorite connector unavailable")
            }
            return try await provider.serverCollectionMembership(songItemID: songItemID)
        }
    }

    func setServerCollectionFavorite(kind: LibraryFavoriteKind, itemID: String, isFavorite: Bool) async throws {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerCollectionFavoriteConnector else {
                throw SourceError.connectionFailed("Server collection favorite connector unavailable")
            }
            try await provider.setServerCollectionFavorite(kind: kind, itemID: itemID, isFavorite: isFavorite)
        }
    }

    func requestServerCatalogScan() async throws -> ServerCatalogScanRequestResult {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerCatalogScanRequestingConnector else {
                return .unsupported
            }
            return try await provider.requestServerCatalogScan()
        }
    }

    func stableSongCatalogRevision() async throws -> String? {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await scanner.stableSongCatalogRevision()
        }
    }

    func preferredSongCatalogPageSize() async throws -> Int {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await scanner.preferredSongCatalogPageSize()
        }
    }

    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            try await enrichmentContext.prepare(connector)
            return try await scanner.songCatalogPage(from: path, offset: offset, pageSize: pageSize)
        }
    }

    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            try await enrichmentContext.prepare(connector)
            return try await scanner.songCatalogPage(from: path, offset: offset)
        }
    }

    func expectedSongCatalogCount() async throws -> Int? {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                return nil
            }
            return try await scanner.expectedSongCatalogCount()
        }
    }

    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerPlaylistConnector else {
                throw SourceError.connectionFailed("Server playlist connector unavailable")
            }
            return try await provider.fetchServerPlaylists(progress: progress)
        }
    }

    func serverMediaSharingAvailability() async throws -> ServerMediaSharingAvailability {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerMediaSharingConnector else {
                return .unsupported
            }
            return try await provider.serverMediaSharingAvailability()
        }
    }

    func createServerMediaShare(
        _ request: ServerMediaShareRequest
    ) async throws -> ServerMediaShare {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerMediaSharingConnector else {
                throw ServerMediaSharingError.unsupported
            }
            return try await provider.createServerMediaShare(request)
        }
    }

    func fetchServerListeningStats() async throws -> ServerListeningStatsPayload {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerListeningStatsConnector else {
                throw SourceError.connectionFailed("Server listening statistics connector unavailable")
            }
            return try await provider.fetchServerListeningStats()
        }
    }

    func fetchServerFavorites() async throws -> ServerFavoriteSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerFavoriteConnector else {
                throw SourceError.connectionFailed("Server favorite connector unavailable")
            }
            return try await provider.fetchServerFavorites()
        }
    }

    func setServerFavorite(
        itemID: String,
        isFavorite: Bool
    ) async throws -> ServerFavoriteSnapshot {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerFavoriteConnector else {
                throw SourceError.connectionFailed("Server favorite connector unavailable")
            }
            return try await provider.setServerFavorite(
                itemID: itemID,
                isFavorite: isFavorite
            )
        }
    }

    func fetchServerRating(itemID: String) async throws -> Int? {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerRatingConnector else {
                throw SourceError.connectionFailed("Server rating connector unavailable")
            }
            return try await provider.fetchServerRating(itemID: itemID)
        }
    }

    func setServerRating(itemID: String, rating: Int?) async throws -> Int? {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerRatingConnector else {
                throw SourceError.connectionFailed("Server rating connector unavailable")
            }
            return try await provider.setServerRating(itemID: itemID, rating: rating)
        }
    }

    func fetchServerRadioStations() async throws -> ServerRadioStationSnapshot? {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerRadioConnector else { return nil }
            return try await provider.fetchServerRadioStations()
        }
    }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let routed = try await routing.withReadAndRoute { connector in
            guard let scanner = connector as? any SongScanningConnector else {
                throw SourceError.connectionFailed("Song scanner unavailable")
            }
            try await enrichmentContext.prepare(connector)
            return try await scanner.scanSongs(from: path)
        }
        return observingDeferredReadErrors(in: routed.value, routeIndex: routed.routeIndex)
    }

    func scrobble(songPath: String, submission: Bool, playedAt: Date) async throws {
        try await routing.withMutation { connector in
            guard let reporter = connector as? any ServerScrobblingConnector else {
                throw ServerPlaybackReportError.connectorUnavailable
            }
            try await reporter.scrobble(songPath: songPath, submission: submission, playedAt: playedAt)
        }
    }

    func fetchServerLyrics(for path: String) async -> String? {
        try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else { return nil }
            return await provider.fetchServerLyrics(for: path)
        }
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        (try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else {
                return .unavailable
            }
            return await provider.readServerLyrics(for: path)
        }) ?? .unavailable
    }

    func updateServerPlaylistDescription(id: String, description: String) async throws -> ServerPlaylist {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerPlaylistDescriptionConnector else {
                throw ServerPlaylistAppendError.readOnly
            }
            return try await provider.updateServerPlaylistDescription(id: id, description: description)
        }
    }

}

struct RoutedFnMusicConnector: RoutedConnectorProxy, RefreshingMetadataSongConnector,
    ServerScrobblingConnector, ServerLyricsConnector, ServerPlaylistConnector, ServerPlaylistAppendingConnector,
    ServerFavoriteConnector, MediaServerWritebackConnector,
    ServerCatalogChangeDetectingConnector, CatalogDriftReportingConnector, ServerSongSearchingConnector {
    let sourceID: String
    let routing: SourceConnectionRouter
    let routedSupportsSidecarWriting: Bool
    let routedPreferredDeleteBatchSize: Int

    func writeScrapedMetadata(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyricsLines: [LyricLine]?,
        lyricsContent: String?
    ) async -> MediaServerWritebackResult {
        do {
            return try await routing.withMutation { connector in
                guard let writer = connector as? any MediaServerWritebackConnector else {
                    throw SourceError.connectionFailed("Metadata writer unavailable")
                }
                return await writer.writeScrapedMetadata(
                    original: original,
                    updated: updated,
                    coverData: coverData,
                    lyricsLines: lyricsLines,
                    lyricsContent: lyricsContent
                )
            }
        } catch {
            return MediaServerWritebackResult(errors: [error.localizedDescription])
        }
    }

    func removeLyrics(for song: Song) async -> MediaServerWritebackResult {
        do {
            return try await routing.withMutation { connector in
                guard let writer = connector as? any MediaServerWritebackConnector else {
                    throw SourceError.connectionFailed("Metadata writer unavailable")
                }
                return await writer.removeLyrics(for: song)
            }
        } catch {
            return MediaServerWritebackResult(errors: [error.localizedDescription])
        }
    }

    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    /// 换线路重读时同一个歌单会再交出一次, 镜像按内容覆盖, 重复无害。
    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerPlaylistConnector else {
                throw SourceError.connectionFailed("Server playlist connector unavailable")
            }
            return try await provider.fetchServerPlaylists(progress: progress)
        }
    }

    func fetchServerFavorites() async throws -> ServerFavoriteSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerFavoriteConnector else {
                throw SourceError.connectionFailed("Server favorite connector unavailable")
            }
            return try await provider.fetchServerFavorites()
        }
    }

    func setServerFavorite(itemID: String, isFavorite: Bool) async throws -> ServerFavoriteSnapshot {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerFavoriteConnector else {
                throw SourceError.connectionFailed("Server favorite connector unavailable")
            }
            return try await provider.setServerFavorite(itemID: itemID, isFavorite: isFavorite)
        }
    }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let routed = try await routing.withReadAndRoute { connector in
            guard let scanner = connector as? any SongScanningConnector else {
                throw SourceError.connectionFailed("Song scanner unavailable")
            }
            return try await scanner.scanSongs(from: path)
        }
        return observingDeferredReadErrors(in: routed.value, routeIndex: routed.routeIndex)
    }

    func scrobble(songPath: String, submission: Bool, playedAt: Date) async throws {
        try await routing.withMutation { connector in
            guard let reporter = connector as? any ServerScrobblingConnector else {
                throw ServerPlaybackReportError.connectorUnavailable
            }
            try await reporter.scrobble(songPath: songPath, submission: submission, playedAt: playedAt)
        }
    }

    func fetchServerLyrics(for path: String) async -> String? {
        try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else { return nil }
            return await provider.fetchServerLyrics(for: path)
        }
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        (try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else {
                return .unavailable
            }
            return await provider.readServerLyrics(for: path)
        }) ?? .unavailable
    }
}

private struct RoutedDaoLiYuConnector: RoutedConnectorProxy, RefreshingMetadataSongConnector,
    ServerLyricsConnector, ServerScrobblingConnector, ServerPlaylistConnector, ServerPlaylistAppendingConnector,
    ServerCatalogChangeDetectingConnector, CatalogDriftReportingConnector, ServerSongSearchingConnector {
    let sourceID: String
    let routing: SourceConnectionRouter
    let routedSupportsSidecarWriting: Bool
    let routedPreferredDeleteBatchSize: Int

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let routed = try await routing.withReadAndRoute { connector in
            guard let scanner = connector as? any SongScanningConnector else {
                throw SourceError.connectionFailed("Song scanner unavailable")
            }
            return try await scanner.scanSongs(from: path)
        }
        return observingDeferredReadErrors(in: routed.value, routeIndex: routed.routeIndex)
    }

    func fetchServerLyrics(for path: String) async -> String? {
        try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else { return nil }
            return await provider.fetchServerLyrics(for: path)
        }
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        (try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else {
                return .unavailable
            }
            return await provider.readServerLyrics(for: path)
        }) ?? .unavailable
    }

    func scrobble(songPath: String, submission: Bool, playedAt: Date) async throws {
        try await routing.withMutation { connector in
            guard let reporter = connector as? any ServerScrobblingConnector else {
                throw ServerPlaybackReportError.connectorUnavailable
            }
            try await reporter.scrobble(songPath: songPath, submission: submission, playedAt: playedAt)
        }
    }

    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerPlaylistConnector else {
                throw SourceError.connectionFailed("Server playlist connector unavailable")
            }
            return try await provider.fetchServerPlaylists(progress: progress)
        }
    }
}

private struct RoutedAudiobookshelfConnector: RoutedConnectorProxy, RefreshingMetadataSongConnector,
    ServerLibraryListingConnector, ServerCatalogChangeDetectingConnector, CatalogDriftReportingConnector,
    ServerListeningProgressConnector, ServerChapterProvidingConnector, ServerTranscriptFileConnector, ServerPodcastNotesConnector {
    let sourceID: String
    let routing: SourceConnectionRouter
    let routedSupportsSidecarWriting: Bool
    let routedPreferredDeleteBatchSize: Int

    func podcastNotes(for path: String) async throws -> String? {
        try await routing.withRead { connector in
            try await (connector as? any ServerPodcastNotesConnector)?.podcastNotes(for: path)
        }
    }

    func fetchServerLyrics(for path: String) async -> String? {
        try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else { return nil }
            return await provider.fetchServerLyrics(for: path)
        }
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        (try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else {
                return .unavailable
            }
            return await provider.readServerLyrics(for: path)
        }) ?? .unavailable
    }

    func prepareServerTranscriptReload(for path: String) async -> ServerTranscriptRegistration {
        (try? await routing.withRead { connector in
            guard let provider = connector as? any ServerTranscriptFileConnector else { return .unavailable }
            return await provider.prepareServerTranscriptReload(for: path)
        }) ?? .unavailable
    }

    func serverAudioFileName(for path: String) async -> String? {
        try? await routing.withRead { connector in
            guard let provider = connector as? any ServerTranscriptFileConnector else { return nil }
            return await provider.serverAudioFileName(for: path)
        }
    }

    func fetchServerListeningProgress(for songPaths: [String]) async throws -> [ServerListeningProgress] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerListeningProgressConnector else {
                throw SourceError.connectionFailed("Server listening progress unavailable")
            }
            return try await provider.fetchServerListeningProgress(for: songPaths)
        }
    }

    func fetchServerBookListeningProgress(containing songPath: String) async throws -> [ServerListeningProgress] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerListeningProgressConnector else {
                throw SourceError.connectionFailed("Server listening progress unavailable")
            }
            return try await provider.fetchServerBookListeningProgress(containing: songPath)
        }
    }

    func reportListeningProgress(songPath: String, position: TimeInterval, duration: TimeInterval, isFinished: Bool) async throws {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerListeningProgressConnector else {
                throw SourceError.connectionFailed("Server listening progress unavailable")
            }
            try await provider.reportListeningProgress(
                songPath: songPath,
                position: position,
                duration: duration,
                isFinished: isFinished
            )
        }
    }

    func fetchServerChapters(songPath: String) async throws -> [MediaChapter] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerChapterProvidingConnector else { return [] }
            return try await provider.fetchServerChapters(songPath: songPath)
        }
    }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let routed = try await routing.withReadAndRoute { connector in
            guard let scanner = connector as? any SongScanningConnector else {
                throw SourceError.connectionFailed("Song scanner unavailable")
            }
            return try await scanner.scanSongs(from: path)
        }
        return observingDeferredReadErrors(in: routed.value, routeIndex: routed.routeIndex)
    }

    func fetchServerLibraries() async throws -> [ServerLibraryDescriptor] {
        try await routing.withRead { connector in
            guard let lister = connector as? any ServerLibraryListingConnector else {
                throw SourceError.connectionFailed("Server library listing unavailable")
            }
            return try await lister.fetchServerLibraries()
        }
    }
}

private struct RoutedTingReaderConnector: RoutedConnectorProxy, RefreshingMetadataSongConnector,
    ServerLibraryListingConnector, ServerCatalogChangeDetectingConnector, ServerListeningProgressConnector,
    ServerPlaylistConnector, ServerBookFavoriteConnector, RemoteFileSizeProvidingConnector, TingReaderProgressConnector,
    ServerSpokenWordIntroOutroConnector {
    let sourceID: String
    let routing: SourceConnectionRouter
    let routedSupportsSidecarWriting: Bool
    let routedPreferredDeleteBatchSize: Int

    func fetchRecentListeningProgress() async throws -> [TingReaderListeningProgress] {
        try await routing.withRead { connector in
            guard let provider = connector as? any TingReaderProgressConnector else {
                throw SourceError.connectionFailed("Server listening progress unavailable")
            }
            return try await provider.fetchRecentListeningProgress()
        }
    }

    func remoteFileSize(forPath path: String) async throws -> Int64? {
        try await routing.withRead { connector in
            guard let provider = connector as? any RemoteFileSizeProvidingConnector else { return nil }
            return try await provider.remoteFileSize(forPath: path)
        }
    }

    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    /// 换线路重读时同一个书单会再交出一次, 镜像按内容覆盖, 重复无害。
    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerPlaylistConnector else {
                throw SourceError.connectionFailed("Server playlist connector unavailable")
            }
            return try await provider.fetchServerPlaylists(progress: progress)
        }
    }

    func fetchServerBookFavorites() async throws -> Set<String> {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerBookFavoriteConnector else {
                throw SourceError.connectionFailed("Server book favorites unavailable")
            }
            return try await provider.fetchServerBookFavorites()
        }
    }

    func setServerBookFavorite(bookID: String, isFavorite: Bool) async throws {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerBookFavoriteConnector else {
                throw SourceError.connectionFailed("Server book favorites unavailable")
            }
            try await provider.setServerBookFavorite(bookID: bookID, isFavorite: isFavorite)
        }
    }

    func fetchServerListeningProgress(for songPaths: [String]) async throws -> [ServerListeningProgress] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerListeningProgressConnector else {
                throw SourceError.connectionFailed("Server listening progress unavailable")
            }
            return try await provider.fetchServerListeningProgress(for: songPaths)
        }
    }

    func fetchServerBookListeningProgress(containing songPath: String) async throws -> [ServerListeningProgress] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerListeningProgressConnector else {
                throw SourceError.connectionFailed("Server listening progress unavailable")
            }
            return try await provider.fetchServerBookListeningProgress(containing: songPath)
        }
    }

    func fetchSpokenWordIntroOutro(songPath: String) async throws -> SpokenWordIntroOutro? {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerSpokenWordIntroOutroConnector else { return nil }
            return try await provider.fetchSpokenWordIntroOutro(songPath: songPath)
        }
    }

    func reportListeningProgress(songPath: String, position: TimeInterval, duration: TimeInterval, isFinished: Bool) async throws {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerListeningProgressConnector else {
                throw SourceError.connectionFailed("Server listening progress unavailable")
            }
            try await provider.reportListeningProgress(
                songPath: songPath,
                position: position,
                duration: duration,
                isFinished: isFinished
            )
        }
    }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let routed = try await routing.withReadAndRoute { connector in
            guard let scanner = connector as? any SongScanningConnector else {
                throw SourceError.connectionFailed("Song scanner unavailable")
            }
            return try await scanner.scanSongs(from: path)
        }
        return observingDeferredReadErrors(in: routed.value, routeIndex: routed.routeIndex)
    }

    func fetchServerLibraries() async throws -> [ServerLibraryDescriptor] {
        try await routing.withRead { connector in
            guard let lister = connector as? any ServerLibraryListingConnector else {
                throw SourceError.connectionFailed("Server library listing unavailable")
            }
            return try await lister.fetchServerLibraries()
        }
    }
}

private struct RoutedSongloftConnector: RoutedConnectorProxy, RefreshingMetadataSongConnector,
    ServerLyricsConnector, ServerPlaylistConnector, ServerPlaylistAppendingConnector, ServerFavoriteConnector,
    ServerScrobblingConnector, ServerRadioConnector, ServerRadioStreamResolvingConnector,
    ServerCatalogChangeDetectingConnector, CatalogDriftReportingConnector, ServerSongSearchingConnector {
    let sourceID: String
    let routing: SourceConnectionRouter
    let routedSupportsSidecarWriting: Bool
    let routedPreferredDeleteBatchSize: Int

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let routed = try await routing.withReadAndRoute { connector in
            guard let scanner = connector as? any SongScanningConnector else {
                throw SourceError.connectionFailed("Song scanner unavailable")
            }
            return try await scanner.scanSongs(from: path)
        }
        return observingDeferredReadErrors(in: routed.value, routeIndex: routed.routeIndex)
    }

    func fetchServerLyrics(for path: String) async -> String? {
        try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else { return nil }
            return await provider.fetchServerLyrics(for: path)
        }
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        (try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else {
                return .unavailable
            }
            return await provider.readServerLyrics(for: path)
        }) ?? .unavailable
    }

    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerPlaylistConnector else { throw SongloftServiceError.invalidResponse }
            return try await provider.fetchServerPlaylists(progress: progress)
        }
    }

    func fetchServerFavorites() async throws -> ServerFavoriteSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerFavoriteConnector else { throw SongloftServiceError.invalidResponse }
            return try await provider.fetchServerFavorites()
        }
    }

    func setServerFavorite(itemID: String, isFavorite: Bool) async throws -> ServerFavoriteSnapshot {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerFavoriteConnector else { throw SongloftServiceError.invalidResponse }
            return try await provider.setServerFavorite(itemID: itemID, isFavorite: isFavorite)
        }
    }

    func scrobble(songPath: String, submission: Bool, playedAt: Date) async throws {
        try await routing.withMutation { connector in
            guard let reporter = connector as? any ServerScrobblingConnector else {
                throw ServerPlaybackReportError.connectorUnavailable
            }
            try await reporter.scrobble(songPath: songPath, submission: submission, playedAt: playedAt)
        }
    }

    func fetchServerRadioStations() async throws -> ServerRadioStationSnapshot? {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerRadioConnector else { throw SongloftServiceError.invalidResponse }
            return try await provider.fetchServerRadioStations()
        }
    }

    func resolveServerRadioStream(stationID: String, forceRefresh: Bool) async throws -> URL {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerRadioStreamResolvingConnector else { throw SongloftServiceError.invalidResponse }
            return try await provider.resolveServerRadioStream(stationID: stationID, forceRefresh: forceRefresh)
        }
    }

}

/// 群晖 Audio Station 的多路由包装。能力发现都走 `as?`,这里漏转发一个协议,
/// 那项功能就会在「内网 + QuickConnect」这种配置下静默失效 —— 与
/// `SynologyAudioStationSource` 遵循的协议逐一对应。
private struct RoutedSynologyAudioStationConnector: RoutedConnectorProxy, RefreshingMetadataSongConnector,
    ServerLyricsConnector, ServerPlaylistConnector, ServerPlaylistCreatingConnector, ServerRatingConnector,
    ServerRadioConnector,
    ServerCatalogChangeDetectingConnector, CatalogDriftReportingConnector, ServerRatingObservingConnector,
    ServerSongSearchingConnector {
    let sourceID: String
    let routing: SourceConnectionRouter
    let routedSupportsSidecarWriting: Bool
    let routedPreferredDeleteBatchSize: Int

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let routed = try await routing.withReadAndRoute { connector in
            guard let scanner = connector as? any SongScanningConnector else {
                throw SourceError.connectionFailed("Song scanner unavailable")
            }
            return try await scanner.scanSongs(from: path)
        }
        return observingDeferredReadErrors(in: routed.value, routeIndex: routed.routeIndex)
    }

    func fetchServerLyrics(for path: String) async -> String? {
        try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else { return nil }
            return await provider.fetchServerLyrics(for: path)
        }
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        (try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else {
                return .unavailable
            }
            return await provider.readServerLyrics(for: path)
        }) ?? .unavailable
    }

    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerPlaylistConnector else {
                throw SourceError.connectionFailed("Server playlist connector unavailable")
            }
            return try await provider.fetchServerPlaylists(progress: progress)
        }
    }

    func fetchServerRadioStations() async throws -> ServerRadioStationSnapshot? {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerRadioConnector else { return nil }
            return try await provider.fetchServerRadioStations()
        }
    }

    func fetchServerRating(itemID: String) async throws -> Int? {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerRatingConnector else {
                throw SourceError.connectionFailed("Server rating connector unavailable")
            }
            return try await provider.fetchServerRating(itemID: itemID)
        }
    }

    func setServerRating(itemID: String, rating: Int?) async throws -> Int? {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerRatingConnector else {
                throw SourceError.connectionFailed("Server rating connector unavailable")
            }
            return try await provider.setServerRating(itemID: itemID, rating: rating)
        }
    }
}

private struct RoutedMediaServerConnector: RoutedConnectorProxy, RefreshingMetadataSongConnector,
    MediaServerWritebackConnector, ServerLyricsConnector, ServerPlaylistConnector, ServerPlaylistDescriptionConnector, ServerPlaylistCreatingConnector,
    ServerFavoriteConnector, IncrementalSongCatalogConnector,
    ServerRadioConnector, ServerRadioStreamResolvingConnector, ServerListeningStatsConnector,
    ServerCatalogChangeDetectingConnector, CatalogDriftReportingConnector,
    ServerCollectionFavoriteConnector, ServerLibraryListingConnector, ServerScrobblingConnector,
    ServerSongSearchingConnector {
    let sourceID: String
    let routing: SourceConnectionRouter
    let routedSupportsSidecarWriting: Bool
    let routedPreferredDeleteBatchSize: Int
    let serverLyricsCapabilities: ServerLyricsCapabilities

    func scrobble(songPath: String, submission: Bool, playedAt: Date) async throws {
        try await routing.withMutation { connector in
            guard let reporter = connector as? any ServerScrobblingConnector else {
                throw ServerPlaybackReportError.connectorUnavailable
            }
            try await reporter.scrobble(songPath: songPath, submission: submission, playedAt: playedAt)
        }
    }

    func fetchServerLibraries() async throws -> [ServerLibraryDescriptor] {
        try await routing.withRead { connector in
            guard let lister = connector as? any ServerLibraryListingConnector else {
                throw SourceError.connectionFailed("Server library listing unavailable")
            }
            return try await lister.fetchServerLibraries()
        }
    }

    func fetchServerCollectionFavorites() async throws -> [ServerCollectionFavorite] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerCollectionFavoriteConnector else {
                throw SourceError.connectionFailed("Server collection favorite connector unavailable")
            }
            return try await provider.fetchServerCollectionFavorites()
        }
    }

    func serverCollectionMembership(songItemID: String) async throws -> ServerCollectionMembership {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerCollectionFavoriteConnector else {
                throw SourceError.connectionFailed("Server collection favorite connector unavailable")
            }
            return try await provider.serverCollectionMembership(songItemID: songItemID)
        }
    }

    func setServerCollectionFavorite(kind: LibraryFavoriteKind, itemID: String, isFavorite: Bool) async throws {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerCollectionFavoriteConnector else {
                throw SourceError.connectionFailed("Server collection favorite connector unavailable")
            }
            try await provider.setServerCollectionFavorite(kind: kind, itemID: itemID, isFavorite: isFavorite)
        }
    }

    func stableSongCatalogRevision() async throws -> String? {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await scanner.stableSongCatalogRevision()
        }
    }

    func preferredSongCatalogPageSize() async throws -> Int {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await scanner.preferredSongCatalogPageSize()
        }
    }

    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await scanner.songCatalogPage(from: path, offset: offset, pageSize: pageSize)
        }
    }

    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await scanner.songCatalogPage(from: path, offset: offset)
        }
    }

    func expectedSongCatalogCount() async throws -> Int? {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                return nil
            }
            return try await scanner.expectedSongCatalogCount()
        }
    }

    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownSongs: [Song], progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges {
        try await routing.withRead { connector in
            guard let scanner = connector as? any IncrementalSongCatalogConnector else { throw PagedSongCatalogError.unavailable }
            return try await scanner.songCatalogChanges(since: marker, knownSongs: knownSongs, progress: progress)
        }
    }

    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)], progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges {
        try await routing.withRead { connector in
            guard let scanner = connector as? any IncrementalSongCatalogConnector else { throw PagedSongCatalogError.unavailable }
            return try await scanner.songCatalogChanges(since: marker, knownEntries: knownEntries, progress: progress)
        }
    }

    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerPlaylistConnector else {
                throw SourceError.connectionFailed("Server playlist connector unavailable")
            }
            return try await provider.fetchServerPlaylists(progress: progress)
        }
    }

    func fetchServerListeningStats() async throws -> ServerListeningStatsPayload {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerListeningStatsConnector else {
                throw SourceError.connectionFailed("Server listening statistics connector unavailable")
            }
            return try await provider.fetchServerListeningStats()
        }
    }

    func fetchServerFavorites() async throws -> ServerFavoriteSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerFavoriteConnector else {
                throw SourceError.connectionFailed("Server favorite connector unavailable")
            }
            return try await provider.fetchServerFavorites()
        }
    }

    func setServerFavorite(
        itemID: String,
        isFavorite: Bool
    ) async throws -> ServerFavoriteSnapshot {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerFavoriteConnector else {
                throw SourceError.connectionFailed("Server favorite connector unavailable")
            }
            return try await provider.setServerFavorite(
                itemID: itemID,
                isFavorite: isFavorite
            )
        }
    }

    func fetchServerRadioStations() async throws -> ServerRadioStationSnapshot? {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerRadioConnector else { return nil }
            return try await provider.fetchServerRadioStations()
        }
    }

    func resolveServerRadioStream(stationID: String, forceRefresh: Bool) async throws -> URL {
        try await routing.withRead { connector in
            guard let resolver = connector as? any ServerRadioStreamResolvingConnector else {
                throw SourceError.connectionFailed("Server radio resolver unavailable")
            }
            return try await resolver.resolveServerRadioStream(
                stationID: stationID,
                forceRefresh: forceRefresh
            )
        }
    }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let routed = try await routing.withReadAndRoute { connector in
            guard let scanner = connector as? any SongScanningConnector else {
                throw SourceError.connectionFailed("Song scanner unavailable")
            }
            return try await scanner.scanSongs(from: path)
        }
        return observingDeferredReadErrors(in: routed.value, routeIndex: routed.routeIndex)
    }

    func writeScrapedMetadata(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyricsLines: [LyricLine]?,
        lyricsContent: String?
    ) async -> MediaServerWritebackResult {
        do {
            return try await routing.withMutation { connector in
                guard let writer = connector as? any MediaServerWritebackConnector else {
                    throw SourceError.connectionFailed("Metadata writer unavailable")
                }
                return await writer.writeScrapedMetadata(
                    original: original,
                    updated: updated,
                    coverData: coverData,
                    lyricsLines: lyricsLines,
                    lyricsContent: lyricsContent
                )
            }
        } catch {
            var result = MediaServerWritebackResult()
            result.errors = [error.localizedDescription]
            return result
        }
    }

    func removeLyrics(for song: Song) async -> MediaServerWritebackResult {
        do {
            return try await routing.withMutation { connector in
                guard let writer = connector as? any MediaServerWritebackConnector else {
                    throw SourceError.connectionFailed("Metadata writer unavailable")
                }
                return await writer.removeLyrics(for: song)
            }
        } catch {
            var result = MediaServerWritebackResult()
            result.errors = [error.localizedDescription]
            return result
        }
    }

    func fetchServerLyrics(for path: String) async -> String? {
        try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else { return nil }
            return await provider.fetchServerLyrics(for: path)
        }
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        (try? await routing.withRead { connector in
            guard let provider = connector as? any ServerLyricsConnector else {
                return .unavailable
            }
            return await provider.readServerLyrics(for: path)
        }) ?? .unavailable
    }

    func updateServerPlaylistDescription(id: String, description: String) async throws -> ServerPlaylist {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerPlaylistDescriptionConnector else {
                throw ServerPlaylistAppendError.readOnly
            }
            return try await provider.updateServerPlaylistDescription(id: id, description: description)
        }
    }

}

@MainActor
@Observable
final class SourceManager {
    @ObservationIgnored private var editorTagRead: (key: EditorTagReadKey, id: UUID, task: Task<Data, Error>, expires: Date?)?

    /// Connector lifecycle and scope validation are internal bookkeeping. Directory
    /// browser views resolve a connector while SwiftUI is evaluating `body`; tracking
    /// these mutations would invalidate that same body and create a render loop.
    @ObservationIgnored private let connectorFactory: ((MusicSource) -> any MusicSourceConnector)?
    @ObservationIgnored private var connectors: [String: any MusicSourceConnector] = [:]
    @ObservationIgnored private var connectorScopeFingerprints: [String: String] = [:]
    @ObservationIgnored private var requiredConnectorScopeFingerprints: [String: String] = [:]
    @ObservationIgnored private var connectorSourceModifiedAtByID: [String: Date] = [:]
    @ObservationIgnored private var connectorScopeValidationPendingSourceIDs: Set<String> = []
    @ObservationIgnored private var connectorScopeValidationGenerationBySourceID: [String: Int] = [:]
    @ObservationIgnored private var playbackSourceAvailability = PlaybackSourceAvailabilityPolicy()
    /// Sources whose every configured address failed an independent probe on
    /// the current network path. Views read this to mark songs that cannot
    /// start right now. Traversal asks the policy instead, which already knows
    /// about a path change before this projection is republished.
    private(set) var unreachablePlaybackSourceIDs: Set<String> = []
    /// 主动离线模式状态（全局 + 单源），由用户显式开关控制。
    private(set) var offlineModeState: OfflineModeState = OfflineModeState.decode(
        UserDefaults.standard.data(forKey: OfflineModeState.storageKey)
    )
    /// 不支持主动离线模式的本地/系统源 ID（如 `.local`、`.appleMusic`、`.appleMusicLibrary`）。
    private(set) var nonOfflineEligibleSourceIDs: Set<String> = [AppleMusicLibraryService.systemSourceID]
    /// 已知支持主动离线模式的远程源 ID。
    private(set) var remoteOfflineEligibleSourceIDs: Set<String> = []
    /// The player re-plans its successor when the projection above changes.
    @ObservationIgnored var onPlaybackSourceAvailabilityChange: (@MainActor () -> Void)?
    @ObservationIgnored private var isMonitoringPlaybackSourceAvailability = false
    @ObservationIgnored private var playbackAvailabilityProbesInFlight: Set<String> = []
    @ObservationIgnored private var playbackAvailabilityDiscoveryRequests: Set<String> = []
    @ObservationIgnored private var playbackAvailabilityPassCount = 0
    @ObservationIgnored private var playbackAvailabilityPathTask: Task<Void, Never>?
    @ObservationIgnored private var playbackAvailabilityRecheckTask: Task<Void, Never>?
    /// Credential failures are intentionally not kept in the durable connector
    /// cache, but callers such as an artwork grid can request the same source
    /// many times in one render pass. Coalesce that short burst and retry after
    /// a bounded delay so unlocking the device still recovers automatically.
    @ObservationIgnored private var unavailableConnectors: [String: UnavailableConnectorCacheEntry] = [:]
    /// Sidecar I/O uses a connector separate from playback, but it must remain
    /// retained. AMSMB2 4.0.3 can crash in its C-context deinitializer after a
    /// server rejects a write; creating one throwaway connector per song made
    /// a read-only SMB scrape reliably hit that upstream lifetime bug.
    @ObservationIgnored private var sidecarConnectors: [String: any MusicSourceConnector] = [:]
    @ObservationIgnored private var sidecarConnectorScopeFingerprints: [String: String] = [:]
    /// 缓存里那个连接器实例是用哪一份源行构建出来的。作用域指纹只描述
    /// 「字节命名空间」, 不包含加密方式、协议版本、认证方式、设备信任这些
    /// 会被烧进实例的字段, 所以换连接器的判断要用这份构建签名。
    @ObservationIgnored private var connectorConstructionSignatures: [String: String] = [:]
    @ObservationIgnored private var sidecarConnectorConstructionSignatures: [String: String] = [:]
    /// A replaced SMB connector cannot be safely destroyed after a failed C
    /// request on AMSMB2 4.0.3. Keep the rare retired instance alive until the
    /// process exits; normal playback and scrape paths remain bounded at one
    /// active connector per source.
    @ObservationIgnored private var retiredSMBSidecarConnectors: [any MusicSourceConnector] = []
    private let sourcesProvider: @Sendable () async throws -> [MusicSource]
    private let songsProvider: @MainActor () -> [Song]
    /// 曲库目录此刻可读时的读接口(P2d);nil 时照旧用 `songsProvider` 的整库数组。
    /// 由 `AppServices` 接上 `MusicLibrary.catalogHost`。
    @ObservationIgnored var catalogReaderProvider: @MainActor () -> LibraryCatalogReader? = { nil }
    /// `songsProvider` 此刻给的是不是整座曲库(歌曲模型在内存里)。不是的时候它是空的,不能拿它当
    /// 「还有哪些歌在用这些文件」的依据。由 `AppServices` 接上 `MusicLibrary.isReady`。
    @ObservationIgnored var librarySongsAreLoaded: @MainActor () -> Bool = { true }
    @ObservationIgnored var offlineAudioSnapshots: [String: OfflineAudioCacheSnapshot] = [:]
    @ObservationIgnored private var offlineAudioSnapshotVersions: [String: UInt64] = [:]
    @ObservationIgnored private var pendingOfflineAudioCachePaths: Set<String> = []
    @ObservationIgnored private var offlineAudioObservedSongs: [String: (song: Song, path: String)] = [:]
    // crash-pattern: allow song-id-collection-property bounded by observed / locally downloaded offline audio files on disk
    @ObservationIgnored private var offlineAudioSongIDsByPath: [String: Set<String>] = [:]
    @ObservationIgnored private var offlineAudioCacheRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var offlineAudioSnapshotEntries: [String: OfflineAudioSnapshotEntry] = [:]
    /// 曲库目录 `songOffline` 里记着的已下载的歌(id → 缓存相对路径),与表里的行一一对应。
    /// 以下载数为界(不随曲库变大);本次启动对过账(`offlineCatalogMirrorReady`)后才用它回答「已下载」。
    @ObservationIgnored private var offlineCatalogDownloadedPaths: [String: String] = [:]
    @ObservationIgnored private var offlineAudioEntryAccess: [String: UInt64] = [:]
    @ObservationIgnored private var offlineAudioEntryClock: UInt64 = 0
    @ObservationIgnored private var offlineCatalogMirrorReady = false
    /// 下载清单里有、库里却对不上歌的路径(歌已删、换了路径),对账时不再为它们整库重填。
    @ObservationIgnored private var offlineCatalogOrphanPaths: Set<String> = []
    /// 还没写进 `songOffline` 的变化(nil 表示删)。以下载事件为界;目录不可读或歌还没进目录时留着。
    @ObservationIgnored private var offlineCatalogPendingWrites: [String: LibraryCatalogOfflineEntry?] = [:]
    @ObservationIgnored private var offlineCatalogFlushTask: Task<Void, Never>?
    @ObservationIgnored private var offlineCatalogSyncTask: Task<Void, Never>?
    @ObservationIgnored private var offlineCatalogSyncRequested = false
    @ObservationIgnored private var offlineCatalogNameWaiters: [CheckedContinuation<Bool, Never>] = []
    @ObservationIgnored private var offlineCatalogNamesRegistered = false
    /// Lightweight aggregate used by the source cards. Download progress does
    /// not mutate this set; only entering/leaving the downloading state does.
    // crash-pattern: allow song-id-collection-property bounded by active in-flight user offline downloads
    private(set) var offlineDownloadingSongIDs: Set<String> = []
    /// Only user-confirmed whole-source offline batches appear here. Playback
    /// recovery and per-song downloads share the same downloader, but must not
    /// make a source card claim that the complete source is being cached.
    private(set) var activeOfflineSourceCacheSourceIDs: Set<String> = []
    /// Changes only when a song enters or leaves the fully downloaded set.
    /// Song-list filters can observe this aggregate without subscribing to
    /// every row-level progress entry.
    private(set) var offlineAudioSnapshotRevision = 0
    /// The route that most recently completed a real connection. Kept separate
    /// from the persisted source so cards can show what is in use without
    /// syncing device-local network state through iCloud.
    private(set) var activeConnectionRoutes: [String: SourceConnectionCandidateKind] = [:]
    /// Retains the most recently confirmed route after a transient read
    /// failure or network-path refresh. Cards can keep the endpoint selected
    /// as "last used" until a replacement route actually connects, avoiding a
    /// misleading selected/unselected flash during automatic retries.
    private(set) var lastSuccessfulConnectionRoutes: [String: SourceConnectionCandidateKind] = [:]
    private var offlineDownloadTasks: [String: OfflineDownloadTaskRecord] = [:]
    @ObservationIgnored private var offlineTransferGates: [String: (gate: AsyncSlotGate, users: Int)] = [:]
    /// 正在把离线原文件转成精简副本的任务, 按原文件缓存的相对路径单飞。会删掉
    /// 这组文件的操作(移除下载、停用源、换账号、路径迁移)先取消它。
    @ObservationIgnored private var offlineCompactionTasks: [String: OfflineCompactionTaskRecord] = [:]
    /// 副本装好时原文件正被播放, 当时没删; 等这组文件没人用了再删。值是原文件字节数。
    @ObservationIgnored private var supersededOfflineOriginalByteCounts: [String: Int64] = [:]
    @ObservationIgnored var metadataFileReplacementHandler: ((Song, Song, (old: String, new: String)?) async throws -> Void)?
    @ObservationIgnored var prepareFileRenameHandler: ((String) async throws -> Void)?
    @ObservationIgnored var prepareFileRenamePlayback: ((Song) throws -> ((Song) -> Void))?
    @ObservationIgnored var automaticOfflineDownloadRemovedHandler: ((String) -> Void)?
    // crash-pattern: allow library-array-property bounded by user-pinned offline playlist songs
    @ObservationIgnored private var automaticPlaylistPinnedSongsByID: [String: Song] = [:]
    private var backgroundAudioCacheTasks: [String: BackgroundAudioCacheTaskRecord] = [:]
    /// Sources (per transport) whose server or proxy answered a queue seed
    /// with the whole file. Seeds for them stop until the next launch;
    /// playback itself is unaffected.
    @ObservationIgnored private var speculativeRangeUnsupportedKeys: Set<String> = []
    /// 启动时的队列预热由 SourceManager 持有: 它必须和 prefetch 共用
    /// `backgroundAudioCacheTasks` 单飞表, 并且能被 `cancelBackgroundAudioCaching`
    /// 与关闭自动缓存一起停掉。
    @ObservationIgnored private var startupPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private var startupPrewarmRunID: UUID?
    /// 已经处理过 (采纳或拒绝) 的旧版缓存文件名, 按源分组。拒绝同样要记住,
    /// 否则每次解析缓存路径都会重新走一遍全库比对。
    @ObservationIgnored private var resolvedLegacyAudioCacheNames: [String: Set<String>] = [:]
    /// Whether a source's cache directory still holds files from before the
    /// digest naming, and which songs own one. Queue traversal consults these
    /// so it never has to list a directory or scan the library twice.
    @ObservationIgnored private var legacyAudioCachePresenceBySourceID: [String: Bool] = [:]
    @ObservationIgnored private var adoptableLegacyAudioCacheBySourceID: [String: [String: Bool]] = [:]
    /// 路径迁移的串行链: 相继两次位置变更通知必须按顺序落盘。
    @ObservationIgnored private var pathKeyedReconcileTask: Task<Void, Never>?
    /// 当前迁移批次占用的目标相对路径。迁移会连带删掉目标旁边的
    /// `.partial` / `.offline`, 所以这几个路径在批次做完之前不能有新的写入方
    /// 开工 —— 它们等这一批结束, 而不是被丢掉。
    @ObservationIgnored private var pathKeyedReconcileReservedDestinations: Set<String> = []
    /// 当前缓存中的连接器在路由回调里的身份。被换掉的连接器晚到的回调
    /// 不能再写这个源的活动路由。
    @ObservationIgnored private var connectionRouteOwners: [String: UUID] = [:]
    @ObservationIgnored private var playbackAudioCacheLeases: [String: PlaybackAudioCacheLeaseRecord] = [:]
    @ObservationIgnored private var playbackAudioCacheLeaseFinalizations: [String: PlaybackAudioCacheLeaseFinalization] = [:]
    @ObservationIgnored private var activePlaybackAudioCachePaths: [String: Int] = [:]
    @ObservationIgnored private var preservingAutomaticRefreshPaths: Set<String> = []
    @ObservationIgnored private var contentChangeProtectionPendingPaths: Set<String> = []
    @ObservationIgnored private var contentChangeInvalidationGenerationByPath: [String: Int] = [:]
    @ObservationIgnored private var contentChangeInvalidationGeneration = 0
    @ObservationIgnored private var blockedUntrustedAudioCachePaths: Set<String> = []
    @ObservationIgnored private var automaticOfflineReconciliationGeneration = 0
    @ObservationIgnored private var recordedAudioCacheScopeSignatures: [String: String]
    /// Durable route-insensitive half of `recordedAudioCacheScopeSignatures`.
    /// Kept in its own file so an unreadable or absent record degrades to the
    /// previous fail-closed behaviour instead of corrupting cache provenance.
    @ObservationIgnored private var recordedAudioCacheCredentialScopeSignatures: [String: String]
    /// Live credential scopes proved during this process, mirroring
    /// `requiredConnectorScopeFingerprints`.
    @ObservationIgnored private var knownCredentialScopeFingerprints: [String: String] = [:]
    @ObservationIgnored private var legacyAudioCacheAdoptionSourceIDs: Set<String>
    @ObservationIgnored private var needsLegacyAudioCacheAdoptionDiscovery: Bool
    @ObservationIgnored private var audioCacheScopeStateAwaitingRead: Bool
    @ObservationIgnored private var validatedAudioCacheSourceIDs: Set<String> = [] {
        didSet { if validatedAudioCacheSourceIDs != oldValue { scheduleOfflineCatalogSync() } }
    }
    /// 缓存范围通过或被挡下的源变了:离线表跟着对一次账(被挡下的源不算已下载)。
    @ObservationIgnored private var blockedAudioCacheSourceIDs: Set<String> = [] {
        didSet { if blockedAudioCacheSourceIDs != oldValue { scheduleOfflineCatalogSync() } }
    }
    @ObservationIgnored private var audioCacheScopeGenerationBySourceID: [String: Int] = [:]
    @ObservationIgnored private var audioCacheScopeValidationTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var audioCacheScopeReconciliationsInProgress: [String: (generation: Int, task: Task<AudioCacheScopeReconciliationResult, Never>)] = [:]
    @ObservationIgnored private var credentialChangesInProgress: Set<String> = []
    @ObservationIgnored var automaticAudioCachingEnabled = true
    /// MV 后台下载登记表。带 run 身份: 被取消的旧任务可能过几秒才真正退出,
    /// 它的收尾不能把同一个 key 下新登记的替代任务删掉 —— 否则切歌取消、
    /// 驱逐保护 (protectedVideoCachePaths) 都再也找不到那个下载。
    private var musicVideoCacheDownloads = KeyedRunRegistry<MusicVideoCacheRun>()
    /// 整源离线批量任务, 便于源被停用时整批取消。
    var offlineSourceCacheBatches = KeyedRunRegistry<OfflineSourceCacheBatchRun>()
    /// 每个源当前在跑的整源缓存 run 身份, 支撑 `activeOfflineSourceCacheSourceIDs`
    /// 在「替换」期间的引用计数。
    @ObservationIgnored private var offlineSourceCacheRunIDs: [String: Set<UUID>] = [:]
    /// 整源缓存这一轮的计数(#313),卡片的进度条读它。放在这里而不是页面状态里:离开再回到音乐源页,
    /// 页面重建后照样接着显示。只在一首下完或失败时变,下载中的零头见 `offlineSourceCacheInFlightBytes`。
    var offlineSourceCacheTallies: [String: OfflineSourceCacheTally] = [:]
    /// 这一轮每首歌在资料库里记的大小,算正在下的那几首的零头用。
    @ObservationIgnored var offlineSourceCacheSongSizes: [String: [String: Int64]] = [:]
    @ObservationIgnored var offlineSourceCacheTallyRunIDs: [String: UUID] = [:]
    /// 歌单、专辑、智能歌单页和多选「下载」发起的手动批量离线下载(#336),按发起的页面一轮一份。
    /// 此前这几轮没有登记,在 App 里停不下来:几千首的歌单误点一下只能杀掉 App。
    /// 多选发起的没有页面,各记一个随机键,只能从「离线下载」页一起停。
    @ObservationIgnored var offlineBatchRuns = KeyedRunRegistry<Task<Void, Never>>()
    /// 每一轮还没下完(也没放弃)的歌数。
    @ObservationIgnored var offlineBatchRemainingCounts: [String: Int] = [:]
    /// 正在跑的那几轮的发起者:页面上的下载键在自己那一轮跑着时换成停止键。只在开始、停下时变。
    private(set) var activeOfflineBatchOwnerIDs: Set<String> = []
    /// 这几轮合起来还剩的歌数,「离线下载」页显示「正在下载」那一行用。一首下完或放弃时变。
    private(set) var offlineBatchRemainingSongCount = 0
    /// 位于 iCloud 云盘或系统文件提供者中的本地源 ID。这类源的文件可能随时被系统逐出，
    /// 因此参与播放缓存、手动离线下载与「始终离线保留」。
    var cloudBackedLocalSourceIDs: Set<String> = CloudBackedLocalSourceRegistry.shared.sourceIDs
    @ObservationIgnored var cloudBackedLocalProbeTask: Task<Void, Never>?

    init(
        sourcesProvider: @escaping @Sendable () async throws -> [MusicSource],
        songsProvider: @escaping @MainActor () -> [Song] = { [] },
        connectorFactory: ((MusicSource) -> any MusicSourceConnector)? = nil
    ) {
        let initialCacheScopeState = Self.loadInitialAudioCacheScopeState()
        self.recordedAudioCacheScopeSignatures = initialCacheScopeState.signatures
        self.recordedAudioCacheCredentialScopeSignatures =
            initialCacheScopeState.credentialSignatures
        self.legacyAudioCacheAdoptionSourceIDs = initialCacheScopeState.legacyAdoptionSourceIDs
        self.needsLegacyAudioCacheAdoptionDiscovery = initialCacheScopeState.needsLegacyDiscovery
        self.audioCacheScopeStateAwaitingRead = initialCacheScopeState.awaitingRead
        self.connectorFactory = connectorFactory
        self.sourcesProvider = sourcesProvider
        self.songsProvider = songsProvider
        observeLibraryInvalidations()
        scheduleInitialAudioCacheScopeValidation()
        syncAudioCacheEvictionForOfflineMode()
    }

    /// 在途的转码物化。**全局只保留一个** —— 按转码文件名识别: 同名的请求
    /// 直接 join 已有的那个(所以同一个路径永远只有一个写者), 换了名字就把
    /// 上一个取消掉(用户已经翻页了, 那份预取没人要了)。
    ///
    /// `control` 是这份下载自己的中断句柄: `Task.value` 的等待不响应取消,
    /// 光取消 Task 也不保证立刻断开 URLSession, 要靠它 `invalidateAndCancel`。
    private var adaptiveTranscodeMaterialization: (
        name: String,
        task: Task<URL?, Never>,
        control: StreamingDownloadSessionControl
    )?

    /// 最近一次交出去的转码产物 —— 正在播的那首就是它。清理时一并保护,
    /// 不依赖文件系统的 access time(有的卷是 noatime 挂载的)。
    private var lastServedAdaptiveTranscodeName: String?

    /// 正在下载时的进度;nil 表示没在下。
    private(set) var companionAssetProgress: CompanionAssetProgress?
    /// 上一轮的结果,设置页拿它说「存下了几张封面、几份歌词」。
    private(set) var lastCompanionAssetResult: CompanionAssetProgress?
    let companionAssetFlow = CompanionAssetDownloadFlow()
    @ObservationIgnored private var companionAssetTask: Task<Void, Never>?
    /// 下载到了新封面时调用(让 Spotlight 补上缩略图),由 AppServices 装上。
    @ObservationIgnored var onCompanionArtworkDownloaded: (@MainActor () -> Void)?

    /// 「转换已缓存的歌曲」正在进行时的进度; nil 表示没在转。
    private(set) var offlineCompactionSweepProgress: OfflineCompactionSweepProgress?
    /// 上一轮转换的结果, 设置页拿它显示「已转换 N 首, 省下 X」。
    private(set) var lastOfflineCompactionSweepResult: OfflineCompactionSweepProgress?
    @ObservationIgnored private var offlineCompactionSweepTask: Task<Void, Never>?


    @ObservationIgnored private var playingArtworkRefreshTask: Task<Void, Never>?
}

extension SourceManager {
    /// 体检时要单独试一次下载的源(见 `SourceDiagnosticDownloadProbing`)。
    nonisolated static let diagnosticDownloadProbeTypes: Set<MusicSourceType> = [.pan123]

    /// Custom URL scheme that signals "play this song via streaming
    /// SFBInputSource" — AudioPlayerService intercepts it and routes to
    /// CloudPlaybackSource instead of doing a full download.
    static let cloudStreamingScheme = "primuse-stream"

    /// Query 参数标记: 服务端转码流(大小未知)。AudioPlayerService 看到它就
    /// 不走"按已知大小做 HTTP Range"那条路, 改用 AVAssetReader 渐进解码,
    /// 且不做按 fileSize 校验的持久缓存。Subsonic WMA 转码流会带上。
    /// nonisolated: SubsonicSource(独立 actor)与下面的 nonisolated 静态方法都要读它。
    nonisolated static let transcodedStreamQueryKey = SourceStreamQuery.transcoded

    // MARK: - Music Video Cache

    private nonisolated static let videoCacheDirName = "primuse_video_cache"
    private nonisolated static let videoCacheLimitBytes: Int64 = 10 * 1024 * 1024 * 1024
    private nonisolated static let videoCacheChunkBytes: Int64 = 4 * 1024 * 1024

    // MARK: - Audio Cache

    private nonisolated static let audioCacheDirName = "primuse_audio_cache"
    private nonisolated static let audioCacheScopeStateFileName = "audio_cache_source_scopes.json"
    private nonisolated static let audioCacheCredentialScopeStateFileName =
        "audio_cache_source_credential_scopes.json"
    private nonisolated static let legacyAudioCacheAdoptionStateFileName =
        "audio_cache_legacy_adoption.json"
    static let offlineBatchConcurrency = 2
    private static let directDownloadUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// 缓存根目录在进程里不变，算一次就够。
    private nonisolated static let audioCacheRootURL: URL = FileManager.default
        .primuseDirectoryURL(for: .cachesDirectory)
        .appendingPathComponent(audioCacheDirName, isDirectory: true)

    /// 歌曲行的观察节点按最近使用留至多 `offlineAudioEntryCapacity` 个:滑过整个大曲库不再每行留一个。
    /// 屏上的行每次重画都会取一次,被挤掉的是很久没画过的行;它再出现时取到的是新节点和当前状态。
    private static let offlineAudioEntryCapacity = 4_096

    private static let offlineSnapshotProbeBatchSize = 1000
    /// 同时在取的条数。界面上看得见的封面也走同一条取封面的限流,留出余地给它。
    private nonisolated static let companionAssetConcurrency = 3

    /// 每删多少个文件复核一次保护集。复核要回主 actor, 太小会让清缓存被
    /// 主线程的渲染节奏拖住; 256 个文件的 unlink 通常在几十毫秒级。
    private nonisolated static let audioCacheDeletionBatchSize = 256

    static let prewarmHeadSize: Int64 = CloudPlaybackSource.prewarmHeadBytes
    static let prewarmTailSize: Int64 = CloudPlaybackSource.prewarmTailBytes

    /// Synology is not here: its download URL carries a `_sid` that DSM
    /// revokes on its own (idle timeout, or a client address change on IPv6
    /// privacy addresses). A plain URL keeps the dead sid for the rest of the
    /// song, while the connector re-logs in and repeats the range. Its per-chunk
    /// connector cost is the same single GET.
    private static let nasAPIPlainStreamingTypes: Set<MusicSourceType> = [
        .qnap,
        .ugreen,
    ]

    private static let publicHTTPConnectorStreamingTypes: Set<MusicSourceType> = [
        .synology,
        .qnap,
        .ugreen,
    ]
}

extension SourceManager {
    private struct EditorTagReadKey: Equatable {
        let songID: String
        let path: String
        let scope: String
        let revision: String?
        let modified: Date?
        let bytes: Int64
    }

    private enum PlaybackAudioCacheReservationMode: Equatable {
        case readOnly
        case persistentCache
        case canonicalPhysical
        case temporaryPhysical

        var respectsConfiguredCacheLimit: Bool {
            self != .canonicalPhysical && self != .temporaryPhysical
        }

        var usesCanonicalStorage: Bool {
            self != .temporaryPhysical
        }
    }

    private struct PlaybackAudioCacheLeaseRecord {
        let lease: AudioCachePathLease
        let sourceID: String
        let relativePath: String
        var generation: UInt64
        var mode: PlaybackAudioCacheReservationMode
        var maximumTransferBytes: Int64?
    }

    private struct PlaybackAudioCacheLeaseFinalization {
        let id: UUID
        let generation: UInt64
        let sourceID: String
        let task: Task<Void, Never>
    }
    private struct UnavailableConnectorCacheEntry {
        let connector: any MusicSourceConnector
        let capturedAt: Date
        let scopeFingerprint: String
    }

    private func observeLibraryInvalidations() {
        NotificationCenter.default.addObserver(
            forName: CloudBackedLocalSourceRegistry.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cloudBackedLocalSourceIDs = CloudBackedLocalSourceRegistry.shared.sourceIDs
            }
        }

        // 下载清单变了(下载完成、移除、系统清缓存后恢复):离线表对一次账。
        NotificationCenter.default.addObserver(
            forName: .primuseOfflineDownloadsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleOfflineCatalogSync() }
        }

        NotificationCenter.default.addObserver(
            forName: .primuseAudioCacheFilesDidChange,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let paths = note.userInfo?["paths"] as? [String] else { return }
            Task { @MainActor [weak self] in
                self?.enqueueOfflineAudioCacheRefresh(paths: paths)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .primuseSourcesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let sourceIDs = note.userInfo?["ids"] as? [String],
                  !sourceIDs.isEmpty else { return }
            let currentScopeFingerprints = note.userInfo?["scopeFingerprints"]
                as? [String: String]
            let currentCredentialScopeFingerprints =
                note.userInfo?["credentialScopeFingerprints"] as? [String: String]
            MainActor.assumeIsolated {
                self.classifySourceConfigurationChanges(
                    Set(sourceIDs),
                    currentScopeFingerprints: currentScopeFingerprints,
                    currentCredentialScopeFingerprints: currentCredentialScopeFingerprints
                )
                Task { @MainActor [weak self] in
                    guard let self, let sources = try? await self.sourcesProvider() else { return }
                    self.syncOfflineModeSources(sources)
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: .primuseSongLocationChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let previousSongs = (note.userInfo?["previousSongs"] as? [Song]) ?? []
            let currentSongs = (note.userInfo?["songs"] as? [Song]) ?? []
            MainActor.assumeIsolated {
                self.enqueuePathKeyedCacheReconciliation(
                    previousSongs: previousSongs,
                    currentSongs: currentSongs
                )
            }
        }

        // When a re-scan detects that the bytes behind a known path
        // changed (user replaced the file on the cloud drive), the old
        // local cache files are now stale. Wipe them so the next play or
        // artwork/lyrics load uses the fresh remote bytes.
        NotificationCenter.default.addObserver(
            forName: .primuseSongContentChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let songs = (note.userInfo?["songs"] as? [Song]) ?? []
            MainActor.assumeIsolated {
                self.invalidateLocalCachesForContentChanges(songs)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .primuseSongsRemoved,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let songs = (note.userInfo?["songs"] as? [Song]) ?? []
            let sourceIDs = Set((note.userInfo?["sourceIDs"] as? [String]) ?? [])
            let songIDs = (note.userInfo?["songIDs"] as? Set<String>)
                ?? Set(songs.map(\.id))
            MainActor.assumeIsolated {
                if sourceIDs.isEmpty {
                    self.deleteLocalCaches(for: songs, removedFromLibrary: true)
                } else {
                    self.deleteLocalCachesForRemovedSources(
                        sourceIDs,
                        songs: songs,
                        songIDs: songIDs
                    )
                }
            }
        }
    }

    func connector(for source: MusicSource) -> any MusicSourceConnector {
        return connector(for: source, cache: true)
    }

    /// Directory flows can outlive the `MusicSource` value that presented them.
    /// OAuth account linking updates the source's security identity immediately
    /// before the browser appears, so resolve the authoritative row after any
    /// pending validation instead of freezing a fail-closed connector built
    /// from the pre-link value.
    func connectorForDirectoryBrowsing(
        fallback source: MusicSource
    ) async -> (source: MusicSource, connector: any MusicSourceConnector) {
        if connectorScopeValidationPendingSourceIDs.contains(source.id) {
            await finishConnectorScopeRefresh(for: source.id)
        }
        let currentSource = (try? await sourcesProvider())?
            .first(where: { $0.id == source.id && !$0.isDeleted }) ?? source
        return (currentSource, connector(for: currentSource))
    }

    func serverCatalogScanStatus(
        for source: MusicSource,
        changedSince: Date? = nil
    ) async throws -> ServerCatalogScanStatus {
        let connector = connector(for: source)
        guard let provider = connector as? any ServerCatalogChangeDetectingConnector else {
            throw SourceError.connectionFailed("Server catalogue status unavailable")
        }
        try await connector.connect()
        return try await provider.fetchServerCatalogScanStatus(changedSince: changedSince)
    }

    func requestServerCatalogScan(for source: MusicSource) async throws -> ServerCatalogScanRequestResult {
        let connector = connector(for: source)
        guard let provider = connector as? any ServerCatalogScanRequestingConnector else {
            return .unsupported
        }
        return try await provider.requestServerCatalogScan()
    }

    private func connector(
        for source: MusicSource,
        cache: Bool,
        diagnosticCandidate: SourceConnectionCandidate? = nil
    ) -> any MusicSourceConnector {
        CloudRequestScheduler.shared.register(sourceID: source.id, accountID: source.cloudAccountID)
        let scopeFingerprint = Self.audioCacheScopeSignature(for: source)
        guard !credentialChangesInProgress.contains(source.id),
              !MusicSourceSecurityRevision.hasPendingChange(for: source.id) else {
            return NoAvailableConnectionSourceConnector(sourceID: source.id)
        }
        if connectorScopeValidationPendingSourceIDs.contains(source.id),
           SourceConnectorScopePolicy.canEstablishDuringPendingValidation(
               previousModifiedAt: connectorSourceModifiedAtByID[source.id],
               requestedModifiedAt: source.modifiedAt
           ) {
            requiredConnectorScopeFingerprints[source.id] = scopeFingerprint
            connectorSourceModifiedAtByID[source.id] = source.modifiedAt
            connectorScopeValidationPendingSourceIDs.remove(source.id)
        }
        let validationPending = connectorScopeValidationPendingSourceIDs.contains(source.id)
        let requiredFingerprint = requiredConnectorScopeFingerprints[source.id]
        guard SourceConnectorScopePolicy.allows(
            requestedFingerprint: scopeFingerprint,
            requiredFingerprint: requiredFingerprint,
            validationPending: validationPending
        ) else {
            return NoAvailableConnectionSourceConnector(sourceID: source.id)
        }
        if requiredFingerprint == nil {
            requiredConnectorScopeFingerprints[source.id] = scopeFingerprint
        }
        let latestModifiedAt = max(
            connectorSourceModifiedAtByID[source.id] ?? .distantPast,
            source.modifiedAt
        )
        if connectorSourceModifiedAtByID[source.id] != latestModifiedAt {
            connectorSourceModifiedAtByID[source.id] = latestModifiedAt
        }
        do {
            try MusicSourceSecurityRevision.registerCacheNamespace(
                sourceID: source.id,
                scopedFingerprint: scopeFingerprint
            )
        } catch {
            plog("⚠️ Source cache namespace could not be persisted: \(error.localizedDescription)")
            return NoAvailableConnectionSourceConnector(sourceID: source.id)
        }

        if cache, let existing = connectors[source.id] {
            if SourceConnectorScopePolicy.canReuse(
                cachedFingerprint: connectorScopeFingerprints[source.id],
                requestedFingerprint: scopeFingerprint,
                requiredFingerprint: requiredConnectorScopeFingerprints[source.id],
                validationPending: false
            ) {
                return existing
            }
            connectors[source.id] = nil
            connectorScopeFingerprints[source.id] = nil
            connectorConstructionSignatures[source.id] = nil
            retireConnectorAsynchronously(existing)
        }
        if cache, let unavailable = unavailableConnectors[source.id] {
            if unavailable.scopeFingerprint == scopeFingerprint,
               NetworkCredentialPolicy.shouldReuseUnavailableConnector(
                capturedAt: unavailable.capturedAt,
                now: Date()
            ) {
                return unavailable.connector
            }
            unavailableConnectors.removeValue(forKey: source.id)
            connectorConstructionSignatures[source.id] = nil
            retireConnectorAsynchronously(unavailable.connector)
        }

        let build: RoutedConnectorBuild
        if let diagnosticCandidate {
            // Validate the original source's credential scope, then pin this
            // temporary connector to exactly one route without publishing it.
            build = RoutedConnectorBuild(
                connector: directConnector(for: source.applyingConnectionCandidate(diagnosticCandidate)),
                routeOwner: nil
            )
        } else {
            build = routedConnector(for: source)
        }
        let connector = build.connector
        if cache {
            if connector is CredentialUnavailableSourceConnector {
                unavailableConnectors[source.id] = UnavailableConnectorCacheEntry(
                    connector: connector,
                    capturedAt: Date(),
                    scopeFingerprint: scopeFingerprint
                )
                connectorConstructionSignatures[source.id] =
                    Self.connectorConstructionSignature(for: source)
            } else if !(connector is NoAvailableConnectionSourceConnector) {
                connectors[source.id] = connector
                connectorScopeFingerprints[source.id] = scopeFingerprint
                // 记下这个实例是用哪一份源行建出来的: 加密方式 / 协议版本 /
                // 认证方式 / 设备信任这些字段不在作用域指纹里, 改了以后必须换实例。
                connectorConstructionSignatures[source.id] =
                    Self.connectorConstructionSignature(for: source)
                // 只有真正进入缓存的那一次构建才拥有这个源的活动路由。
                connectionRouteOwners[source.id] = build.routeOwner
            }
        }
        return connector
    }

    /// A routed build carries the identity its route callback publishes with.
    /// Only the build that becomes the cached connector claims it.
    private struct RoutedConnectorBuild {
        let connector: any MusicSourceConnector
        let routeOwner: UUID?
    }

    private func routedConnector(for source: MusicSource) -> RoutedConnectorBuild {
        guard source.type.supportsAdaptiveConnections,
              source.connectionConfiguration != nil else {
            return RoutedConnectorBuild(
                connector: directConnector(for: source),
                routeOwner: nil
            )
        }

        let configuredCandidates = source.connectionCandidates
        guard configuredCandidates.isEmpty == false else {
            return RoutedConnectorBuild(
                connector: NoAvailableConnectionSourceConnector(sourceID: source.id),
                routeOwner: nil
            )
        }

        let routedCandidates = configuredCandidates.map { candidate in
            RoutedConnectorCandidate(
                kind: candidate.kind,
                endpoint: candidate.endpoint,
                connector: directConnector(for: source.applyingConnectionCandidate(candidate))
            )
        }
        guard routedCandidates.count > 1 else {
            return RoutedConnectorBuild(
                connector: routedCandidates[0].connector,
                routeOwner: nil
            )
        }
        if let unavailable = routedCandidates.lazy.map(\.connector).first(where: {
            $0 is CredentialUnavailableSourceConnector
        }) {
            return RoutedConnectorBuild(connector: unavailable, routeOwner: nil)
        }

        let routeOwner = UUID()
        let routing = SourceConnectionRouter(
            sourceID: source.id,
            candidates: routedCandidates
        ) { [weak self] kind in
            self?.setActiveConnectionRoute(kind, for: source.id, owner: routeOwner)
        }
        let supportsSidecarWriting = routedCandidates[0].connector.supportsSidecarWriting
        let preferredDeleteBatchSize = routedCandidates[0].connector.preferredDeleteBatchSize
        let mediaServerLyricsCapabilities: ServerLyricsCapabilities
        switch source.type {
        case .jellyfin:
            mediaServerLyricsCapabilities = ServerLyricsCapabilities(
                canRead: true,
                canWrite: true,
                canDelete: true,
                supportsSiblingSidecarLookup: false
            )
        case .emby:
            mediaServerLyricsCapabilities = .readOnlyDocument
        default:
            mediaServerLyricsCapabilities = .unavailable
        }

        let connector: any MusicSourceConnector
        switch source.type {
        case .jellyfin, .emby, .plex:
            connector = RoutedMediaServerConnector(
                sourceID: source.id,
                routing: routing,
                routedSupportsSidecarWriting: supportsSidecarWriting,
                routedPreferredDeleteBatchSize: preferredDeleteBatchSize,
                serverLyricsCapabilities: mediaServerLyricsCapabilities
            )
        case .subsonic, .navidrome, .airsonic, .gonic, .zspace:
            connector = RoutedSubsonicConnector(
                sourceID: source.id,
                routing: routing,
                routedSupportsSidecarWriting: supportsSidecarWriting,
                routedPreferredDeleteBatchSize: preferredDeleteBatchSize
            )
        case .fnMusic:
            connector = RoutedFnMusicConnector(
                sourceID: source.id,
                routing: routing,
                routedSupportsSidecarWriting: supportsSidecarWriting,
                routedPreferredDeleteBatchSize: preferredDeleteBatchSize
            )
        case .daoliyu:
            connector = RoutedDaoLiYuConnector(
                sourceID: source.id,
                routing: routing,
                routedSupportsSidecarWriting: supportsSidecarWriting,
                routedPreferredDeleteBatchSize: preferredDeleteBatchSize
            )
        case .audiobookshelf:
            connector = RoutedAudiobookshelfConnector(
                sourceID: source.id,
                routing: routing,
                routedSupportsSidecarWriting: supportsSidecarWriting,
                routedPreferredDeleteBatchSize: preferredDeleteBatchSize
            )
        case .tingReader:
            connector = RoutedTingReaderConnector(
                sourceID: source.id,
                routing: routing,
                routedSupportsSidecarWriting: supportsSidecarWriting,
                routedPreferredDeleteBatchSize: preferredDeleteBatchSize
            )
        case .songloft:
            connector = RoutedSongloftConnector(
                sourceID: source.id,
                routing: routing,
                routedSupportsSidecarWriting: supportsSidecarWriting,
                routedPreferredDeleteBatchSize: preferredDeleteBatchSize
            )
        case .synologyAudioStation:
            connector = RoutedSynologyAudioStationConnector(
                sourceID: source.id,
                routing: routing,
                routedSupportsSidecarWriting: supportsSidecarWriting,
                routedPreferredDeleteBatchSize: preferredDeleteBatchSize
            )
        default:
            connector = RoutedMusicSourceConnector(
                sourceID: source.id,
                routing: routing,
                routedSupportsSidecarWriting: supportsSidecarWriting,
                routedPreferredDeleteBatchSize: preferredDeleteBatchSize
            )
        }
        return RoutedConnectorBuild(connector: connector, routeOwner: routeOwner)
    }

    private func directConnector(for source: MusicSource) -> any MusicSourceConnector {
        if let connectorFactory { return connectorFactory(source) }
        let connector: any MusicSourceConnector
        switch source.type {
        case .synology:
            plog("🔧 SourceManager creating SynologySource id=\(source.id) host=\(source.host ?? "?") userLen=\(source.username?.count ?? 0)")
            connector = SynologySource(
                sourceID: source.id,
                host: source.host ?? "",
                port: source.port ?? 5001,
                useSsl: source.useSsl,
                connectionMode: source.effectiveSynologyConnectionMode,
                username: source.username ?? "",
                rememberDevice: source.rememberDevice,
                deviceId: source.deviceId,
                alternateTLSValidationHostname: source.alternateTLSValidationHostname
            )
        case .local:
            connector = LocalFileSource(
                sourceID: source.id,
                basePath: URL(fileURLWithPath: source.basePath ?? "/")
            )
        case .appleMusicLibrary:
            #if os(macOS)
            connector = AppleMusicLibrarySource(sourceID: source.id)
            #else
            // appleMusicLibrary is filtered out of the iOS source picker; if
            // a CloudKit-synced source row of this type ever lands on iOS we
            // surface a stub that errors gracefully instead of crashing.
            connector = UnsupportedSourceConnector(sourceID: source.id, sourceType: .appleMusicLibrary)
            #endif
        case .smb:
            connector = credentialProtectedConnector(for: source) { password in
                SMBSource(
                    sourceID: source.id,
                    host: source.host ?? "",
                    port: source.port ?? 445,
                    sharePath: source.shareName ?? "",
                    username: source.username ?? "",
                    password: password
                )
            }
        case .webdav, .infiniCloud:
            connector = credentialProtectedConnector(for: source) { password in
                WebDAVSource(
                    sourceID: source.id,
                    host: source.host ?? "",
                    port: source.port,
                    useSsl: source.useSsl,
                    basePath: source.basePath,
                    username: source.username ?? "",
                    password: password,
                    alternateTLSValidationHostname: source.alternateTLSValidationHostname
                )
            }
        case .ftp:
            connector = credentialProtectedConnector(for: source) { password in
                FTPSource(
                    sourceID: source.id,
                    host: source.host ?? "",
                    port: source.port,
                    basePath: source.basePath,
                    username: source.username ?? "",
                    password: password,
                    encryption: source.ftpEncryption ?? .none,
                    dataConnectionMode: source.ftpDataConnectionMode ?? .automatic
                )
            }
        case .sftp:
            connector = credentialProtectedConnector(for: source) { secret in
                SFTPSource(
                    sourceID: source.id,
                    host: source.host ?? "",
                    port: source.port,
                    basePath: source.basePath,
                    username: source.username ?? "",
                    secret: secret,
                    authType: source.authType
                )
            }
        case .nfs:
            connector = NFSSource(
                sourceID: source.id,
                host: source.host ?? "",
                port: source.port,
                exportPath: source.exportPath,
                nfsVersion: source.nfsVersion ?? .auto
            )
        case .upnp:
            connector = UPnPSource(sourceID: source.id)
        case .jellyfin, .emby, .plex:
            connector = credentialProtectedConnector(for: source) { secret in
                MediaServerSource(
                    sourceID: source.id,
                    kind: MediaServerSource.Kind(sourceType: source.type)!,
                    host: source.host ?? "",
                    port: source.port,
                    useSsl: source.useSsl,
                    basePath: source.basePath,
                    username: source.username ?? "",
                    secret: secret,
                    authType: source.authType,
                    alternateTLSValidationHostname: source.alternateTLSValidationHostname,
                    excludedLibraryIDs: Set(source.excludedServerLibraryIDs)
                )
            }
        case .subsonic, .navidrome, .airsonic, .gonic, .zspace:
            connector = credentialProtectedConnector(for: source) { password in
                SubsonicSource(
                    sourceID: source.id,
                    sourceType: source.type,
                    host: source.host ?? "",
                    port: source.port,
                    useSsl: source.useSsl,
                    basePath: source.basePath,
                    username: source.username ?? "",
                    password: password,
                    alternateTLSValidationHostname: source.alternateTLSValidationHostname,
                    excludedLibraryIDs: Set(source.excludedServerLibraryIDs)
                )
            }
        case .qnap:
            connector = credentialProtectedConnector(for: source) { password in
                QnapSource(
                    sourceID: source.id,
                    host: source.host ?? "",
                    port: source.port ?? 8080,
                    useSsl: source.useSsl,
                    username: source.username ?? "",
                    password: password,
                    alternateTLSValidationHostname: source.alternateTLSValidationHostname
                )
            }
        case .ugreen:
            connector = credentialProtectedConnector(for: source) { password in
                UgreenSource(
                    sourceID: source.id,
                    host: source.host ?? "",
                    port: source.port ?? 9999,
                    useSsl: source.useSsl,
                    username: source.username ?? "",
                    password: password,
                    alternateTLSValidationHostname: source.alternateTLSValidationHostname
                )
            }
        case .fnos:
            // Historical fnOS records represented an unpublished generic NAS
            // file API. Keep them fail-closed instead of silently changing
            // their meaning to the new Feiniu Music catalogue.
            connector = UnsupportedSourceConnector(sourceID: source.id, sourceType: .fnos)
        case .fnMusic:
            connector = credentialProtectedConnector(for: source) { password -> any MusicSourceConnector in
                let accessCode = KeychainService.getPassword(
                    for: FnMusicAPIProtocol.fnConnectAccessCodeAccount(sourceID: source.id)
                )
                return FnMusicSource(
                    sourceID: source.id,
                    host: source.host ?? "",
                    port: source.port,
                    useSSL: source.useSsl,
                    basePath: source.basePath,
                    connectionMode: source.effectiveFnMusicConnectionMode,
                    accessCode: accessCode,
                    username: source.username ?? "",
                    password: password,
                    alternateTLSValidationHostname: source.alternateTLSValidationHostname
                )
            }
        case .daoliyu:
            connector = credentialProtectedConnector(for: source) { password in
                DaoLiYuSource(
                    sourceID: source.id,
                    host: source.host ?? "",
                    port: source.port,
                    useSSL: source.useSsl,
                    basePath: source.basePath,
                    username: source.username ?? "",
                    password: password,
                    alternateTLSValidationHostname: source.alternateTLSValidationHostname
                )
            }
        case .audiobookshelf:
            connector = credentialProtectedConnector(for: source) { secret in
                AudiobookshelfSource(
                    sourceID: source.id,
                    host: source.host ?? "",
                    port: source.port,
                    useSSL: source.useSsl,
                    basePath: source.basePath,
                    username: source.username ?? "",
                    secret: secret,
                    authType: source.authType,
                    alternateTLSValidationHostname: source.alternateTLSValidationHostname,
                    excludedLibraryIDs: Set(source.excludedServerLibraryIDs)
                )
            }
        case .tingReader:
            connector = credentialProtectedConnector(for: source) { password in
                TingReaderSource(
                    sourceID: source.id,
                    host: source.host ?? "",
                    port: source.port,
                    useSSL: source.useSsl,
                    basePath: source.basePath,
                    username: source.username ?? "",
                    password: password,
                    alternateTLSValidationHostname: source.alternateTLSValidationHostname,
                    excludedLibraryIDs: Set(source.excludedServerLibraryIDs)
                )
            }
        case .songloft:
            connector = credentialProtectedConnector(for: source) { password in
                SongloftSource(
                    sourceID: source.id,
                    host: source.host ?? "",
                    port: source.port,
                    useSSL: source.useSsl,
                    basePath: source.basePath,
                    username: source.username ?? "",
                    password: password,
                    alternateTLSValidationHostname: source.alternateTLSValidationHostname
                )
            }
        case .synologyAudioStation:
            connector = credentialProtectedConnector(for: source) { password in
                SynologyAudioStationSource(
                    source: source,
                    password: password,
                    deviceName: source.rememberDevice ? AppConstants.trustedDeviceName : nil
                )
            }
        case .baiduPan:
            connector = BaiduPanSource(sourceID: source.id)
        case .aliyunDrive:
            connector = AliyunDriveSource(sourceID: source.id)
        case .googleDrive:
            connector = GoogleDriveSource(sourceID: source.id, storedAccessMode: source.googleDriveAccessMode)
        case .oneDrive:
            connector = OneDriveSource(sourceID: source.id)
        case .dropbox:
            connector = DropboxSource(sourceID: source.id)
        case .drime:
            connector = DrimeSource(sourceID: source.id)
        case .pan115:
            connector = U115Source(sourceID: source.id)
        case .pan123:
            connector = Pan123Source(sourceID: source.id)
        case .guangya:
            connector = GuangYaSource(sourceID: source.id)
        case .pcloud:
            connector = PCloudSource(sourceID: source.id)
        case .s3:
            // S3 uses host=endpoint, basePath=bucket, and extraConfig holds
            // {"region":..., "dirs":[...]} — read region S3-aware so the dir
            // list sharing the slot doesn't break the lookup.
            connector = credentialProtectedConnector(for: source) { secretKey in
                S3Source(
                    sourceID: source.id,
                    endpoint: source.host ?? "s3.amazonaws.com",
                    port: source.port,
                    region: source.s3Region ?? "us-east-1",
                    bucket: source.basePath ?? "",
                    accessKey: source.username ?? "",
                    secretKey: secretKey,
                    useSsl: source.useSsl,
                    alternateTLSValidationHostname: source.alternateTLSValidationHostname
                )
            }
        case .appleMusic:
            // Apple Music 在系统侧 ApplicationMusicPlayer 播放, 不需要 connector
            // 扫文件 / 解析。给个 unsupported 占位让 switch 完整, 实际 scan
            // 走 AppleMusicLibraryService, play 由 AudioPlayerService 路由。
            connector = UnsupportedSourceConnector(sourceID: source.id, sourceType: .appleMusic)
        }

        return connector
    }

    /// Interactive diagnostics own their connections; scan preflight below keeps
    /// its fast, reusable route selection and its existing blocking semantics.
    func diagnoseAllConnections(
        source: MusicSource,
        endpointProbe: @escaping SourceNetworkFailurePolicy.EndpointProbe = SourceConnectionPreflight.check,
        onProgress: @MainActor (SourceDiagnosticProgress) -> Void
    ) async -> SourceDiagnosticReport {
        let startedAt = Date()
        let configuration = configurationChecks(for: source, explicitDirectories: nil, allConnections: true)
        let candidates: [SourceConnectionCandidate?] = source.type.supportsAdaptiveConnections
            ? source.diagnosticConnectionCandidates.map { Optional($0) }
            : [nil]
        let roots = source.type.scansEntireLibrary ? ["/"] : diagnosticProbeRoots(for: source, explicitDirectories: nil)
        let probesDownload = Self.diagnosticDownloadProbeTypes.contains(source.type)
        var progress = SourceDiagnosticProgress(totalChecks: configuration.count + candidates.reduce(0) {
            $0 + ($1?.endpoint == nil ? 0 : 1) + ($1?.kind == .vendorRemote ? 1 : 0) + 1 + roots.count
                + (probesDownload ? 1 : 0)
        })
        var connections: [SourceDiagnosticConnectionResult] = []
        var routeResults: [(kind: SourceConnectionCandidateKind, isAvailable: Bool)] = []
        var wasCancelled = false
        var lastFailure: (any Error)?
        // A TCP answer is weak evidence on a tunnelled path: a VPN or proxy in
        // TUN mode can complete that handshake on the device itself.
        let pathCondition = await SourceConnectionRuntime.shared.pathCondition()

        func publish() async {
            onProgress(progress)
            await Task.yield()
        }

        func skip(_ title: String) async {
            progress.checks.append(SourceDiagnosticCheck(
                status: .skipped, title: title, message: String(localized: "source_diag_skipped")
            ))
            await publish()
        }

        func perform(
            _ title: String,
            operation: @Sendable () async throws -> SourceDiagnosticCheck
        ) async -> Bool {
            let id = UUID()
            let index = progress.checks.count
            progress.checks.append(SourceDiagnosticCheck(
                id: id, status: .running, title: title, message: String(localized: "source_diag_waiting")
            ))
            await publish()
            let result: SourceDiagnosticCheck
            do {
                try Task.checkCancellation()
                let completed = try await operation()
                try Task.checkCancellation()
                result = completed
            } catch {
                lastFailure = error
                wasCancelled = OperationCancellationPolicy.isCancellation(error)
                result = wasCancelled
                    ? SourceDiagnosticCheck(status: .skipped, title: title, message: String(localized: "source_diag_cancelled"))
                    : diagnosticCheck(for: error, source: source, title: title)
            }
            progress.checks[index] = SourceDiagnosticCheck(
                id: id, status: result.status, title: title, message: result.message, suggestion: result.suggestion
            )
            await publish()
            return result.status == .passed || result.status == .warning
        }

        for check in configuration {
            guard !Task.isCancelled else { wasCancelled = true; break }
            progress.checks.append(check)
            await publish()
        }
        let configurationPassed = !configuration.contains { $0.status == .failed }

        for candidate in candidates {
            guard !Task.isCancelled, !wasCancelled else { wasCancelled = true; break }
            let routeTitle: String
            // 卡片上给线路起过名字(或内网、公网的默认叫法)时,诊断里也这么叫。
            if let candidate, let label = SourceRouteNaming.label(for: candidate, in: source) {
                routeTitle = label.localizedTitle
            } else {
                switch candidate?.kind {
                case .localAddress: routeTitle = String(localized: "source_connection_local")
                case .publicAddress: routeTitle = String(localized: "source_connection_public_direct")
                case .alternative:
                    routeTitle = candidate?.endpoint?.displayDescription ?? String(localized: "source_connection_route")
                case .vendorRemote:
                    routeTitle = source.type == .fnMusic ? "FN Connect" : "QuickConnect"
                case nil: routeTitle = source.type.displayName
                }
            }
            func title(_ stage: String) -> String { "\(routeTitle) · \(stage)" }
            var available = configurationPassed
            var reachabilityCheckIndex: Int?
            if let endpoint = candidate?.endpoint {
                let stageTitle = title(String(localized: "source_diag_reachability_title"))
                let passedMessage = String(localized: pathCondition.usesTunnel
                    ? "source_diag_reachability_ok_tunnel" : "source_diag_reachability_ok")
                // Reachability remains useful even when the saved credential is missing.
                let reachable = await perform(stageTitle) {
                    try await endpointProbe(endpoint)
                    return SourceDiagnosticCheck(
                        status: .passed, title: stageTitle, message: passedMessage
                    )
                }
                if reachable { reachabilityCheckIndex = progress.checks.count - 1 }
                available = available && reachable
            }
            lastFailure = nil
            if wasCancelled || Task.isCancelled { wasCancelled = true; break }

            let loginTitle = title(String(localized: "source_diag_login_title"))
            let connector: (any MusicSourceConnector)?
            if available {
                let temporary = self.connector(for: source, cache: false, diagnosticCandidate: candidate)
                connector = temporary
                let timeout: TimeInterval
                switch source.type {
                case .fnMusic: timeout = FnMusicSource.connectionTimeout + 5
                case .synology, .synologyAudioStation: timeout = SynologyAudioStationSource.connectionTimeout + 5
                default: timeout = 15
                }
                if candidate?.kind == .vendorRemote {
                    let resolutionTitle = title(String(localized: "source_diag_resolution_title"))
                    available = await perform(resolutionTitle) {
                        try await Self.withTimeout(seconds: timeout) {
                            if let preparing = temporary as? any SourceDiagnosticConnectionPreparing {
                                try await preparing.prepareDiagnosticConnection()
                            } else {
                                // Fail-closed credential/scope connectors retain their error.
                                try await temporary.connect()
                            }
                        }
                        return SourceDiagnosticCheck(
                            status: .passed, title: resolutionTitle, message: String(localized: "source_diag_resolution_ok")
                        )
                    }
                }
                if available && !Task.isCancelled && !wasCancelled {
                    available = await perform(loginTitle) {
                        do {
                            try await Self.withTimeout(seconds: timeout) { try await temporary.connect() }
                        } catch {
                            guard !OperationCancellationPolicy.isCancellation(error),
                                  await SSLTrustStore.shared.handleSSLErrorIfNeeded(error) else { throw error }
                            try Task.checkCancellation()
                            try await Self.withTimeout(seconds: timeout) { try await temporary.connect() }
                        }
                        return SourceDiagnosticCheck(
                            status: .passed, title: loginTitle, message: String(localized: "source_diag_connection_ok")
                        )
                    }
                } else if !wasCancelled && !Task.isCancelled {
                    await skip(loginTitle)
                }
                // The port answered but the service behind it never did. Say
                // so on the reachability row instead of leaving it green.
                if !available, !wasCancelled, !Task.isCancelled,
                   candidate?.kind == .localAddress,
                   let index = reachabilityCheckIndex,
                   let failure = lastFailure,
                   Self.isStalledDiagnosticHandshake(failure) {
                    let check = progress.checks[index]
                    progress.checks[index] = SourceDiagnosticCheck(
                        id: check.id,
                        status: .warning,
                        title: check.title,
                        message: String(localized: "source_diag_reachability_unverified"),
                        suggestion: String(localized: "source_diag_reachability_unverified_suggestion")
                    )
                    await publish()
                }
            } else {
                connector = nil
                if candidate?.kind == .vendorRemote {
                    await skip(title(String(localized: "source_diag_resolution_title")))
                }
                await skip(loginTitle)
            }
            // These instances are never put in the playback/scan cache.
            defer { if let connector { retireConnectorAsynchronously(connector) } }
            if wasCancelled || Task.isCancelled { wasCancelled = true; break }

            let connected = available
            for root in roots {
                guard !Task.isCancelled, !wasCancelled else { wasCancelled = true; break }
                let stage = source.type.scansEntireLibrary
                    ? String(localized: "source_diag_library_title")
                    : String(localized: "source_diag_directory_title")
                let directory = SourceDirectoryLabelPolicy.readableFallback(path: root, sourceType: source.type)
                let detail = source.type.scansEntireLibrary ? stage : directory.map { "\(stage) · \($0)" } ?? stage
                let stageTitle = title(detail)
                guard connected, let connector else { await skip(stageTitle); continue }
                let readable = await perform(stageTitle) {
                    let count = try await Self.withTimeout(seconds: 20) {
                        if let audioStation = connector as? SynologyAudioStationSource {
                            return try await audioStation.diagnosticLibraryItemCount()
                        }
                        return try await connector.listFiles(at: root).count
                    }
                    return SourceDiagnosticCheck(
                        status: count == 0 ? .warning : .passed,
                        title: stageTitle,
                        message: count > 0 && source.type.scansEntireLibrary
                            ? String(localized: "source_diag_library_ok")
                            : String(format: String(localized: count == 0
                                ? "source_diag_directory_empty_format" : "source_diag_directory_ok_format"), count),
                        suggestion: count == 0 ? String(localized: "source_diag_directory_empty_suggestion") : ""
                    )
                }
                available = available && readable
            }
            if wasCancelled || Task.isCancelled { wasCancelled = true; break }
            // 列目录不占下载流量:额度用完时上面全部通过,歌却一首也放不了。
            // 这一项只说明能不能下载,不算进这条线路通不通。
            if probesDownload {
                let downloadTitle = title(String(localized: "source_diag_download_title"))
                if available, let prober = connector as? any SourceDiagnosticDownloadProbing {
                    let probeRoots = roots
                    _ = await perform(downloadTitle) {
                        let found = try await Self.withTimeout(seconds: 20) {
                            try await prober.diagnosticDownloadProbe(roots: probeRoots)
                        }
                        return SourceDiagnosticCheck(
                            status: found ? .passed : .skipped,
                            title: downloadTitle,
                            message: String(localized: found
                                ? "source_diag_download_ok" : "source_diag_download_no_song")
                        )
                    }
                } else {
                    await skip(downloadTitle)
                }
                if wasCancelled || Task.isCancelled { wasCancelled = true; break }
            }
            connections.append(SourceDiagnosticConnectionResult(title: routeTitle, isAvailable: available))
            if let kind = candidate?.kind { routeResults.append((kind, available)) }
        }
        // Every route was just tried end to end. Hand the verdict to the
        // route memory the playback, scan and folder-picker connectors share,
        // so the next request does not re-learn it by waiting on a dead LAN.
        if !wasCancelled, !Task.isCancelled,
           let verdict = SourceDiagnosedRoutePolicy.verdict(results: routeResults) {
            await SourceConnectionRuntime.shared.recordDiagnosis(verdict, for: source.id)
            plog("🧭 Route verdict for \(source.id.prefix(8)): use \(verdict.workingKind.rawValue), LAN failed=\(verdict.localFailed)")
        }
        return SourceDiagnosticReport(
            source: source, startedAt: startedAt, checks: progress.checks,
            wasCancelled: wasCancelled || Task.isCancelled, connections: connections
        )
    }

    /// A login or relay resolution that timed out, dropped or failed TLS after
    /// the port had answered.
    nonisolated static func isStalledDiagnosticHandshake(_ error: any Error) -> Bool {
        if let sourceError = error as? SourceError, case .timeout = sourceError { return true }
        if error is FnMusicSource.LoginTimeoutError { return true }
        return SourceNetworkFailurePolicy.isStalledHandshake(error)
    }

    func diagnose(source: MusicSource, directories explicitDirectories: [String]? = nil) async -> SourceDiagnosticReport {
        let startedAt = Date()
        var checks = configurationChecks(for: source, explicitDirectories: explicitDirectories)
        if checks.contains(where: { $0.status == .failed }) {
            return SourceDiagnosticReport(source: source, startedAt: startedAt, checks: checks)
        }

        let connector = connector(for: source)
        let connectionTimeout: TimeInterval
        switch source.type {
        case .fnMusic: connectionTimeout = FnMusicSource.connectionTimeout + 5
        // 连接这一步含登录与权限确认;走 QuickConnect 时还要先解析中转。
        case .synologyAudioStation: connectionTimeout = SynologyAudioStationSource.connectionTimeout + 5
        default: connectionTimeout = 15
        }
        do {
            try await Self.withTimeout(seconds: connectionTimeout) {
                try await connector.connect()
            }
            checks.append(SourceDiagnosticCheck(
                status: .passed,
                title: String(localized: "source_diag_connection_title"),
                message: String(localized: "source_diag_connection_ok")
            ))
        } catch {
            if OperationCancellationPolicy.isCancellation(error) {
                retireDiagnosticConnector(connector, sourceID: source.id)
                checks.append(diagnosticCheck(
                    for: error,
                    source: source,
                    title: String(localized: "source_diag_connection_title")
                ))
                return SourceDiagnosticReport(
                    source: source,
                    startedAt: startedAt,
                    checks: checks,
                    wasCancelled: true
                )
            }
            let recovered = await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
            if recovered {
                do {
                    try await Self.withTimeout(seconds: connectionTimeout) {
                        try await connector.connect()
                    }
                    checks.append(SourceDiagnosticCheck(
                        status: .passed,
                        title: String(localized: "source_diag_connection_title"),
                        message: String(localized: "source_diag_connection_ok")
                    ))
                } catch {
                    if OperationCancellationPolicy.isCancellation(error) {
                        retireDiagnosticConnector(connector, sourceID: source.id)
                        checks.append(diagnosticCheck(
                            for: error,
                            source: source,
                            title: String(localized: "source_diag_connection_title")
                        ))
                        return SourceDiagnosticReport(
                            source: source,
                            startedAt: startedAt,
                            checks: checks,
                            wasCancelled: true
                        )
                    }
                    retireDiagnosticConnector(connector, sourceID: source.id)
                    checks.append(diagnosticCheck(for: error, source: source, title: String(localized: "source_diag_connection_title")))
                    return SourceDiagnosticReport(source: source, startedAt: startedAt, checks: checks)
                }
            } else {
                retireDiagnosticConnector(connector, sourceID: source.id)
                checks.append(diagnosticCheck(for: error, source: source, title: String(localized: "source_diag_connection_title")))
                return SourceDiagnosticReport(source: source, startedAt: startedAt, checks: checks)
            }
        }

        // Feiniu Music is a server catalogue, not a directory tree. Probe the
        // real track-list route through its synthetic root, then stop before
        // the generic folder diagnostics can suggest choosing a NAS path.
        if source.type == .fnMusic {
            do {
                _ = try await Self.withTimeout(seconds: 20) {
                    try await connector.listFiles(at: "/")
                }
                checks.append(SourceDiagnosticCheck(
                    status: .passed,
                    title: source.type.displayName,
                    message: String(localized: "source_diag_scan_ready_ok")
                ))
            } catch {
                retireDiagnosticConnector(connector, sourceID: source.id, disconnect: false)
                checks.append(diagnosticCheck(
                    for: error,
                    source: source,
                    title: source.type.displayName
                ))
                if OperationCancellationPolicy.isCancellation(error) {
                    return SourceDiagnosticReport(
                        source: source,
                        startedAt: startedAt,
                        checks: checks,
                        wasCancelled: true
                    )
                }
            }
            return SourceDiagnosticReport(source: source, startedAt: startedAt, checks: checks)
        }

        let roots = diagnosticProbeRoots(for: source, explicitDirectories: explicitDirectories)
        if roots.isEmpty {
            checks.append(SourceDiagnosticCheck(
                status: .warning,
                title: String(localized: "source_diag_directory_title"),
                message: String(localized: "source_diag_select_dirs"),
                suggestion: String(localized: "source_diag_select_dirs_suggestion")
            ))
        } else {
            do {
                var visibleItems = 0
                for root in roots.prefix(3) {
                    let items = try await Self.withTimeout(seconds: 20) {
                        try await connector.listFiles(at: root)
                    }
                    visibleItems += items.count
                }

                checks.append(SourceDiagnosticCheck(
                    status: visibleItems == 0 ? .warning : .passed,
                    title: String(localized: "source_diag_directory_title"),
                    message: visibleItems == 0
                        ? String(format: String(localized: "source_diag_directory_empty_format"), visibleItems)
                        : String(format: String(localized: "source_diag_directory_ok_format"), visibleItems),
                    suggestion: visibleItems == 0 ? String(localized: "source_diag_directory_empty_suggestion") : ""
                ))
            } catch {
                retireDiagnosticConnector(connector, sourceID: source.id, disconnect: false)
                checks.append(diagnosticCheck(for: error, source: source, title: String(localized: "source_diag_directory_title")))
                return SourceDiagnosticReport(
                    source: source,
                    startedAt: startedAt,
                    checks: checks,
                    wasCancelled: OperationCancellationPolicy.isCancellation(error)
                )
            }
        }

        checks.append(SourceDiagnosticCheck(
            status: checks.contains(where: { $0.status == .warning }) ? .warning : .passed,
            title: String(localized: "source_diag_scan_ready_title"),
            message: String(localized: checks.contains(where: { $0.status == .warning }) ? "source_diag_scan_ready_warning" : "source_diag_scan_ready_ok")
        ))
        return SourceDiagnosticReport(source: source, startedAt: startedAt, checks: checks)
    }

    /// A failed or timed-out preflight must never leave its connector in the
    /// reusable cache. Disconnect asynchronously because the same transport
    /// that ignored operation cancellation may also delay cleanup.
    ///
    /// `disconnect` 只对「connect() 本身失败」成立: 那时这个实例还没建立起
    /// 可用传输, 没有别的持有者。connect 成功之后的探测失败 (listFiles /
    /// 超时) 必须只把它踢出缓存 —— 同一个实例可能正被扫描或播放使用,
    /// 断开它会连带把在途 range 请求一起取消掉。被踢出缓存的实例在最后
    /// 一个持有者用完后自然释放。
    private func retireDiagnosticConnector(
        _ connector: any MusicSourceConnector,
        sourceID: String,
        disconnect: Bool = true
    ) {
        if let cached = connectors[sourceID], Self.isSameConnector(cached, connector) {
            connectors.removeValue(forKey: sourceID)
            connectorScopeFingerprints.removeValue(forKey: sourceID)
            connectorConstructionSignatures.removeValue(forKey: sourceID)
            activeConnectionRoutes.removeValue(forKey: sourceID)
            connectionRouteOwners.removeValue(forKey: sourceID)
        }
        if let cached = unavailableConnectors[sourceID],
           Self.isSameConnector(cached.connector, connector) {
            unavailableConnectors.removeValue(forKey: sourceID)
            connectorConstructionSignatures.removeValue(forKey: sourceID)
        }
        guard disconnect else { return }
        // A routed connector is shared by every caller of this source, and a
        // failed connect may only be the loser of another caller's handshake
        // deadline. The router already disconnects each route it abandons;
        // disconnecting the whole router here cancelled the fallback login a
        // concurrent playback request was still waiting on.
        if connector is any RoutedConnectorProxy { return }
        retireConnectorAsynchronously(connector)
    }

    private func retireConnectorAsynchronously(_ connector: any MusicSourceConnector) {
        Task.detached(priority: .utility) {
            await connector.disconnect()
        }
    }

    private func retireSidecarConnector(_ connector: any MusicSourceConnector) {
        if connector is SMBSource {
            retiredSMBSidecarConnectors.append(connector)
        } else {
            retireConnectorAsynchronously(connector)
        }
    }

    private nonisolated static func isSameConnector(
        _ lhs: any MusicSourceConnector,
        _ rhs: any MusicSourceConnector
    ) -> Bool {
        if let lhs = lhs as? any RoutedConnectorProxy,
           let rhs = rhs as? any RoutedConnectorProxy {
            return lhs.routing === rhs.routing
        }
        return (lhs as AnyObject) === (rhs as AnyObject)
    }

    func scanFailureMessage(for error: Error, source: MusicSource) -> String {
        let advice = Self.advice(for: error, source: source)
        // Structured transport details stay in diagnostics; the scan UI uses
        // the existing localized advice, including HTTP-200 business throttles.
        let actualMessage = error is HTTPResponseFailure ? "" : Self.actualErrorMessage(for: error)
        let message = actualMessage.isEmpty ? advice.message : actualMessage
        guard !advice.suggestion.isEmpty else {
            return "\(advice.title): \(message)"
        }
        return "\(advice.title): \(message) · \(advice.suggestion)"
    }

    /// 这次扫描失败是不是过一会儿自己会好的：连不上、超时、限流、钥匙串在首次解锁前
    /// 读不到。登录失效、没有权限、配置不对这类要用户处理的都不算。
    nonisolated static func isTransientScanFailure(_ error: Error) -> Bool {
        if SourceNetworkFailurePolicy.isNetworkFailure(error) { return true }
        if let failure = error as? HTTPResponseFailure {
            return failure.isRateLimited || failure.retryAfter != nil
                || [429, 503].contains(failure.statusCode)
        }
        if let status = error as? RemoteDirectoryHTTPStatusError { return status.isRateLimited }
        if let fnError = error as? FnConnectError {
            switch fnError {
            case .unreachable, .discoveryUnavailable: return true
            default: return false
            }
        }
        switch error {
        case SourceError.timeout, CloudDriveError.rateLimited,
             CloudDriveError.credentialTemporarilyUnavailable:
            return true
        default:
            return false
        }
    }

    func scanFailureMessage(for report: SourceDiagnosticReport) -> String {
        guard let failure = report.blockingFailure else {
            return String(localized: "source_diag_scan_ready_warning")
        }
        if failure.suggestion.isEmpty {
            return "\(failure.title): \(failure.message)"
        }
        return "\(failure.title): \(failure.message) · \(failure.suggestion)"
    }

    private func configurationChecks(
        for source: MusicSource,
        explicitDirectories: [String]?,
        allConnections: Bool = false
    ) -> [SourceDiagnosticCheck] {
        var checks: [SourceDiagnosticCheck] = []

        let hasUsableConnection = source.type.supportsAdaptiveConnections
            && source.connectionConfiguration != nil
            ? (allConnections ? source.diagnosticConnectionCandidates : source.connectionCandidates).isEmpty == false
            : trimmed(source.host).isEmpty == false
        if source.type.requiresHost, hasUsableConnection == false {
            checks.append(SourceDiagnosticCheck(
                status: .failed,
                title: String(localized: "source_diag_config_title"),
                message: String(localized: "source_diag_config_missing_host"),
                suggestion: String(localized: "source_diag_config_missing_host_suggestion")
            ))
        }

        switch source.type {
        case .local:
            if trimmed(source.basePath).isEmpty {
                checks.append(SourceDiagnosticCheck(
                    status: .failed,
                    title: String(localized: "source_diag_config_title"),
                    message: String(localized: "source_diag_config_missing_local_path"),
                    suggestion: String(localized: "source_diag_config_missing_local_path_suggestion")
                ))
            }
        case .smb:
            if trimmed(source.shareName).isEmpty {
                checks.append(SourceDiagnosticCheck(
                    status: .warning,
                    title: String(localized: "source_diag_config_title"),
                    message: String(localized: "source_diag_config_missing_share"),
                    suggestion: String(localized: "source_diag_config_missing_share_suggestion")
                ))
            }
        case .nfs:
            if trimmed(source.exportPath).isEmpty {
                checks.append(SourceDiagnosticCheck(
                    status: .warning,
                    title: String(localized: "source_diag_config_title"),
                    message: String(localized: "source_diag_config_missing_export"),
                    suggestion: String(localized: "source_diag_config_missing_export_suggestion")
                ))
            }
        case .s3:
            if trimmed(source.basePath).isEmpty {
                checks.append(SourceDiagnosticCheck(
                    status: .failed,
                    title: String(localized: "source_diag_config_title"),
                    message: String(localized: "source_diag_config_missing_bucket"),
                    suggestion: String(localized: "source_diag_config_missing_bucket_suggestion")
                ))
            }
        default:
            break
        }

        checks.append(contentsOf: credentialChecks(for: source))

        let selectedDirectories = explicitDirectories ?? source.scannedDirectories
        if source.type.scansEntireLibrary == false, selectedDirectories.isEmpty {
            checks.append(SourceDiagnosticCheck(
                status: .warning,
                title: String(localized: "source_diag_directory_title"),
                message: String(localized: "source_diag_select_dirs"),
                suggestion: String(localized: "source_diag_select_dirs_suggestion")
            ))
        }

        if checks.contains(where: { $0.title == String(localized: "source_diag_config_title") }) == false {
            checks.append(SourceDiagnosticCheck(
                status: .passed,
                title: String(localized: "source_diag_config_title"),
                message: String(localized: "source_diag_config_ok")
            ))
        }
        if checks.contains(where: { $0.title == String(localized: "source_diag_auth_title") }) == false {
            checks.append(SourceDiagnosticCheck(
                status: .passed,
                title: String(localized: "source_diag_auth_title"),
                message: String(localized: "source_diag_auth_ok")
            ))
        }

        return checks
    }

    private func credentialChecks(for source: MusicSource) -> [SourceDiagnosticCheck] {
        guard source.type.requiresCredentials, source.authType != .none else { return [] }

        let secret: String
        switch KeychainService.connectorCredential(for: source) {
        case .ready(let value):
            secret = value
        case .temporarilyUnavailable(let status):
            plog("⏳ Source diagnostic deferred: credential temporarily unavailable status=\(status)")
            return [SourceDiagnosticCheck(
                status: .failed,
                title: String(localized: "source_diag_auth_title"),
                message: String(localized: "credential_temporarily_unavailable")
            )]
        case .failed(let status):
            plog("⛔ Source diagnostic stopped: credential read failed status=\(status)")
            return [SourceDiagnosticCheck(
                status: .failed,
                title: String(localized: "source_diag_auth_title"),
                message: String(localized: "credential_read_failed")
            )]
        }
        let username = trimmed(source.username)
        var checks: [SourceDiagnosticCheck] = []

        switch source.authType {
        case .password:
            if source.type.supportsAnonymous, username.isEmpty, secret.isEmpty {
                return []
            }
            if username.isEmpty {
                checks.append(SourceDiagnosticCheck(
                    status: .failed,
                    title: String(localized: "source_diag_auth_title"),
                    message: String(localized: "source_diag_auth_missing_username"),
                    suggestion: String(localized: "source_diag_auth_missing_username_suggestion")
                ))
            }
            if secret.isEmpty, source.type != .jellyfin, source.type != .emby {
                checks.append(SourceDiagnosticCheck(
                    status: .failed,
                    title: String(localized: "source_diag_auth_title"),
                    message: String(localized: "source_diag_auth_missing_secret"),
                    suggestion: String(localized: "source_diag_auth_missing_secret_suggestion")
                ))
            }
        case .sshKey, .apiKey, .cookie:
            if secret.isEmpty {
                checks.append(SourceDiagnosticCheck(
                    status: .failed,
                    title: String(localized: "source_diag_auth_title"),
                    message: String(localized: "source_diag_auth_missing_secret"),
                    suggestion: String(localized: "source_diag_auth_missing_secret_suggestion")
                ))
            }
        case .oauth, .none:
            break
        }

        return checks
    }

    private func diagnosticProbeRoots(for source: MusicSource, explicitDirectories: [String]?) -> [String] {
        let selectedDirectories = explicitDirectories ?? source.scannedDirectories
        if selectedDirectories.isEmpty == false {
            return selectedDirectories
        }

        switch source.type {
        case .s3:
            return [""]
        default:
            return ["/"]
        }
    }

    private func diagnosticCheck(for error: Error, source: MusicSource, title: String) -> SourceDiagnosticCheck {
        let advice = Self.advice(for: error, source: source)
        return SourceDiagnosticCheck(
            status: .failed,
            title: title,
            message: advice.message,
            suggestion: advice.suggestion
        )
    }

    private static func advice(for error: Error, source: MusicSource) -> SourceDiagnosticAdvice {
        if let failure = error as? HTTPResponseFailure {
            if failure.isRateLimited || failure.statusCode == 429 || (failure.retryAfter ?? 0) > 0 {
                return advice(for: CloudDriveError.rateLimited, source: source)
            }
            if failure.statusCode == 401 { return authAdvice() }
            if failure.statusCode == 403 {
                return advice(for: CloudDriveError.permissionDenied(.fileRead), source: source)
            }
            return serverAdvice(message: String(localized: "source_diag_advice_invalid_response"))
        }
        if let fnError = error as? FnConnectError {
            let suggestion: String
            switch fnError {
            case .unreachable, .discoveryUnavailable:
                suggestion = networkAdvice().suggestion
            case .musicServiceUnavailable, .invalidResponse:
                suggestion = serverAdvice(message: fnError.localizedDescription).suggestion
            case .invalidID, .serverNotFound, .accessCodeRequired, .accessCodeRejected:
                suggestion = ""
            }
            return SourceDiagnosticAdvice(
                title: String(localized: "source_diag_connection_title"),
                message: fnError.localizedDescription,
                suggestion: suggestion
            )
        }
        if let resolution = error as? SourceRootResolutionError {
            switch resolution {
            case .pickedFilesReselectionRequired, .googleDriveLegacyAccessDisabled:
                // 文案已经说清要做什么(重新选择文件),这里不再叠一句通用建议。
                return SourceDiagnosticAdvice(
                    title: String(localized: "source_diag_auth_title"),
                    message: resolution.localizedDescription,
                    suggestion: ""
                )
            case .requiresReselection:
                break
            }
        }
        if let cloudError = error as? CloudDriveError {
            switch cloudError {
            case .credentialTemporarilyUnavailable:
                return SourceDiagnosticAdvice(
                    title: String(localized: "source_diag_auth_title"),
                    message: String(localized: "credential_temporarily_unavailable"),
                    suggestion: ""
                )
            case .credentialReadFailed:
                return SourceDiagnosticAdvice(
                    title: String(localized: "source_diag_auth_title"),
                    message: String(localized: "credential_read_failed"),
                    suggestion: ""
                )
            case .notAuthenticated, .tokenExpired, .tokenRefreshFailed(_), .tokenPersistenceFailed:
                return SourceDiagnosticAdvice(
                    title: String(localized: "source_diag_advice_oauth_title"),
                    message: String(localized: "source_diag_advice_oauth_message"),
                    suggestion: String(localized: "source_diag_advice_oauth_suggestion")
                )
            case .permissionDenied:
                return SourceDiagnosticAdvice(
                    title: String(localized: "source_diag_advice_permission_title"),
                    message: cloudError.localizedDescription,
                    suggestion: String(localized: "source_diag_advice_permission_suggestion")
                )
            case .rateLimited:
                return SourceDiagnosticAdvice(
                    title: String(localized: "source_diag_advice_rate_title"),
                    message: String(localized: "source_diag_advice_rate_message"),
                    suggestion: String(localized: "source_diag_advice_rate_suggestion")
                )
            case .fileNotFound(let path):
                return pathAdvice(path: path)
            case .downloadQuotaExceeded:
                return SourceDiagnosticAdvice(
                    title: String(localized: "source_diag_advice_download_quota_title"),
                    message: cloudError.localizedDescription,
                    suggestion: String(localized: "source_diag_advice_download_quota_suggestion")
                )
            case .apiError(let code, let message):
                if code == 401 { return authAdvice() }
                if code == 403, source.type == .drime {
                    return SourceDiagnosticAdvice(
                        title: String(localized: "source_diag_advice_permission_title"),
                        message: String(localized: "cloud_permission_file_read"),
                        suggestion: String(localized: "source_diag_advice_permission_suggestion")
                    )
                }
                if code == 403 { return authAdvice() }
                if code == 404 { return pathAdvice(path: message) }
                if code == 429 { return Self.advice(for: CloudDriveError.rateLimited, source: source) }
                return serverAdvice(message: "HTTP \(code) \(message)")
            case .invalidResponse:
                return serverAdvice(message: String(localized: "source_diag_advice_invalid_response"))
            }
        }

        if let audioStationError = error as? SynologyAudioStationError {
            switch audioStationError {
            case .invalidCredentials, .missingCredential:
                return authAdvice()
            case .twoFactorRequired, .invalidOneTimePassword, .accountDisabled, .ipBlocked,
                 .passwordExpired, .noAudioStationPermission, .operationNotPermitted:
                // 这些都要用户去 DSM 或「重新登录」处理,原样说出 DSM 给的原因。
                return SourceDiagnosticAdvice(
                    title: String(localized: "source_diag_auth_title"),
                    message: audioStationError.localizedDescription,
                    suggestion: ""
                )
            case .serverBusy:
                return Self.advice(for: CloudDriveError.rateLimited, source: source)
            default:
                return serverAdvice(message: audioStationError.localizedDescription)
            }
        }

        if let status = error as? RemoteDirectoryHTTPStatusError, status.isRateLimited {
            return Self.advice(for: CloudDriveError.rateLimited, source: source)
        }

        if let sourceError = error as? SourceError {
            switch sourceError {
            case .authenticationFailed:
                return authAdvice()
            case .timeout:
                return timeoutAdvice()
            case .pathNotFound(let path), .fileNotFound(let path):
                return source.type == .fnMusic
                    ? serverAdvice(message: path)
                    : pathAdvice(path: path)
            case .credentialUnavailable(let message):
                return SourceDiagnosticAdvice(
                    title: String(localized: "source_diag_auth_title"),
                    message: message,
                    suggestion: ""
                )
            case .connectionFailed(let message):
                return advice(forMessage: message, source: source)
            }
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorUserAuthenticationRequired, NSURLErrorUserCancelledAuthentication:
                return authAdvice()
            case NSURLErrorTimedOut:
                return timeoutAdvice()
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorInternationalRoamingOff,
                 NSURLErrorDataNotAllowed:
                return networkAdvice()
            case NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorSecureConnectionFailed:
                return SourceDiagnosticAdvice(
                    title: String(localized: "source_diag_advice_certificate_title"),
                    message: String(localized: "source_diag_advice_certificate_message"),
                    suggestion: String(localized: "source_diag_advice_certificate_suggestion")
                )
            default:
                break
            }
        }

        if nsError.domain == NSPOSIXErrorDomain {
            switch nsError.code {
            case Int(EACCES), Int(EPERM):
                return authAdvice()
            case Int(ETIMEDOUT):
                return timeoutAdvice()
            case Int(ECONNREFUSED), Int(EHOSTUNREACH), Int(ENETUNREACH), Int(ENOTCONN), Int(ECONNRESET):
                return networkAdvice()
            case Int(ENOENT):
                return pathAdvice(path: nsError.localizedDescription)
            default:
                break
            }
        }

        return advice(forMessage: error.localizedDescription, source: source)
    }

    private static func actualErrorMessage(for error: Error) -> String {
        if let sourceError = error as? SourceError {
            switch sourceError {
            case .connectionFailed(let message), .credentialUnavailable(let message):
                return message.trimmingCharacters(in: .whitespacesAndNewlines)
            default:
                break
            }
        }
        return error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func advice(forMessage message: String, source: MusicSource) -> SourceDiagnosticAdvice {
        let lower = message.lowercased()
        if lower.contains("auth")
            || lower.contains("password")
            || lower.contains("credential")
            || lower.contains("401")
            || lower.contains("403")
            || lower.contains("登录")
            || lower.contains("密码") {
            return authAdvice()
        }
        if lower.contains("timeout") || lower.contains("timed out") || lower.contains("超时") {
            return timeoutAdvice()
        }
        if lower.contains("not found")
            || lower.contains("no such file")
            || lower.contains("404")
            || lower.contains("path")
            || lower.contains("不存在") {
            return source.type == .fnMusic
                ? serverAdvice(message: message)
                : pathAdvice(path: message)
        }
        if lower.contains("refused")
            || lower.contains("unreachable")
            || lower.contains("offline")
            || lower.contains("cannot connect")
            || lower.contains("no upnp")
            || lower.contains("不可达")
            || lower.contains("拒绝") {
            return networkAdvice()
        }
        if lower.contains("rate") || lower.contains("limit") || lower.contains("限流") {
            return SourceDiagnosticAdvice(
                title: String(localized: "source_diag_advice_rate_title"),
                message: String(localized: "source_diag_advice_rate_message"),
                suggestion: String(localized: "source_diag_advice_rate_suggestion")
            )
        }
        return serverAdvice(message: message.isEmpty ? source.type.displayName : message)
    }

    private static func authAdvice() -> SourceDiagnosticAdvice {
        SourceDiagnosticAdvice(
            title: String(localized: "source_diag_advice_auth_title"),
            message: String(localized: "source_diag_advice_auth_message"),
            suggestion: String(localized: "source_diag_advice_auth_suggestion")
        )
    }

    private static func timeoutAdvice() -> SourceDiagnosticAdvice {
        SourceDiagnosticAdvice(
            title: String(localized: "source_diag_advice_timeout_title"),
            message: String(localized: "source_diag_advice_timeout_message"),
            suggestion: String(localized: "source_diag_advice_timeout_suggestion")
        )
    }

    private static func networkAdvice() -> SourceDiagnosticAdvice {
        SourceDiagnosticAdvice(
            title: String(localized: "source_diag_advice_network_title"),
            message: String(localized: "source_diag_advice_network_message"),
            suggestion: String(localized: "source_diag_advice_network_suggestion")
        )
    }

    private static func pathAdvice(path: String) -> SourceDiagnosticAdvice {
        let detail = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = detail.isEmpty
            ? String(localized: "source_diag_advice_path_message")
            : String(format: String(localized: "source_diag_advice_path_message_format"), detail)
        return SourceDiagnosticAdvice(
            title: String(localized: "source_diag_advice_path_title"),
            message: message,
            suggestion: String(localized: "source_diag_advice_path_suggestion")
        )
    }

    private static func serverAdvice(message: String) -> SourceDiagnosticAdvice {
        SourceDiagnosticAdvice(
            title: String(localized: "source_diag_advice_server_title"),
            message: message,
            suggestion: String(localized: "source_diag_advice_server_suggestion")
        )
    }

    private func trimmed(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private nonisolated static func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let race = CancellableResultRace<T>()
        let operationTask = Task<Void, Never> {
            do {
                _ = race.resolve(.success(try await operation()))
            } catch {
                _ = race.resolve(.failure(error))
            }
        }
        let timeoutTask = Task<Void, Never> {
            do {
                let nanoseconds = (max(0.1, seconds) * 1_000_000_000)
                    .finiteUInt64(or: 100_000_000)
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            if race.resolve(.failure(SourceError.timeout)) {
                operationTask.cancel()
            }
        }

        return try await withTaskCancellationHandler {
            defer { timeoutTask.cancel() }
            return try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                if Task.isCancelled, race.cancel() {
                    operationTask.cancel()
                    timeoutTask.cancel()
                }
            }
        } onCancel: {
            if race.cancel() {
                operationTask.cancel()
                timeoutTask.cancel()
            }
        }
    }

    /// `url` 是否是服务端转码流(带 transcoded 标记)。
    nonisolated static func isTranscodedStreamURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return components.queryItems?.contains(where: { $0.name == transcodedStreamQueryKey }) ?? false
    }

    /// `url` 是否是「按网络选择传输音质」产生的转码流。比
    /// `isTranscodedStreamURL` 更窄 —— 存量的 WMA 转码流不带这个标记。
    nonisolated static func isAdaptiveTranscodedStreamURL(_ url: URL) -> Bool {
        AdaptiveStreamQualityPolicy.isAdaptiveTranscodedStreamURL(url)
    }

    /// 能按「用户设置 + 当前网络」改变取流音质的来源类型。
    ///
    /// Subsonic 系与 Emby / Jellyfin / Plex 的服务端音频转码端点。
    private nonisolated static func supportsAdaptiveTranscoding(_ type: MusicSourceType) -> Bool {
        type.isSubsonicFamily || type == .jellyfin || type == .emby || type == .plex
    }

    /// 这首歌这次该怎么取流。
    ///
    /// 只对支持服务端转码的来源返回非 `.original`。所有判定条件都在
    /// `AdaptiveStreamQualityPolicy` 这个纯函数里, 取流路由与 URL 拼装
    /// 共用同一个结论, 不会各算各的。
    func transcodePlan(for song: Song, source: MusicSource) -> SourceTranscodePlan {
        guard Self.supportsAdaptiveTranscoding(source.type) else { return .original }
        // 媒体服务器的取流地址必须能直接交给播放层。多路由 / 备用 TLS 身份 /
        // 明文或自签端点的源要留在连接器里取流, 那种情况下 `streamingURL`
        // 会返回 nil —— 与其让计划和现实打架(最后退化成整份下载原文件),
        // 不如在这里就保持原始音质。
        if source.type.isMediaServer, requiresConnectorBackedHTTPTransport(for: source) {
            return .original
        }
        let settings = PlaybackSettings.load()
        let format = settings.streamTranscodeFormat
        // 本地解不了的格式(WMA)必须由服务端转码, 与用户的音质设置无关。
        // 让它走和「按网络转码」同一条链路: 独立的转码目录、安装前校验、
        // 下完可拖动、提前准备下一首。
        //
        // 这一条不能交给下面的策略函数 —— 它会因为 `requiresCompleteLocalFile`
        // 把 WMA 判成 `.original`。整轨 CUE 分轨除外: 每条分轨都会各转一份
        // 整专辑, 放大倍数比它解决的问题更糟, 那种组合保持原样。
        if source.type.isSubsonicFamily,
           SubsonicSource.requiresServerTranscode(song.fileFormat),
           !song.isCueTrack {
            return .transcode(bitRateKbps: SubsonicSource.transcodeBitRate, format: format)
        }
        // 两项都是默认的 `.original` 时策略第一步就返回, 下面的判断都走不到。
        guard settings.wifiStreamQuality != .original
                || settings.cellularStreamQuality != .original else {
            return .original
        }
        let monitor = NetworkMonitor.shared
        return AdaptiveStreamQualityPolicy.plan(
            wifiPreference: settings.wifiStreamQuality,
            cellularPreference: settings.cellularStreamQuality,
            isExpensive: monitor.isExpensive,
            isConstrained: monitor.isConstrained,
            underlyingCellularOnly: monitor.routePathCondition.underlyingCellularOnly,
            formatIsLossless: song.codecFormat.isLossless,
            formatRequiresCompleteLocalFile: (song.isDiscImageTrack || FileFormatRouter.requiresCompleteLocalFile(song.fileFormat)),
            isCueTrack: song.isCueTrack,
            sourceBitRateKbps: song.bitRate,
            fileSize: song.fileSize,
            duration: song.duration,
            transcodeFormat: format
        )
    }

    static func isCellularStreamQualityActive() -> Bool {
        let monitor = NetworkMonitor.shared
        return monitor.isExpensive
            || monitor.isConstrained
            || monitor.routePathCondition.underlyingCellularOnly
    }

    func supportsUserAdaptiveStreamQuality(for song: Song, source: MusicSource) -> Bool {
        guard Self.supportsAdaptiveTranscoding(source.type) else { return false }
        if source.type.isMediaServer, requiresConnectorBackedHTTPTransport(for: source) {
            return false
        }
        if source.type.isSubsonicFamily,
           SubsonicSource.requiresServerTranscode(song.fileFormat) {
            return false
        }
        guard song.duration.isFinite, song.duration > 0,
              !song.isCueTrack,
              !song.isDiscImageTrack,
              !FileFormatRouter.requiresCompleteLocalFile(song.fileFormat) else {
            return false
        }
        return true
    }

    func transcodePlan(for song: Song) async -> SourceTranscodePlan {
        guard let source = (try? await sourcesProvider())?
            .first(where: { $0.id == song.sourceID && !$0.isDeleted }) else {
            return .original
        }
        return transcodePlan(for: song, source: source)
    }

    /// 服务端转码产物的落盘位置。
    ///
    /// **绝不是** `cacheURL(for:)` —— 那是原文件的持久缓存。转码产物是一次性的
    /// 临时件, 放在 Caches 下自己的目录里, 不进缓存索引、不参与用户配置的
    /// 音频缓存额度, 只受本目录自己的上限约束。
    nonisolated static func adaptiveTranscodeDirectoryURL() -> URL {
        FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(
                AdaptiveStreamQualityPolicy.transcodeCacheDirectoryName,
                isDirectory: true
            )
    }

    func adaptiveTranscodeFileURL(for song: Song, bitRateKbps: Int, format: StreamTranscodeFormat = .mp3) -> URL {
        let directory = Self.adaptiveTranscodeDirectoryURL()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(
            AdaptiveStreamQualityPolicy.transcodeFileName(
                songID: song.id,
                bitRateKbps: bitRateKbps,
                format: format
            )
        )
    }

    /// 已经完整落盘的转码产物。`StreamingDownloadDecoder` 只在整段下载
    /// 结束后才原子安装到这个路径, 所以「文件存在」即「完整」。
    func completedAdaptiveTranscodeURL(for song: Song, bitRateKbps: Int, format: StreamTranscodeFormat = .mp3) -> URL? {
        let url = Self.adaptiveTranscodeFileURL(song: song, bitRateKbps: bitRateKbps, format: format)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private nonisolated static func adaptiveTranscodeFileURL(song: Song, bitRateKbps: Int, format: StreamTranscodeFormat = .mp3) -> URL {
        adaptiveTranscodeDirectoryURL().appendingPathComponent(
            AdaptiveStreamQualityPolicy.transcodeFileName(
                songID: song.id,
                bitRateKbps: bitRateKbps,
                format: format
            )
        )
    }

    /// 正在物化的那份转码产物的文件名, 清理时要保护它。
    private var inFlightAdaptiveTranscodeName: String? {
        adaptiveTranscodeMaterialization?.name
    }

    /// 取一份完整的转码产物 —— 已经在盘上就直接返回, 否则下载+校验+原子安装。
    ///
    /// 预取与播放共用这一个入口, 因此两条路不可能同时写同一个文件:
    /// 播放撞上在途预取时会 join 它, 而不是另起一份下载。
    func materializeAdaptiveTranscode(
        song: Song,
        bitRateKbps: Int,
        streamURL: URL,
        sourceStreamEpoch: UInt64
    ) async -> URL? {
        let format = AdaptiveStreamQualityPolicy.plan(fromResolvedURL: streamURL).transcodedFormat ?? .mp3
        let destination = adaptiveTranscodeFileURL(for: song, bitRateKbps: bitRateKbps, format: format)
        let name = destination.lastPathComponent
        if FileManager.default.fileExists(atPath: destination.path) {
            lastServedAdaptiveTranscodeName = name
            return destination
        }
        if let existing = adaptiveTranscodeMaterialization {
            if existing.name == name {
                return await existing.task.value
            }
            // 换歌了: 上一份预取没人要, 取消它腾出带宽。
            existing.control.cancel()
            existing.task.cancel()
        }
        // 先把目录压回上限, 保护即将写入的这一份。
        pruneAdaptiveTranscodeCache(alsoKeeping: [name])
        let maximumBytes = AdaptiveStreamQualityPolicy.maximumTranscodedTransferBytes(
            bitRateKbps: bitRateKbps,
            duration: song.duration
        )
        let sourceID = song.sourceID
        let control = StreamingDownloadSessionControl()
        let task = Task<URL?, Never> {
            do {
                return try await StreamingDownloadDecoder.materializeCompleteFile(
                    from: streamURL,
                    to: destination,
                    maximumDownloadBytes: Int(clamping: maximumBytes),
                    sourceID: sourceID,
                    streamEpoch: sourceStreamEpoch,
                    control: control
                )
            } catch {
                if !(error is CancellationError) {
                    plog("⚠️ Transcode materialization failed for '\(song.title)': \(error.localizedDescription)")
                }
                return nil
            }
        }
        adaptiveTranscodeMaterialization = (name, task, control)
        let result = await task.value
        if adaptiveTranscodeMaterialization?.name == name {
            adaptiveTranscodeMaterialization = nil
        }
        if result != nil {
            lastServedAdaptiveTranscodeName = name
        }
        return result
    }

    /// 播放方放弃等待(切歌 / 停止)时调用, 立刻中断那份已经没人要的下载。
    ///
    /// 不中断的话, 播放器开下一首之前要等上一首的解码任务退役, 而那个任务正卡在
    /// 对这份下载的等待上 —— 转码文件还没下完时连按下一首, 每一下都会被上一首
    /// 剩余的下载时间拖住。只认播放方: 预取一侧被取消不会走到这里, 所以不会把
    /// 播放正在等的下载一起砍掉。
    func cancelAdaptiveTranscodeMaterialization(named name: String) {
        guard let existing = adaptiveTranscodeMaterialization, existing.name == name else { return }
        existing.control.cancel()
        existing.task.cancel()
    }

    /// 这首歌在这个码率下的转码产物文件名 —— 也是在途物化的识别键。
    func adaptiveTranscodeFileName(for song: Song, bitRateKbps: Int, format: StreamTranscodeFormat = .mp3) -> String {
        AdaptiveStreamQualityPolicy.transcodeFileName(songID: song.id, bitRateKbps: bitRateKbps, format: format)
    }

    /// 队列预取: 解析出 adaptive 地址后走同一个单飞物化入口。
    private func prefetchAdaptiveTranscode(
        song: Song,
        source: MusicSource,
        bitRateKbps: Int,
        format: StreamTranscodeFormat
    ) async {
        let destination = adaptiveTranscodeFileURL(for: song, bitRateKbps: bitRateKbps, format: format)
        guard !FileManager.default.fileExists(atPath: destination.path) else { return }
        guard !(await playbackSourceEndpointsAreUnavailable(for: source)) else { return }
        let conn = connector(for: source)
        guard let adaptive = conn as? any NetworkAdaptiveTranscodingConnector else { return }
        do {
            try Task.checkCancellation()
            try await conn.connect()
            let streamEpoch = CloudPlaybackSource.streamEpochTicket(sourceID: source.id)
            guard let streamURL = try await adaptive.streamingURL(
                for: song.filePath,
                transcode: .transcode(bitRateKbps: bitRateKbps, format: format)
            ) else { return }
            try Task.checkCancellation()
            plog("⏩ Transcode prefetch: '\(song.title)' @\(bitRateKbps)kbps")
            _ = await materializeAdaptiveTranscode(
                song: song,
                bitRateKbps: bitRateKbps,
                streamURL: streamURL,
                sourceStreamEpoch: streamEpoch
            )
        } catch {
            if !(error is CancellationError) {
                plog("⚠️ Transcode prefetch failed for '\(song.title)': \(error.localizedDescription)")
            }
        }
    }

    /// 清理转码目录, 同时保护正在物化的那一份。
    func pruneAdaptiveTranscodeCache(alsoKeeping names: Set<String>) {
        var protectedNames = names
        if let inFlight = inFlightAdaptiveTranscodeName {
            protectedNames.insert(inFlight)
        }
        if let lastServed = lastServedAdaptiveTranscodeName {
            protectedNames.insert(lastServed)
        }
        let keeping = protectedNames
        Task.detached(priority: .utility) {
            Self.pruneAdaptiveTranscodeCache(keeping: keeping)
        }
    }

    /// 把转码目录压回容量上限。开始写一份新的转码产物之前调用,
    /// 正在播的与正在物化的那两份由 `keeping` 保护。因为是先清后写,
    /// 目录最多临时超出一首歌的体积。
    nonisolated static func pruneAdaptiveTranscodeCache(keeping protectedNames: Set<String> = []) {
        let directory = adaptiveTranscodeDirectoryURL()
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var records: [AdaptiveTranscodeFileRecord] = []
        records.reserveCapacity(entries.count)
        for entry in entries {
            let values = try? entry.resourceValues(
                forKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey]
            )
            let byteCount = Int64(values?.fileSize ?? 0)
            let accessed = values?.contentAccessDate
                ?? values?.contentModificationDate
                ?? Date(timeIntervalSince1970: 0)
            records.append(
                AdaptiveTranscodeFileRecord(
                    name: entry.lastPathComponent,
                    byteCount: byteCount,
                    lastAccessedAt: accessed
                )
            )
        }
        let victims = AdaptiveStreamQualityPolicy.filesToEvict(records, keeping: protectedNames)
        for victim in victims {
            try? manager.removeItem(at: directory.appendingPathComponent(victim))
        }
    }

    enum ResolvedSTRMTarget: Sendable {
        case remote(URL)
        case sourcePath(String)
        case openListSourcePath(String, URL)
    }

    func resolveSTRMTarget(
        for song: Song,
        connector: any MusicSourceConnector,
        playbackScope: (expectedScope: String, streamEpoch: UInt64)? = nil
    ) async throws -> ResolvedSTRMTarget {
        // Older server scans stored virtual item paths with a .strm suffix.
        // Their media endpoint already resolves the descriptor on the server.
        if let source = try await sourcesProvider().first(where: { $0.id == song.sourceID }),
           source.type.isMediaServer || source.type.isSubsonicFamily {
            return .sourcePath(song.filePath)
        }
        let descriptor = try await connector.readSTRMDescriptor(path: song.filePath)
        if let playbackScope {
            try await ensureCurrentPlaybackResolutionScope(
                sourceID: song.sourceID,
                expectedScope: playbackScope.expectedScope,
                streamEpoch: playbackScope.streamEpoch
            )
        }
        switch descriptor.target {
        case .remote(let url):
            return .remote(url)
        case .sourcePath(let reference):
            guard let path = STRMSourcePathResolver.resolve(reference, relativeTo: song.filePath) else {
                throw STRMDescriptorError.invalidTarget
            }
            if let webDAV = connector as? any OpenListSTRMResolvingConnector,
               let originURL = try await webDAV.openListSTRMURL(for: path) {
                if let playbackScope {
                    try await ensureCurrentPlaybackResolutionScope(
                        sourceID: song.sourceID,
                        expectedScope: playbackScope.expectedScope,
                        streamEpoch: playbackScope.streamEpoch
                    )
                }
                return .openListSourcePath(path, originURL)
            }
            return .sourcePath(path)
        }
    }

    /// - Parameter transcodePlanOverride: 一次播放(playID)内必须始终用同一个
    ///   取流计划。seek / 断流恢复会重新解析 URL, 那时不能再读一次网络状态 ——
    ///   中途切网会让同一首歌的解码器种类与时间轴漂移。传 nil 表示现场计算
    ///   (新歌开播)。
    func resolveURL(
        for song: Song,
        acquirePlaybackCacheLease: Bool = true,
        transcodePlanOverride: SourceTranscodePlan? = nil
    ) async throws -> URL {
        if song.isDiscImageTrack {
            let sources = try await sourcesProvider()
            guard let source = sources.first(where: { $0.id == song.sourceID }) else {
                throw SourceError.fileNotFound(song.filePath)
            }
            let expectedScope = Self.audioCacheScopeSignature(for: source)
            let streamEpoch = CloudPlaybackSource.streamEpochTicket(sourceID: source.id)
            try await ensureCurrentPlaybackResolutionScope(sourceID: source.id, expectedScope: expectedScope, streamEpoch: streamEpoch)
            if let cached = ISOAudioTrackCache.cachedURL(song: song, scope: expectedScope) { return cached }
            if source.type != .local || isCloudBackedLocalSource(source) {
                _ = await ensureAudioCacheScopeValidated(for: source.id)
            }
            try await ensureCurrentPlaybackResolutionScope(sourceID: source.id, expectedScope: expectedScope, streamEpoch: streamEpoch)
            let conn = connector(for: source)
            let result: URL
            if let image = cachedURL(for: song) {
                let file = try FileHandle(forReadingFrom: image)
                defer { try? file.close() }
                result = try await ISOAudioTrackCache.shared.materialize(song: song, scope: expectedScope) { offset, length in
                    try file.seek(toOffset: UInt64(offset))
                    return try file.read(upToCount: Int(length)) ?? Data()
                }
            } else {
                try await conn.connect()
                result = try await ISOAudioTrackCache.shared.materialize(song: song, scope: expectedScope) { offset, length in
                    try await conn.fetchRange(path: song.filePath, offset: offset, length: length)
                }
            }
            try await ensureCurrentPlaybackResolutionScope(sourceID: source.id, expectedScope: expectedScope, streamEpoch: streamEpoch)
            return result
        }
        // 纯本地磁盘源的音频本来就是本地持久文件，从不进音频缓存，跳过缓存范围校验与
        // 缓存租约避免冷启动扫缓存目录（#170）。位于 iCloud / 文件提供者中的本地源则
        // 先查缓存，命中时直接零等待播放，不再受系统逐出影响。读不到源列表时照旧先查缓存。
        let knownSources = try? await sourcesProvider()
        let isPlainLocalSource = knownSources?.first(where: { $0.id == song.sourceID }).map {
            $0.type == .local && !isCloudBackedLocalSource($0)
        } ?? false
        if !isPlainLocalSource {
            _ = await ensureAudioCacheScopeValidated(for: song.sourceID)
            // Priority 1: Cached local file (instant playback). 必须在 connect() 之前判断:
            // 源不可达(断网 / NAS 关机 / 登录态失效)时 connect() 会抛错。连本地
            // sourcesProvider 都不应挡在缓存前面，让完整离线文件成为真正的零网络路径。
            if acquirePlaybackCacheLease,
               let cached = await cachedURLWithPlaybackLease(for: song) {
                return cached
            }
            if !acquirePlaybackCacheLease, let cached = cachedPlaybackURL(for: song) {
                return cached
            }
        }

        let sources: [MusicSource]
        if let knownSources {
            sources = knownSources
        } else {
            sources = try await sourcesProvider()
        }
        guard let source = sources.first(where: { $0.id == song.sourceID }) else {
            throw SourceError.fileNotFound("Source not found for song: \(song.title)")
        }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        let streamEpoch = CloudPlaybackSource.streamEpochTicket(sourceID: source.id)
        try await ensureCurrentPlaybackResolutionScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )

        if isSourceManuallyOffline(source) {
            throw SourceError.connectionFailed(
                await playbackSourceUnreachableMessage(sourceID: source.id, skippedSongs: false)
            )
        }

        if await playbackSourceEndpointsAreUnavailable(for: source) {
            throw SourceError.connectionFailed(String(localized: "status_network_unavailable"))
        }
        try Task.checkCancellation()
        let conn = connector(for: source)
        try await conn.connect()
        try await ensureCurrentPlaybackResolutionScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )

        // 本次取流计划只算一次, 取流路由与 URL 拼装共用它。
        let transcodePlan = transcodePlanOverride
            ?? self.transcodePlan(for: song, source: source)

        let prefersAuthenticatedSubsonicWANStream =
            shouldPreferAuthenticatedSubsonicWANStream(
                source: source,
                song: song,
                plan: transcodePlan
            )

        if song.isStreamDescriptor {
            let target = try await resolveSTRMTarget(
                for: song,
                connector: conn,
                playbackScope: (expectedScope, streamEpoch)
            )
            try await ensureCurrentPlaybackResolutionScope(
                sourceID: source.id,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch
            )
            switch target {
            case .remote(let url):
                return url
            case .openListSourcePath(let path, let url):
                // STRM 描述符指向的是外部地址, 服务端转码参数对它没有意义 ——
                // 显式按 .original 判定, 这条分支行为一行不变。
                if permitsConfiguredDirectURL(for: source, song: song, plan: .original),
                   !requiresConnectorBackedHTTPTransport(for: source) {
                    return url
                }
                guard let webDAV = conn as? any OpenListSTRMResolvingConnector else {
                    throw SourceError.connectionFailed("OpenList STRM transport unavailable")
                }
                let local = try await webDAV.localOpenListSTRMURL(for: path)
                try await ensureCurrentPlaybackResolutionScope(
                    sourceID: source.id,
                    expectedScope: expectedScope,
                    streamEpoch: streamEpoch
                )
                return local
            case .sourcePath(let path):
                // Legacy server STRM rows can still carry the wrapper's byte
                // length. Materialize them before choosing a bounded decoder.
                if !source.type.isMediaServer, !source.type.isSubsonicFamily,
                   permitsConfiguredDirectURL(for: source, song: song, plan: .original) {
                    let streamURL = try await conn.streamingURL(for: path)
                    try await ensureCurrentPlaybackResolutionScope(
                        sourceID: source.id,
                        expectedScope: expectedScope,
                        streamEpoch: streamEpoch
                    )
                    if let streamURL {
                        return streamURL
                    }
                }
                let local = try await conn.localURL(for: path)
                try await ensureCurrentPlaybackResolutionScope(
                    sourceID: source.id,
                    expectedScope: expectedScope,
                    streamEpoch: streamEpoch
                )
                return local
            }
        }

        // Priority 2: connector-backed Range streaming via CloudPlaybackSource —
        // 边下边播, ~500ms 出首个 PCM buffer。AudioPlayerService 看到
        // cloud-stream:// scheme 后会调 makeStreamingInputSource 走 sparse cache。
        // 对高延迟 WAN NAS, Priority 3 的 plain HTTP URL 更稳: 播放层会直接
        // 对这个 URL 做 Range, 避免每个 chunk 都回到 connector/API。
        if shouldUseRangeStreamingForPlayback(source: source, song: song, plan: transcodePlan) {
            var components = URLComponents()
            components.scheme = Self.cloudStreamingScheme
            components.host = song.sourceID
            components.path = song.filePath.hasPrefix("/") ? song.filePath : "/" + song.filePath
            if let url = components.url {
                return url
            }
        }

        // Complete-file formats and projected LAN endpoints cannot safely
        // escape to a generic player session: the former would repeat the
        // download there, while the latter would lose its public TLS identity.
        // Subsonic-family formats that are deliberately transcoded to a
        // progressive MP3 stream retain that existing direct-stream behavior
        // unless their endpoint needs connector-owned TLS handling.
        // 多线路的 Subsonic 系源按当前线路判断转码流(PM-6ZGYX8):否则转码设置
        // 不生效, 每首都整首下原文件, 起播要等整首下完。
        if !prefersAuthenticatedSubsonicWANStream,
           !permitsConfiguredDirectURL(for: source, song: song, plan: transcodePlan),
           !permitsRoutedTranscodedStream(for: source, song: song, plan: transcodePlan, connector: conn) {
            let local = try await conn.localURL(for: song.filePath)
            try await ensureCurrentPlaybackResolutionScope(
                sourceID: source.id,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch
            )
            return local
        }

        // Priority 3: plain HTTP streaming URL. For known-size audio the
        // player now wraps it in an HTTP Range InputSource; unknown-size
        // legacy rows still fall back to StreamingDownloadDecoder.
        //
        // 计划为转码时走细化协议的重载, 让连接器把同一个结论拼进 URL。
        // 计划为 .original 时仍然调原方法, 与改动前逐字一致。
        let streamURL: URL?
        if transcodePlan.isTranscode,
           let adaptive = conn as? any NetworkAdaptiveTranscodingConnector {
            streamURL = try await adaptive.streamingURL(for: song.filePath, transcode: transcodePlan)
        } else {
            streamURL = try await conn.streamingURL(for: song.filePath)
        }
        try await ensureCurrentPlaybackResolutionScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )
        if let streamURL {
            return streamURL
        }
        // Priority 4: Download to local (sources without streaming URL).
        let local = try await conn.localURL(for: song.filePath)
        try await ensureCurrentPlaybackResolutionScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )
        return local
    }

    /// Resolves a complete-file playback source without losing connector
    /// transport context. Only a genuinely external STRM target may remain an
    /// HTTP(S) URL; configured source paths are materialized by their connector.
    func resolveFullDownloadSourceURL(for song: Song) async throws -> URL {
        if song.isDiscImageTrack { return try await resolveURL(for: song) }
        if let cached = await cachedURLWithPlaybackLease(for: song) {
            return cached
        }

        let sources = try await sourcesProvider()
        guard let source = sources.first(where: {
            $0.id == song.sourceID && $0.isEnabled && !$0.isDeleted
        }) else {
            throw SourceError.fileNotFound("Source not found for song: \(song.title)")
        }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        let streamEpoch = CloudPlaybackSource.streamEpochTicket(sourceID: source.id)
        try await ensureCurrentPlaybackResolutionScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )
        let connector = connector(for: source)
        try await connector.connect()
        try await ensureCurrentPlaybackResolutionScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )
        if song.isStreamDescriptor {
            let target = try await resolveSTRMTarget(
                for: song,
                connector: connector,
                playbackScope: (expectedScope, streamEpoch)
            )
            try await ensureCurrentPlaybackResolutionScope(
                sourceID: source.id,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch
            )
            switch target {
            case .remote(let url):
                return url
            case .openListSourcePath(let path, _):
                guard CompleteFileTransferPolicy.route(for: .connectorResolvedURL) == .connector,
                      let webDAV = connector as? any OpenListSTRMResolvingConnector else {
                    throw SourceError.connectionFailed("OpenList STRM transport unavailable")
                }
                let local = try await webDAV.localOpenListSTRMURL(for: path)
                try await ensureCurrentPlaybackResolutionScope(
                    sourceID: source.id,
                    expectedScope: expectedScope,
                    streamEpoch: streamEpoch
                )
                return local
            case .sourcePath(let path):
                let local = try await connector.localURL(for: path)
                try await ensureCurrentPlaybackResolutionScope(
                    sourceID: source.id,
                    expectedScope: expectedScope,
                    streamEpoch: streamEpoch
                )
                return local
            }
        }

        let local = try await connector.localURL(for: song.filePath)
        try await ensureCurrentPlaybackResolutionScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )
        return local
    }

    func resolveVideoAsset(for song: Song) async throws -> MusicVideoPlaybackAsset? {
        guard let mvPath = normalizedMusicVideoPath(for: song) else { return nil }
        guard MusicVideoCompatibilityPolicy.needsConversion(path: mvPath, for: song) else {
            return try await resolveOriginalVideoAsset(
                for: song,
                mvPath: mvPath,
                requiresCompleteLocalFile: false
            )
        }
        // MKV、AVI、FLV 等 AVPlayer 打不开的容器第一次播放时改写成 MP4 并留在
        // 缓存里；再播放时既不用连源也不用重新下载原文件。改写需要完整的本地
        // 原文件，所以这里不走边下边播。
        let identity: String
        if song.usesEmbeddedMusicVideo {
            let sources = try await sourcesProvider()
            guard let source = sources.first(where: { $0.id == song.sourceID && $0.isEnabled && !$0.isDeleted }) else {
                throw SourceError.fileNotFound(mvPath)
            }
            let scope = MusicSourceSecurityRevision.cacheNamespace(scopedFingerprint: Self.audioCacheScopeSignature(for: source))
            identity = MusicVideoCompatibilityConverter.embeddedIdentity(song: song, namespace: scope)
        } else {
            identity = MusicVideoCompatibilityConverter.identity(sourceID: song.sourceID, path: mvPath,
                                                                 fileSize: song.isStandaloneMusicVideo ? song.fileSize : 0)
        }
        if let converted = await MusicVideoCompatibilityConverter.shared.cachedURL(identity: identity) {
            return .url(converted)
        }
        let status = MusicVideoPreparationStatus.shared
        let songID = song.id
        status.begin(songID: songID)
        defer { status.finish(songID: songID) }
        guard case .url(let original)? = try await resolveOriginalVideoAsset(
            for: song,
            mvPath: mvPath,
            requiresCompleteLocalFile: true
        ), original.isFileURL else {
            return nil
        }
        return .url(try await MusicVideoCompatibilityConverter.shared.playableURL(
            for: original,
            identity: identity,
            progress: { fraction in
                Task { @MainActor in status.update(songID: songID, fraction: fraction) }
            }
        ))
    }

    private func resolveOriginalVideoAsset(
        for song: Song,
        mvPath: String,
        requiresCompleteLocalFile: Bool
    ) async throws -> MusicVideoPlaybackAsset? {
        // 独立 MV(mvPath == filePath): 文件本体已离线下载时直接本地播,
        // 不再经视频缓存重复下载同一份字节。
        if song.usesEmbeddedMusicVideo {
            if let cached = await cachedURLForBackgroundRead(for: song) { return .url(cached) }
            if let local = await directLocalFileURL(for: song) { return .url(local) }
        }
        if song.isStandaloneMusicVideo,
           let cached = await cachedURLWithPlaybackLease(for: song) {
            return .url(cached)
        }

        // Resolve the authoritative local source row before deriving a cache
        // path. A process-local sourceID mapping can be stale after an endpoint
        // or account edit and would otherwise return the previous scope's bytes.
        let sources = try await sourcesProvider()
        guard let source = sources.first(where: { $0.id == song.sourceID && !$0.isDeleted }) else {
            throw SourceError.fileNotFound("Source not found for song: \(song.title)")
        }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        let streamEpoch = CloudPlaybackSource.streamEpochTicket(sourceID: source.id)
        let sourceNamespace = MusicSourceSecurityRevision.cacheNamespace(
            scopedFingerprint: expectedScope
        )
        try await ensureCurrentMusicVideoScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )

        if !song.usesEmbeddedMusicVideo, let url = URL(string: mvPath), let scheme = url.scheme, !scheme.isEmpty {
            return .url(url)
        }

        // 视频缓存命中同样必须完全脱离源连接。旧路径先 connect()，NAS 关机或
        // 飞行模式时会在本地文件检查前等待超时，连已经缓存的视频也播不了。
        let target = videoCacheURL(
            sourceID: song.sourceID,
            path: mvPath,
            namespace: sourceNamespace
        )
        if FileManager.default.fileExists(atPath: target.path) {
            try await ensureCurrentMusicVideoScope(
                sourceID: source.id,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch
            )
            recordVideoCacheAccess(target)
            revalidateCachedVideoIfReachable(
                path: mvPath,
                sourceID: song.sourceID,
                target: target
            )
            return .url(target)
        }

        // 缓存音频是完整的、但 sidecar MV 不在本地时，未知或不可达的网络
        // 都直接回落音频。这样冷启动后立刻断网播放也不会卡在远端 MV 超时；
        // 已缓存 MV 已在上方优先命中，不会被这个回落误伤。
        if OfflinePlaybackPolicy.shouldSkipRemoteMusicVideo(
            hasUsableCachedAudio: cachedPlaybackURL(for: song) != nil,
            isStandaloneMusicVideo: song.isStandaloneMusicVideo || song.usesEmbeddedMusicVideo,
            hasDeterminedNetworkPath: NetworkMonitor.shared.hasDeterminedPath,
            isNetworkReachable: NetworkMonitor.shared.isReachable
        ) {
            return nil
        }

        let conn = connector(for: source)
        try await conn.connect()
        try await ensureCurrentMusicVideoScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )

        if !song.usesEmbeddedMusicVideo, !requiresCompleteLocalFile, !requiresConnectorBackedHTTPTransport(for: source) {
            let streamURL = try await conn.streamingURL(for: mvPath)
            try await ensureCurrentMusicVideoScope(
                sourceID: source.id,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch
            )
            if let streamURL {
                return .url(streamURL)
            }
        }

        if source.type.category == .local {
            let localURL = try await conn.localURL(for: mvPath)
            try await ensureCurrentMusicVideoScope(
                sourceID: source.id,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch
            )
            return .url(localURL)
        }

        // 完整缓存直接本地播, 远端 size 校验放到后台 —— 命中路径不付
        // listFiles 的网络往返, 远端文件被替换时删缓存让下次播放重下。
        // 边下边播: 知道远端大小的 range 源用 resource loader 即点即播,
        // 后台顺序下载并行把完整文件落进缓存(loader 读已覆盖的前缀省流量)。
        if !requiresCompleteLocalFile, source.supportsRangeStreaming {
            let expectedSize: Int64?
            if song.usesEmbeddedMusicVideo, song.fileSize > 0 {
                expectedSize = song.fileSize
            } else {
                expectedSize = try? await Self.musicVideoFileSize(path: mvPath, connector: conn)
            }
            try await ensureCurrentMusicVideoScope(
                sourceID: source.id,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch
            )
            if let expectedSize, expectedSize > 0 {
            let loader = MusicVideoStreamingLoader(
                connector: conn,
                sourceID: source.id,
                streamEpoch: streamEpoch,
                scopeIsCurrent: { [weak self] in
                    guard let self else { return false }
                    return await self.sourceScopeIsCurrent(
                        sourceID: source.id,
                        expectedScope: expectedScope
                    )
                },
                path: mvPath,
                contentLength: expectedSize,
                videoExtension: MusicVideoCompatibilityPolicy.format(for: song, path: mvPath)?.rawValue,
                cacheTarget: target,
                chunkBytes: Self.videoCacheChunkBytes
            )
            if let asset = loader.makeAsset() {
                ensureMusicVideoCacheDownload(for: mvPath, source: source, connector: conn, expectedSize: expectedSize)
                return .streaming(asset, loader)
            }
            }
        }

        // 兜底(拿不到远端大小 / 无 range 能力): 全量下载进缓存后播放。
        return .url(try await cachedMusicVideoURL(for: mvPath, source: source, connector: conn))
    }

    private func normalizedMusicVideoPath(for song: Song) -> String? {
        Self.normalizedMusicVideoPath(for: song)
    }

    private nonisolated static func normalizedMusicVideoPath(for song: Song) -> String? {
        guard let raw = song.mvPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.isEmpty == false else { return nil }
        if URL(string: raw)?.scheme != nil { return raw }
        if raw.hasPrefix("/") || raw.contains("/") { return raw }

        let dir = (song.filePath as NSString).deletingLastPathComponent
        guard dir.isEmpty == false, dir != "." else { return raw }
        return (dir as NSString).appendingPathComponent(raw)
    }

    private func videoCacheDirectory(
        for sourceID: String,
        namespace explicitNamespace: String? = nil
    ) -> URL {
        let dir = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(Self.videoCacheDirName)
            .appendingPathComponent(sourceID)
            .appendingPathComponent(
                explicitNamespace
                    ?? MusicSourceSecurityRevision.cacheNamespace(for: sourceID)
            )
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func videoCacheURL(
        sourceID: String,
        path: String,
        namespace: String? = nil
    ) -> URL {
        videoCacheDirectory(for: sourceID, namespace: namespace)
            .appendingPathComponent(Self.videoCacheFileName(sourceID: sourceID, path: path))
    }

    private nonisolated static func videoCacheFileName(sourceID: String, path: String) -> String {
        let digest = SHA256.hash(data: Data("\(sourceID):\(path)".utf8))
        let hash = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        let ext = (path as NSString).pathExtension.lowercased()
        return ext.isEmpty ? hash : "\(hash).\(ext)"
    }

    /// 取消所有不再需要的 MV 后台下载。切歌/停播时调用: 被取消的任务
    /// 保留 .partial 支持断点续传, 同时把并发压回最多一个活跃下载,
    /// 避免连续切歌积累多个全量下载抢带宽、击穿缓存限额。
    func cancelMusicVideoDownloads(keeping song: Song?) {
        var keepKey: String?
        if let song, let mvPath = normalizedMusicVideoPath(for: song) {
            keepKey = Self.musicVideoCacheKey(sourceID: song.sourceID, path: mvPath)
        }
        musicVideoCacheDownloads.cancelAll { $0 != keepKey }
    }

    private static func musicVideoCacheKey(sourceID: String, path: String) -> String {
        "\(sourceID):\(path)"
    }

    private func cachedMusicVideoURL(for path: String, source: MusicSource, connector: any MusicSourceConnector) async throws -> URL {
        try await ensureMusicVideoCacheDownload(for: path, source: source, connector: connector, expectedSize: nil).value
    }

    /// 启动(或复用)后台顺序缓存下载。写盘在全局执行器上进行, 只有
    /// task 字典的登记/清理留在 MainActor。
    @discardableResult
    private func ensureMusicVideoCacheDownload(
        for path: String,
        source: MusicSource,
        connector: any MusicSourceConnector,
        expectedSize: Int64?
    ) -> Task<URL, Error> {
        let cacheKey = Self.musicVideoCacheKey(sourceID: source.id, path: path)
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        let streamEpoch = CloudPlaybackSource.streamEpochTicket(sourceID: source.id)
        let target = videoCacheURL(
            sourceID: source.id,
            path: path,
            namespace: MusicSourceSecurityRevision.cacheNamespace(
                scopedFingerprint: expectedScope
            )
        )
        // 已取消的任务不能复用: 它的 `.value` 只会抛 CancellationError。
        if let run = musicVideoCacheDownloads.value(forKey: cacheKey),
           run.target == target,
           !run.task.isCancelled {
            return run.task
        }
        musicVideoCacheDownloads.remove(key: cacheKey)?.cancelRun()

        let runID = UUID()
        let task = Task { [self] in
            defer {
                self.finishMusicVideoCacheDownload(cacheKey: cacheKey, runID: runID)
            }
            return try await self.materializeCachedMusicVideoURL(
                for: path,
                source: source,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch,
                connector: connector,
                target: target,
                expectedSize: expectedSize
            )
        }
        musicVideoCacheDownloads.register(
            key: cacheKey,
            value: MusicVideoCacheRun(task: task, target: target),
            id: runID
        )
        return task
    }

    /// 只有当前登记仍是自己这一次 run 时才注销 —— 迟到的旧任务不能删掉
    /// 已经接手同一个 key 的替代下载。
    private func finishMusicVideoCacheDownload(cacheKey: String, runID: UUID) {
        musicVideoCacheDownloads.finish(key: cacheKey, runID: runID)
    }

    /// nonisolated —— 文件 IO(写盘/复制/校验)不占主线程; 需要 MainActor
    /// 状态(in-flight 保护名单)时单点 hop 回去取快照。
    private nonisolated func materializeCachedMusicVideoURL(
        for path: String,
        source: MusicSource,
        expectedScope: String,
        streamEpoch: UInt64,
        connector: any MusicSourceConnector,
        target: URL,
        expectedSize knownSize: Int64?
    ) async throws -> URL {
        try await ensureCurrentMusicVideoScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )
        let expectedSize: Int64?
        if let knownSize, knownSize > 0 {
            expectedSize = knownSize
        } else {
            expectedSize = try? await Self.musicVideoFileSize(path: path, connector: connector)
        }
        try await ensureCurrentMusicVideoScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )
        if FileManager.default.fileExists(atPath: target.path) {
            if let expectedSize, expectedSize > 0, byteSize(at: target) != expectedSize {
                plog("🗑 MV cache: stale/incomplete cached video source=\(source.id.prefix(8)) path=\((path as NSString).lastPathComponent) actual=\(byteSize(at: target) / 1024)KB expected=\(expectedSize / 1024)KB")
                Self.removeCacheFileFamily(at: target)
            } else {
                recordVideoCacheAccess(target)
                return target
            }
        }

        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        evictVideoCache(reserveBytes: expectedSize ?? 0, protectedPaths: await protectedVideoCachePaths(including: target))
        try await ensureCurrentMusicVideoScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )

        if source.supportsRangeStreaming {
            try await downloadMusicVideoByRanges(
                path: path,
                sourceID: source.id,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch,
                connector: connector,
                target: target,
                expectedSize: expectedSize
            )
        } else {
            let localURL = try await connector.localURL(for: path)
            try await ensureCurrentMusicVideoScope(
                sourceID: source.id,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch
            )
            let staged = URL(
                fileURLWithPath: target.path + ".scope-\(UUID().uuidString).partial"
            )
            defer { try? FileManager.default.removeItem(at: staged) }
            try FileManager.default.copyItem(at: localURL, to: staged)
            try await ensureCurrentMusicVideoScope(
                sourceID: source.id,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch
            )
            guard try CloudPlaybackSource.withCurrentStreamEpoch(
                sourceID: source.id,
                epoch: streamEpoch,
                {
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.moveItem(at: staged, to: target)
                    return ()
                }
            ) != nil else { throw CancellationError() }
        }

        try await ensureCurrentMusicVideoScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )
        recordVideoCacheAccess(target)
        evictVideoCache(reserveBytes: 0, protectedPaths: await protectedVideoCachePaths(including: target))
        return target
    }

    /// 缓存命中后的后台校验: 远端文件被同名替换(大小变化)时删掉本地
    /// 缓存, 本次播放不受影响(已打开的文件句柄仍可读), 下次播放重下。
    private nonisolated func scheduleVideoCacheRevalidation(
        path: String,
        connector: any MusicSourceConnector,
        target: URL
    ) {
        Task.detached(priority: .utility) { [self] in
            guard let expected = try? await Self.musicVideoFileSize(path: path, connector: connector),
                  expected > 0, byteSize(at: target) != expected else { return }
            plog("🗑 MV cache: remote size changed, invalidating \(target.lastPathComponent)")
            Self.removeCacheFileFamily(at: target)
        }
    }

    private func revalidateCachedVideoIfReachable(
        path: String,
        sourceID: String,
        target: URL
    ) {
        guard NetworkMonitor.shared.isReachable else { return }
        Task { @MainActor [weak self] in
            guard let self,
                  let sources = try? await self.sourcesProvider(),
                  let source = sources.first(where: { $0.id == sourceID }) else { return }
            let connector = self.connector(for: source)
            guard (try? await connector.connect()) != nil else { return }
            self.scheduleVideoCacheRevalidation(path: path, connector: connector, target: target)
        }
    }

    private nonisolated static func musicVideoFileSize(path: String, connector: any MusicSourceConnector) async throws -> Int64? {
        let nsPath = path as NSString
        let parent = nsPath.deletingLastPathComponent
        let fileName = nsPath.lastPathComponent
        let listPath = parent.isEmpty || parent == "." ? "/" : parent
        let siblings = try await connector.listFiles(at: listPath)
        return siblings.first {
            $0.isDirectory == false
                && ($0.path == path || $0.name.caseInsensitiveCompare(fileName) == .orderedSame)
                && $0.size > 0
        }?.size
    }

    private nonisolated func downloadMusicVideoByRanges(
        path: String,
        sourceID: String,
        expectedScope: String,
        streamEpoch: UInt64,
        connector: any MusicSourceConnector,
        target: URL,
        expectedSize: Int64?
    ) async throws {
        try await ensureCurrentMusicVideoScope(
            sourceID: sourceID,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )
        let partial = URL(fileURLWithPath: target.path + ".partial")
        var offset = byteSize(at: partial)
        if let expectedSize, expectedSize > 0 {
            if offset > expectedSize {
                try? FileManager.default.removeItem(at: partial)
                offset = 0
            } else if offset == expectedSize {
                guard try CloudPlaybackSource.withCurrentStreamEpoch(
                    sourceID: sourceID,
                    epoch: streamEpoch,
                    {
                        try? FileManager.default.removeItem(at: target)
                        try FileManager.default.moveItem(at: partial, to: target)
                        return ()
                    }
                ) != nil else { throw CancellationError() }
                return
            }
        }

        if !FileManager.default.fileExists(atPath: partial.path) {
            FileManager.default.createFile(atPath: partial.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: partial)
        try handle.seek(toOffset: UInt64(offset))

        do {
            while expectedSize.map({ offset < $0 }) ?? true {
                try Task.checkCancellation()
                let remaining = expectedSize.map { max(0, $0 - offset) } ?? Self.videoCacheChunkBytes
                let length = min(Self.videoCacheChunkBytes, remaining)
                guard length > 0 else { break }

                let data: Data
                do {
                    data = try await connector.fetchRange(path: path, offset: offset, length: length)
                } catch {
                    if expectedSize == nil, offset > 0, Self.isRangeEndError(error) {
                        break
                    }
                    throw error
                }
                try await ensureCurrentMusicVideoScope(
                    sourceID: sourceID,
                    expectedScope: expectedScope,
                    streamEpoch: streamEpoch
                )
                if data.isEmpty {
                    guard offset > 0 else {
                        throw SourceError.fileNotFound("Music video file is empty: \(path)")
                    }
                    break
                }

                guard try CloudPlaybackSource.withCurrentStreamEpoch(
                    sourceID: sourceID,
                    epoch: streamEpoch,
                    {
                        try handle.write(contentsOf: data)
                        return ()
                    }
                ) != nil else { throw CancellationError() }
                offset += Int64(data.count)
                if expectedSize == nil, Int64(data.count) < length {
                    break
                }
            }
            try handle.close()

            let finalSize = byteSize(at: partial)
            if let expectedSize, expectedSize > 0, finalSize < expectedSize {
                throw SourceError.connectionFailed("Music video download incomplete: \(finalSize)/\(expectedSize)")
            }
            try await ensureCurrentMusicVideoScope(
                sourceID: sourceID,
                expectedScope: expectedScope,
                streamEpoch: streamEpoch
            )
            guard try CloudPlaybackSource.withCurrentStreamEpoch(
                sourceID: sourceID,
                epoch: streamEpoch,
                {
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.moveItem(at: partial, to: target)
                    return ()
                }
            ) != nil else { throw CancellationError() }
        } catch {
            try? handle.close()
            throw error
        }
    }

    private nonisolated func ensureCurrentMusicVideoScope(
        sourceID: String,
        expectedScope: String,
        streamEpoch: UInt64
    ) async throws {
        try Task.checkCancellation()
        guard CloudPlaybackSource.isStreamEpochTicketCurrent(
                sourceID: sourceID,
                ticket: streamEpoch
              ), await sourceScopeIsCurrent(
            sourceID: sourceID,
            expectedScope: expectedScope
        ) else {
            throw CancellationError()
        }
    }

    private nonisolated static func isRangeEndError(_ error: Error) -> Bool {
        if case CloudDriveError.apiError(let code, _) = error {
            return code == 416
        }
        return false
    }

    private nonisolated func recordVideoCacheAccess(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    /// in-flight 下载的 target/.partial 不参与驱逐 —— MainActor 上取快照,
    /// 枚举删除的重活交给 nonisolated 的 evictVideoCache 在后台执行器做。
    private func protectedVideoCachePaths(including url: URL?) -> Set<String> {
        var paths: Set<String> = []
        func add(_ u: URL) {
            paths.insert(u.standardizedFileURL.path)
            paths.insert(URL(fileURLWithPath: u.path + ".partial").standardizedFileURL.path)
        }
        if let url { add(url) }
        for run in musicVideoCacheDownloads.values { add(run.target) }
        return paths
    }

    private nonisolated func evictVideoCache(reserveBytes: Int64, protectedPaths: Set<String>) {
        let basePath = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(Self.videoCacheDirName)
        guard let enumerator = FileManager.default.enumerator(
            at: basePath,
            includingPropertiesForKeys: [.contentModificationDateKey, .totalFileAllocatedSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var total: Int64 = 0
        var entries: [(url: URL, modified: Date)] = []
        while let url = enumerator.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .totalFileAllocatedSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            let size = Int64(values.totalFileAllocatedSize ?? 0)
            total += size
            if protectedPaths.contains(url.standardizedFileURL.path) == false {
                entries.append((url, values.contentModificationDate ?? .distantPast))
            }
        }

        var bytesToFree = total + reserveBytes - Self.videoCacheLimitBytes
        guard bytesToFree > 0 else { return }
        var removedPaths: Set<String> = []
        for entry in entries.sorted(by: { $0.modified < $1.modified }) {
            let candidates = entry.url.lastPathComponent.hasSuffix(".partial")
                ? [entry.url]
                : [entry.url, URL(fileURLWithPath: entry.url.path + ".partial")]
            for candidate in candidates {
                let path = candidate.standardizedFileURL.path
                guard protectedPaths.contains(path) == false, removedPaths.contains(path) == false else { continue }
                let size = fileSize(at: candidate) ?? byteSize(at: candidate)
                if (try? FileManager.default.removeItem(at: candidate)) != nil {
                    removedPaths.insert(path)
                    bytesToFree -= size
                }
            }
            if bytesToFree <= 0 { break }
        }
    }

    private func deleteMusicVideoCache(for song: Song) {
        guard let mvPath = normalizedMusicVideoPath(for: song),
              URL(string: mvPath)?.scheme == nil else { return }
        musicVideoCacheDownloads.cancel(
            key: Self.musicVideoCacheKey(sourceID: song.sourceID, path: mvPath)
        )
        Self.removeCacheFileFamily(at: videoCacheURL(sourceID: song.sourceID, path: mvPath))
    }

    private enum AudioCacheScopeReconciliationResult: Equatable {
        case validated
        case retry
        case finishedBlocked
    }

    private struct LegacyAudioCacheAdoptionState: Codable {
        var version = 1
        var pendingSourceIDs: Set<String>
    }

    private struct InitialAudioCacheScopeState {
        var signatures: [String: String]
        var credentialSignatures: [String: String]
        var legacyAdoptionSourceIDs: Set<String>
        var needsLegacyDiscovery: Bool
        /// 有记录文件在却读不出字节。开机后第一次解锁前被后台拉起就是这样
        /// (数据保护), 这时的空表不代表「从没记录过」。
        var awaitingRead = false
    }

    private nonisolated static var audioCacheScopeStateURL: URL {
        #if os(tvOS)
        let root = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let root = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        return root.appendingPathComponent(audioCacheScopeStateFileName)
    }

    private nonisolated static var legacyAudioCacheAdoptionStateURL: URL {
        audioCacheScopeStateURL
            .deletingLastPathComponent()
            .appendingPathComponent(legacyAudioCacheAdoptionStateFileName)
    }

    private nonisolated static var audioCacheCredentialScopeStateURL: URL {
        audioCacheScopeStateURL
            .deletingLastPathComponent()
            .appendingPathComponent(audioCacheCredentialScopeStateFileName)
    }

    private nonisolated static func loadInitialAudioCacheScopeState()
        -> InitialAudioCacheScopeState {
        let fileManager = FileManager.default
        var awaitingRead = false
        func readStateFile(_ url: URL) -> Data? {
            do {
                return try Data(contentsOf: url)
            } catch {
                if fileManager.fileExists(atPath: url.path) { awaitingRead = true }
                return nil
            }
        }
        let scopeStateExists = fileManager.fileExists(atPath: audioCacheScopeStateURL.path)
        let signatures: [String: String]
        if let data = readStateFile(audioCacheScopeStateURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            signatures = decoded
        } else {
            signatures = [:]
        }

        let credentialSignatures: [String: String]
        if let data = readStateFile(audioCacheCredentialScopeStateURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            credentialSignatures = decoded
        } else {
            credentialSignatures = [:]
        }

        let adoptionStateExists = fileManager.fileExists(
            atPath: legacyAudioCacheAdoptionStateURL.path
        )
        if let data = readStateFile(legacyAudioCacheAdoptionStateURL),
           let state = try? JSONDecoder().decode(
               LegacyAudioCacheAdoptionState.self,
               from: data
           ),
           state.version == 1 {
            return InitialAudioCacheScopeState(
                signatures: signatures,
                credentialSignatures: credentialSignatures,
                legacyAdoptionSourceIDs: state.pendingSourceIDs,
                needsLegacyDiscovery: false,
                awaitingRead: awaitingRead
            )
        }

        // Only the complete absence of both files identifies an installation
        // upgrading from a version that predates source-scoped cache state.
        // A corrupt state stays fail-closed and is quarantined; one that exists
        // but cannot be read yet is re-read before any source is reconciled.
        return InitialAudioCacheScopeState(
            signatures: signatures,
            credentialSignatures: credentialSignatures,
            legacyAdoptionSourceIDs: [],
            needsLegacyDiscovery: !scopeStateExists && !adoptionStateExists,
            awaitingRead: awaitingRead
        )
    }

    /// 启动时作用域记录读不出来, 内存里那份空表拿去比对, 每个源都会被当成换了
    /// 账号、整个缓存目录被隔离 —— 用户看到的就是缓存一下子全没了。能读了就
    /// 换成盘上的再比对; 还读不出来就等下一轮, 期间这个源的缓存只是暂不可读。
    private func reloadAudioCacheScopeStateIfAwaitingRead() -> Bool {
        guard audioCacheScopeStateAwaitingRead else { return true }
        let state = Self.loadInitialAudioCacheScopeState()
        guard !state.awaitingRead else { return false }
        recordedAudioCacheScopeSignatures = state.signatures
        recordedAudioCacheCredentialScopeSignatures = state.credentialSignatures
        legacyAudioCacheAdoptionSourceIDs = state.legacyAdoptionSourceIDs
        needsLegacyAudioCacheAdoptionDiscovery = state.needsLegacyDiscovery
        audioCacheScopeStateAwaitingRead = false
        plog("🛡️ Audio cache source-scope state readable again sources=\(state.signatures.count)")
        return true
    }

    /// Writes the route-insensitive record first. If only that write lands, the
    /// worst case is an unchanged full signature paired with a newer credential
    /// signature, which still fails closed on the next mismatch.
    @discardableResult
    private func persistAudioCacheScopeSignatures() -> Bool {
        guard let data = try? JSONEncoder().encode(recordedAudioCacheScopeSignatures),
              let credentialData = try? JSONEncoder()
                  .encode(recordedAudioCacheCredentialScopeSignatures) else {
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: Self.audioCacheScopeStateURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try credentialData.write(
                to: Self.audioCacheCredentialScopeStateURL,
                options: .atomic
            )
            try data.write(to: Self.audioCacheScopeStateURL, options: .atomic)
            return true
        } catch {
            plog("⚠️ Audio cache source-scope state could not be persisted: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    private func persistLegacyAudioCacheAdoptionState() -> Bool {
        let state = LegacyAudioCacheAdoptionState(
            pendingSourceIDs: legacyAudioCacheAdoptionSourceIDs
        )
        guard let data = try? JSONEncoder().encode(state) else { return false }
        do {
            try FileManager.default.createDirectory(
                at: Self.legacyAudioCacheAdoptionStateURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: Self.legacyAudioCacheAdoptionStateURL, options: .atomic)
            return true
        } catch {
            plog("⚠️ Legacy audio-cache adoption state could not be persisted: \(error.localizedDescription)")
            return false
        }
    }

    private nonisolated static func existingAudioCacheSourceIDs() -> Set<String> {
        let baseDirectory = FileManager.default
            .primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(audioCacheDirName, isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return Set(entries.compactMap { entry in
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  !entry.lastPathComponent.isEmpty else {
                return nil
            }
            return entry.lastPathComponent
        })
    }

    private func discoverLegacyAudioCacheAdoptionCandidatesIfNeeded(
        from sources: [MusicSource]
    ) {
        guard needsLegacyAudioCacheAdoptionDiscovery, !audioCacheScopeStateAwaitingRead else { return }
        legacyAudioCacheAdoptionSourceIDs = Set(
            sources.lazy.filter { !$0.isDeleted }.map(\.id)
        )
        legacyAudioCacheAdoptionSourceIDs.formUnion(Self.existingAudioCacheSourceIDs())
        // Persist the complete candidate set before reconciling any one source.
        // If the process stops mid-upgrade, the remaining sources can resume
        // adoption instead of becoming indistinguishable from a new source.
        needsLegacyAudioCacheAdoptionDiscovery = !persistLegacyAudioCacheAdoptionState()
    }

    private func finishLegacyAudioCacheAdoption(for sourceID: String) {
        guard legacyAudioCacheAdoptionSourceIDs.remove(sourceID) != nil else { return }
        if !persistLegacyAudioCacheAdoptionState() {
            legacyAudioCacheAdoptionSourceIDs.insert(sourceID)
        }
    }

    private nonisolated static func audioCacheScopeSignature(for source: MusicSource) -> String {
        MusicSourceSecurityRevision.scopedFingerprint(for: source)
    }

    private nonisolated static func audioCacheCredentialScopeSignature(
        for source: MusicSource
    ) -> String {
        MusicSourceSecurityRevision.credentialScopedFingerprint(for: source)
    }

    /// 一个已缓存的连接器实例是否还对得上当前这行源配置。
    ///
    /// 作用域指纹 (`audioCacheScopeSignature`) 只回答「字节命名空间有没有变」,
    /// 刻意不含那些不改命名空间、却在 `directConnector(for:)` 里被写进实例的
    /// 字段。这里的清单是照着 `directConnector` 与 `routedConnector` 逐个
    /// 分支读出来的: host / port / useSsl / basePath / shareName / exportPath /
    /// username / alternateTLSValidationHostname / authType / ftpEncryption / ftpDataConnectionMode /
    /// nfsVersion / s3Region / extraConfig / rememberDevice / deviceId /
    /// 群晖与飞牛的有效连接模式。多端点的候选线路来自 connectionConfiguration,
    /// 已经包含在作用域指纹里。宁可多重建一次, 也不能让用户改完加密方式后
    /// 还在用旧实例。
    private nonisolated static func connectorConstructionSignature(
        for source: MusicSource
    ) -> String {
        let components: [String] = [
            audioCacheScopeSignature(for: source),
            source.host?.lowercased() ?? "",
            source.port.map(String.init) ?? "",
            source.useSsl ? "tls" : "plain",
            source.basePath ?? "",
            source.shareName ?? "",
            source.exportPath ?? "",
            source.username ?? "",
            source.alternateTLSValidationHostname ?? "",
            source.authType.rawValue,
            source.ftpEncryption?.rawValue ?? "",
            source.ftpDataConnectionMode?.rawValue ?? "",
            source.nfsVersion?.rawValue ?? "",
            source.s3Region ?? "",
            source.extraConfig ?? "",
            source.excludedServerLibraryIDs.sorted().joined(separator: ","),
            source.rememberDevice ? "trusted" : "untrusted",
            source.deviceId ?? "",
            source.effectiveSynologyConnectionMode.rawValue,
            source.effectiveFnMusicConnectionMode.rawValue,
            // Google Drive 的访问方式是连接器的构造参数,换了要重建。
            source.googleDriveAccessMode?.rawValue ?? "",
        ]
        let digest = SHA256.hash(
            data: Data(components.joined(separator: "\u{1E}").utf8)
        )
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func audioCacheReadsAreAllowed(for sourceID: String) -> Bool {
        SourceAudioCacheScopePolicy.allowsRead(
            sourceID: sourceID,
            validatedSourceIDs: validatedAudioCacheSourceIDs,
            blockedSourceIDs: blockedAudioCacheSourceIDs
        )
    }

    private func scheduleInitialAudioCacheScopeValidation() {
        Task { @MainActor [weak self] in
            guard let self, let sources = try? await self.sourcesProvider() else { return }
            self.probeCloudBackedLocalSources(sources)
            self.discoverLegacyAudioCacheAdoptionCandidatesIfNeeded(from: sources)
            var namespacesToPrewarm: [String: String] = [:]
            for source in sources where !source.isDeleted {
                if MusicSourceSecurityRevision.hasPendingChange(for: source.id) {
                    self.requiredConnectorScopeFingerprints[source.id] =
                        Self.audioCacheScopeSignature(for: source)
                    self.connectorSourceModifiedAtByID[source.id] = source.modifiedAt
                    self.connectorScopeValidationPendingSourceIDs.insert(source.id)
                    self.validatedAudioCacheSourceIDs.remove(source.id)
                    self.blockedAudioCacheSourceIDs.insert(source.id)
                    continue
                }
                let fingerprint = Self.audioCacheScopeSignature(for: source)
                if !self.connectorScopeValidationPendingSourceIDs.contains(source.id) {
                    self.requiredConnectorScopeFingerprints[source.id] = fingerprint
                    self.connectorSourceModifiedAtByID[source.id] = source.modifiedAt
                }
                namespacesToPrewarm[source.id] = fingerprint
                self.scheduleAudioCacheScopeValidation(for: source.id)
            }
            self.prewarmCacheNamespaces(namespacesToPrewarm)
        }
    }

    /// 提前把 cache namespace 登记落盘, 不要留给 `connector(for:)`。
    /// `registerCacheNamespace` 在 namespace 变化时会走 persistDurably
    /// (F_FULLFSYNC + 目录 fsync), 而 `connector(for:)` 是同步的、会在
    /// SwiftUI body 求值时被调用 —— 那一次全量落盘就直接卡在渲染路径上。
    /// 这里先在后台执行器上写好, body 上的调用命中相等短路 (一次锁 + 查表)。
    /// 不改 `connector(for:)` 本身: 它保持同步 fail-closed, 没登记过的源
    /// 仍然当场登记, 语义不变。
    ///
    /// 落盘前必须回主 actor 复核一次: `registerCacheNamespace` 是
    /// last-writer-wins, 而这个循环每个源都要付一次 F_FULLSYNC, 很容易落在
    /// 一次凭据编辑 / iCloud 同步之后。那时 `connector(for:)` 已经登记了新
    /// 指纹的 namespace, 循环再写回启动时那份旧指纹, 所有不走
    /// `connector(for:)` 的消费方 (videoCacheURL / deleteConnectorTempCaches /
    /// reconcilePathKeyedCaches / connector init) 就会解析到上一套凭据的
    /// 目录, namespace 隔离直接失效。校验未过的源同样跳过 ——
    /// `connector(for:)` 本来也不会为它们登记。
    private func prewarmCacheNamespaces(_ fingerprintsBySourceID: [String: String]) {
        guard !fingerprintsBySourceID.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            for (sourceID, fingerprint) in fingerprintsBySourceID {
                guard let self else { return }
                let stillCurrent = await MainActor.run {
                    self.cacheNamespacePrewarmIsStillCurrent(
                        sourceID: sourceID,
                        fingerprint: fingerprint
                    )
                }
                guard stillCurrent else { continue }
                try? MusicSourceSecurityRevision.registerCacheNamespace(
                    sourceID: sourceID,
                    scopedFingerprint: fingerprint
                )
            }
        }
    }

    /// 预热登记是否还代表当前这套凭据作用域。
    private func cacheNamespacePrewarmIsStillCurrent(
        sourceID: String,
        fingerprint: String
    ) -> Bool {
        guard requiredConnectorScopeFingerprints[sourceID] == fingerprint,
              !credentialChangesInProgress.contains(sourceID),
              !connectorScopeValidationPendingSourceIDs.contains(sourceID),
              !MusicSourceSecurityRevision.hasPendingChange(for: sourceID) else {
            return false
        }
        return true
    }

    private func classifySourceConfigurationChanges(
        _ sourceIDs: Set<String>,
        currentScopeFingerprints: [String: String]?,
        currentCredentialScopeFingerprints: [String: String]? = nil
    ) {
        var securityScopeChanges = Set<String>()
        var routeOnlyChanges = Set<String>()
        for sourceID in sourceIDs {
            let previousFingerprint = requiredConnectorScopeFingerprints[sourceID]
                ?? connectorScopeFingerprints[sourceID]
                ?? sidecarConnectorScopeFingerprints[sourceID]
                ?? recordedAudioCacheScopeSignatures[sourceID]
            let currentFingerprint = currentScopeFingerprints?[sourceID]
            switch SourceConfigurationInvalidationPolicy.action(
                previousScopeFingerprint: previousFingerprint,
                currentScopeFingerprint: currentFingerprint,
                previousCredentialScopeFingerprint:
                    knownCredentialScopeFingerprint(for: sourceID),
                currentCredentialScopeFingerprint:
                    currentCredentialScopeFingerprints?[sourceID]
            ) {
            case .ignoreNonSecurityChange:
                plog("🛡️ Source row update kept active transport source=\(sourceID.prefix(8)) scope=unchanged")
            case .rebuildRoutesOnly:
                routeOnlyChanges.insert(sourceID)
            case .invalidateSecurityScope:
                securityScopeChanges.insert(sourceID)
            }
        }

        for sourceID in routeOnlyChanges {
            plog("🛡️ Source row update kept cached audio source=\(sourceID.prefix(8)) scope=route-only")
            knownCredentialScopeFingerprints[sourceID] =
                currentCredentialScopeFingerprints?[sourceID]
            invalidateConnectorCachesForSourceConfigurationChange([sourceID])
            // Deliberately no generation bump and no read gate: reconciliation
            // only has to re-record the new scope signature against bytes it is
            // about to confirm still belong to this account.
            scheduleAudioCacheScopeValidation(for: sourceID)
        }

        guard !securityScopeChanges.isEmpty else { return }
        audioCacheSourceConfigurationsDidChange(securityScopeChanges)
    }

    /// The last credential scope this process proved for a source: the live
    /// connector gate first, then the durable cache provenance recorded by
    /// reconciliation. `nil` means the previous scope cannot be proven, and a
    /// fingerprint mismatch then stays fail-closed.
    private func knownCredentialScopeFingerprint(for sourceID: String) -> String? {
        knownCredentialScopeFingerprints[sourceID]
            ?? recordedAudioCacheCredentialScopeSignatures[sourceID]
    }

    private func audioCacheSourceConfigurationsDidChange(
        _ sourceIDs: Set<String>,
        scheduleConnectorValidation: Bool = true
    ) {
        invalidateConnectorCachesForSourceConfigurationChange(
            sourceIDs,
            scheduleValidation: scheduleConnectorValidation
        )
        for sourceID in sourceIDs {
            NotificationCenter.default.post(
                name: .primuseSourceSecurityScopeWillChange,
                object: nil,
                userInfo: ["sourceID": sourceID]
            )
            let nextGeneration = (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) &+ 1
            audioCacheScopeGenerationBySourceID[sourceID] = nextGeneration
            validatedAudioCacheSourceIDs.remove(sourceID)
            blockedAudioCacheSourceIDs.insert(sourceID)
            cancelAudioCacheWorkForScopeChange(sourceID: sourceID)
            scheduleAudioCacheScopeValidation(
                for: sourceID,
                generation: nextGeneration
            )
        }
    }

    /// The notification callback runs synchronously on MainActor. Remove every
    /// reusable connector before yielding, then keep the source blocked until
    /// its authoritative post-edit fingerprint has been read from the source
    /// store. A stale caller holding the pre-edit `MusicSource` therefore cannot
    /// repopulate the cache during the notification-to-refresh window.
    private func invalidateConnectorCachesForSourceConfigurationChange(
        _ sourceIDs: Set<String>,
        scheduleValidation: Bool = true
    ) {
        playbackSourceConfigurationChanged(sourceIDs)
        for sourceID in sourceIDs {
            MetadataAssetStore.shared.revalidateArtwork(sourceID: sourceID)
            playbackSourceAvailability.invalidate(sourceID: sourceID)
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            let generation = (connectorScopeValidationGenerationBySourceID[sourceID] ?? 0) &+ 1
            connectorScopeValidationGenerationBySourceID[sourceID] = generation
            connectorScopeValidationPendingSourceIDs.insert(sourceID)
            activeConnectionRoutes[sourceID] = nil
            lastSuccessfulConnectionRoutes[sourceID] = nil
            connectionRouteOwners[sourceID] = nil
            connectorConstructionSignatures[sourceID] = nil
            sidecarConnectorConstructionSignatures[sourceID] = nil
            resolvedLegacyAudioCacheNames[sourceID] = nil
            forgetLegacyAudioCacheLookups(sourceID: sourceID)

            if let connector = connectors.removeValue(forKey: sourceID) {
                retireConnectorAsynchronously(connector)
            }
            connectorScopeFingerprints[sourceID] = nil
            if let unavailable = unavailableConnectors.removeValue(forKey: sourceID) {
                retireConnectorAsynchronously(unavailable.connector)
            }
            if let sidecar = sidecarConnectors.removeValue(forKey: sourceID) {
                retireSidecarConnector(sidecar)
            }
            sidecarConnectorScopeFingerprints[sourceID] = nil

            guard scheduleValidation else { continue }
            Task { [weak self] in
                guard let self else { return }
                // An edit completion normally queues `refreshConnector` in the
                // same MainActor turn. Let that security-revision bump win the
                // generation race before an older public fingerprint can open
                // the gate again.
                await Task.yield()
                await SourceConnectionRuntime.shared.invalidate(sourceID: sourceID)
                guard self.connectorScopeValidationGenerationBySourceID[sourceID] == generation,
                      !self.credentialChangesInProgress.contains(sourceID),
                      !MusicSourceSecurityRevision.hasPendingChange(for: sourceID),
                      let sources = try? await self.sourcesProvider(),
                      self.connectorScopeValidationGenerationBySourceID[sourceID] == generation,
                      let source = sources.first(where: { $0.id == sourceID && !$0.isDeleted }) else {
                    return
                }
                self.requiredConnectorScopeFingerprints[sourceID] = Self.audioCacheScopeSignature(
                    for: source
                )
                self.knownCredentialScopeFingerprints[sourceID] =
                    Self.audioCacheCredentialScopeSignature(for: source)
                self.connectorSourceModifiedAtByID[sourceID] = source.modifiedAt
                self.connectorScopeValidationPendingSourceIDs.remove(sourceID)
            }
        }
    }

    private func cancelAudioCacheWorkForScopeChange(sourceID: String) {
        let prefix = "\(sourceID)/"
        let offlineKeys = offlineDownloadTasks.keys.filter { $0.hasPrefix(prefix) }
        for taskKey in offlineKeys {
            offlineDownloadTasks[taskKey]?.task.cancel()
            offlineDownloadTasks[taskKey] = nil
        }
        let backgroundSongIDs = backgroundAudioCacheTasks.compactMap { songID, record in
            record.sourceID == sourceID ? songID : nil
        }
        for songID in backgroundSongIDs {
            backgroundAudioCacheTasks[songID]?.task.cancel()
            backgroundAudioCacheTasks[songID] = nil
        }
        musicVideoCacheDownloads.cancelAndRemoveAll { $0.hasPrefix("\(sourceID):") }
        cancelOfflineCompactions(forSourceIDs: [sourceID])
        releasePlaybackAudioCacheLeases(sourceID: sourceID)
    }

    private func scheduleAudioCacheScopeValidation(
        for sourceID: String,
        generation: Int? = nil
    ) {
        let expectedGeneration = generation
            ?? (audioCacheScopeGenerationBySourceID[sourceID] ?? 0)
        audioCacheScopeValidationTasks[sourceID]?.cancel()
        audioCacheScopeValidationTasks[sourceID] = Task { @MainActor [weak self] in
            guard let self else { return }
            // See the connector validation fence above. A synchronous source
            // notification blocks reads immediately; the one-turn yield lets a
            // credential-save refresh advance the durable security epoch before
            // this generation decides whether existing bytes are trustworthy.
            await Task.yield()
            while !Task.isCancelled,
                  (self.audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == expectedGeneration {
                let result = await self.runAudioCacheScopeReconciliation(
                    sourceID: sourceID,
                    generation: expectedGeneration
                )
                switch result {
                case .validated, .finishedBlocked:
                    self.finishAudioCacheScopeValidation(
                        sourceID: sourceID,
                        generation: expectedGeneration
                    )
                    return
                case .retry:
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    private func finishAudioCacheScopeValidation(sourceID: String, generation: Int) {
        guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else { return }
        audioCacheScopeValidationTasks[sourceID] = nil
    }

    func ensureAudioCacheScopeValidated(for sourceID: String) async -> Bool {
        if audioCacheReadsAreAllowed(for: sourceID) { return true }
        let generation = audioCacheScopeGenerationBySourceID[sourceID] ?? 0
        let result = await runAudioCacheScopeReconciliation(
            sourceID: sourceID,
            generation: generation
        )
        if result == .retry,
           audioCacheScopeValidationTasks[sourceID] == nil {
            scheduleAudioCacheScopeValidation(for: sourceID, generation: generation)
        }
        return result == .validated && audioCacheReadsAreAllowed(for: sourceID)
    }

    private func runAudioCacheScopeReconciliation(
        sourceID: String,
        generation: Int
    ) async -> AudioCacheScopeReconciliationResult {
        if let running = audioCacheScopeReconciliationsInProgress[sourceID] {
            let result = await running.task.value
            guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
                return .finishedBlocked
            }
            if running.generation == generation { return result }
            // 上一代校验已经结束,当前配置仍需单独核对。
            if audioCacheScopeReconciliationsInProgress[sourceID]?.generation == running.generation {
                audioCacheScopeReconciliationsInProgress[sourceID] = nil
            }
            return await runAudioCacheScopeReconciliation(sourceID: sourceID, generation: generation)
        }
        let task = Task { @MainActor in
            await self.reconcileAudioCacheScope(sourceID: sourceID, generation: generation)
        }
        audioCacheScopeReconciliationsInProgress[sourceID] = (generation, task)
        let result = await task.value
        if audioCacheScopeReconciliationsInProgress[sourceID]?.generation == generation {
            audioCacheScopeReconciliationsInProgress[sourceID] = nil
        }
        return result
    }

    private func reconcileAudioCacheScope(
        sourceID: String,
        generation: Int
    ) async -> AudioCacheScopeReconciliationResult {
        guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
            return .finishedBlocked
        }
        guard !MusicSourceSecurityRevision.hasPendingChange(for: sourceID) else {
            blockedAudioCacheSourceIDs.insert(sourceID)
            return .finishedBlocked
        }
        guard let sources = try? await sourcesProvider() else { return .retry }
        // 记录真读到了才能下「不符」的结论, 读不出来不等于换了账号。
        // (账号纪元读不出来时 hasPendingChange 已经按有待定变更挡住了。)
        guard reloadAudioCacheScopeStateIfAwaitingRead() else { return .retry }
        discoverLegacyAudioCacheAdoptionCandidatesIfNeeded(from: sources)
        guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
            return .finishedBlocked
        }
        guard let source = sources.first(where: { $0.id == sourceID && !$0.isDeleted }) else {
            validatedAudioCacheSourceIDs.remove(sourceID)
            blockedAudioCacheSourceIDs.insert(sourceID)
            // A temporarily incomplete source snapshot must never destroy an
            // offline library. Explicit source deletion has its own user-driven
            // purge path; automatic reconciliation only closes the read gate.
            return .finishedBlocked
        }

        let currentSignature = Self.audioCacheScopeSignature(for: source)
        let currentCredentialSignature = Self.audioCacheCredentialScopeSignature(for: source)
        knownCredentialScopeFingerprints[sourceID] = currentCredentialSignature
        switch SourceAudioCacheScopePolicy.reconciliation(
            recordedSignature: recordedAudioCacheScopeSignatures[sourceID],
            currentSignature: currentSignature,
            legacyAdoptionAllowed: legacyAudioCacheAdoptionSourceIDs.contains(sourceID),
            recordedCredentialSignature:
                recordedAudioCacheCredentialScopeSignatures[sourceID],
            currentCredentialSignature: currentCredentialSignature
        ) {
        case .allowExisting:
            // 完整作用域没变，就证明缓存仍属于记录时那份作用域。账号作用域的算法
            // 改过（服务端接口类源的路径前缀不再算内容根），记着的旧值在这里换成
            // 新算法的值；否则下次只改线路时会被当成换账号，整个源的缓存被隔离。
            if recordedAudioCacheCredentialScopeSignatures[sourceID] != currentCredentialSignature {
                let previousCredentialSignature =
                    recordedAudioCacheCredentialScopeSignatures[sourceID]
                recordedAudioCacheCredentialScopeSignatures[sourceID] = currentCredentialSignature
                if !persistAudioCacheScopeSignatures() {
                    recordedAudioCacheCredentialScopeSignatures[sourceID] =
                        previousCredentialSignature
                }
            }
            finishLegacyAudioCacheAdoption(for: sourceID)
            guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
                return .finishedBlocked
            }
            validatedAudioCacheSourceIDs.insert(sourceID)
            blockedAudioCacheSourceIDs.remove(sourceID)
            AudioCacheManager.shared.endSourcePurge(
                prefix: "\(sourceID)/",
                generation: generation
            )
            guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
                return .finishedBlocked
            }
            return .validated
        case .adoptRouteChange:
            guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
                return .finishedBlocked
            }
            let previousSignature = recordedAudioCacheScopeSignatures[sourceID]
            let previousCredentialSignature =
                recordedAudioCacheCredentialScopeSignatures[sourceID]
            recordedAudioCacheScopeSignatures[sourceID] = currentSignature
            recordedAudioCacheCredentialScopeSignatures[sourceID] = currentCredentialSignature
            guard persistAudioCacheScopeSignatures() else {
                recordedAudioCacheScopeSignatures[sourceID] = previousSignature
                recordedAudioCacheCredentialScopeSignatures[sourceID] =
                    previousCredentialSignature
                return .retry
            }
            finishLegacyAudioCacheAdoption(for: sourceID)
            validatedAudioCacheSourceIDs.insert(sourceID)
            blockedAudioCacheSourceIDs.remove(sourceID)
            AudioCacheManager.shared.endSourcePurge(
                prefix: "\(sourceID)/",
                generation: generation
            )
            plog("🛡️ Kept audio cache across a route-only source change source=\(sourceID.prefix(8))")
            guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
                return .finishedBlocked
            }
            return .validated
        case .adoptLegacy:
            guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
                return .finishedBlocked
            }
            let previousSignature = recordedAudioCacheScopeSignatures[sourceID]
            let previousCredentialSignature =
                recordedAudioCacheCredentialScopeSignatures[sourceID]
            recordedAudioCacheScopeSignatures[sourceID] = currentSignature
            recordedAudioCacheCredentialScopeSignatures[sourceID] = currentCredentialSignature
            guard persistAudioCacheScopeSignatures() else {
                recordedAudioCacheScopeSignatures[sourceID] = previousSignature
                recordedAudioCacheCredentialScopeSignatures[sourceID] =
                    previousCredentialSignature
                return .retry
            }
            finishLegacyAudioCacheAdoption(for: sourceID)
            validatedAudioCacheSourceIDs.insert(sourceID)
            blockedAudioCacheSourceIDs.remove(sourceID)
            AudioCacheManager.shared.endSourcePurge(
                prefix: "\(sourceID)/",
                generation: generation
            )
            plog("🛡️ Adopted legacy audio cache without deleting source=\(sourceID.prefix(8))")
            return .validated
        case .quarantineExisting:
            blockedAudioCacheSourceIDs.insert(sourceID)
            cancelAudioCacheWorkForScopeChange(sourceID: sourceID)
            let quarantined = await quarantineAudioCacheDirectoryIfUnleased(
                sourceID: sourceID,
                generation: generation,
                recordedSignature: recordedAudioCacheScopeSignatures[sourceID],
                currentSignature: currentSignature
            )
            guard quarantined else { return .retry }
            guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
                return .finishedBlocked
            }
            await purgeNonAudioSourceCaches(sourceID: sourceID)
            guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
                return .finishedBlocked
            }
            let previousSignature = recordedAudioCacheScopeSignatures[sourceID]
            let previousCredentialSignature =
                recordedAudioCacheCredentialScopeSignatures[sourceID]
            recordedAudioCacheScopeSignatures[sourceID] = currentSignature
            recordedAudioCacheCredentialScopeSignatures[sourceID] = currentCredentialSignature
            guard persistAudioCacheScopeSignatures() else {
                recordedAudioCacheScopeSignatures[sourceID] = previousSignature
                recordedAudioCacheCredentialScopeSignatures[sourceID] =
                    previousCredentialSignature
                return .retry
            }
            finishLegacyAudioCacheAdoption(for: sourceID)
            validatedAudioCacheSourceIDs.insert(sourceID)
            blockedAudioCacheSourceIDs.remove(sourceID)
            AudioCacheManager.shared.endSourcePurge(
                prefix: "\(sourceID)/",
                generation: generation
            )
            guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
                return .finishedBlocked
            }
            return .validated
        }
    }

    private func purgeNonAudioSourceCaches(sourceID: String) async {
        let paths = Array(Self.perSourceCacheDirs(sourceID: sourceID).dropFirst())
        await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            for path in paths {
                try? fileManager.removeItem(at: path)
            }
        }.value
    }

    private func quarantineAudioCacheDirectoryIfUnleased(
        sourceID: String,
        generation: Int,
        recordedSignature: String?,
        currentSignature: String
    ) async -> Bool {
        // 目录可读时先按源查出这个源的歌曲 id:放在清理开始之前,下面「代际仍是这一代」
        // 的检查到改快照之间不多出挂起点。目录不可读时照旧在最后读整库数组。
        let catalogSongIDs = await catalogSongIDsForOfflineSnapshotPurge(sourceID: sourceID)
        let prefix = "\(sourceID)/"
        guard await AudioCacheManager.shared.beginSourcePurge(
            prefix: prefix,
            generation: generation
        ) else {
            return false
        }
        guard await AudioCacheManager.shared.quarantineSourceCacheDirectoryIfReady(
            prefix: prefix,
            generation: generation,
            recordedSignature: recordedSignature,
            replacementSignature: currentSignature
        ) else {
            return false
        }
        guard (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) == generation else {
            return false
        }
        preservingAutomaticRefreshPaths = preservingAutomaticRefreshPaths.filter {
            !$0.hasPrefix(prefix)
        }
        contentChangeProtectionPendingPaths = contentChangeProtectionPendingPaths.filter {
            !$0.hasPrefix(prefix)
        }
        contentChangeInvalidationGenerationByPath = contentChangeInvalidationGenerationByPath.filter {
            !$0.key.hasPrefix(prefix)
        }
        blockedUntrustedAudioCachePaths = blockedUntrustedAudioCachePaths.filter {
            !$0.hasPrefix(prefix)
        }
        automaticPlaylistPinnedSongsByID = automaticPlaylistPinnedSongsByID.filter {
            $0.value.sourceID != sourceID
        }
        if let catalogSongIDs {
            for songID in catalogSongIDs {
                removeOfflineAudioSnapshot(for: songID)
            }
        } else {
            for song in songsProvider() where song.sourceID == sourceID {
                removeOfflineAudioSnapshot(for: song.id)
            }
        }
        return true
    }

    /// 这个源的全部歌曲 id(含停用源,库内顺序),从目录按源查。目录不可读或读失败时 nil。
    private func catalogSongIDsForOfflineSnapshotPurge(sourceID: String) async -> [String]? {
        guard let reader = catalogReaderProvider() else { return nil }
        do {
            return try await reader.reduceSongIdentities(.source(sourceID), into: [String]()) { ids, song in
                ids.append(song.id)
                return true
            }
        } catch {
            plog("📚 catalog source song ids failed, using memory: \(error)")
            return nil
        }
    }

    /// 显式标明是目录：不带 `isDirectory` 的 `appendingPathComponent` 遇到文件 URL 会先
    /// lstat 一次看要不要补斜杠，歌单每一行出现时都在主线程上查好几次盘（10-13 真机采样）。
    private nonisolated static func audioCacheDirectoryURL(for sourceID: String) -> URL {
        audioCacheRootURL.appendingPathComponent(sourceID, isDirectory: true)
    }

    private func audioCacheDirectory(for sourceID: String) -> URL {
        let dir = Self.audioCacheDirectoryURL(for: sourceID)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Pure URL construction for read-only probes and cache-sync manifests.
    /// Unlike `cacheURL(for:)`, this does not create directories, stat files,
    /// or run legacy migration on the main actor.
    func audioCacheTargetURL(for song: Song) -> URL {
        Self.audioCacheTargetURL(for: song)
    }

    /// 同一个路径, 不碰主线程上的状态; 后台成批算的时候用。
    nonisolated static func audioCacheTargetURL(for song: Song) -> URL {
        audioCacheDirectoryURL(for: song.sourceID)
            .appendingPathComponent(cacheFileName(for: song), isDirectory: false)
    }

    /// 缓存文件名使用 filePath 的稳定哈希，并补音频格式扩展名。OneDrive 等的 filePath
    /// 是无扩展名的 item id,缓存文件没扩展名时命中后 file:// 播放会因 pathExtension 为空
    /// 被判 "Unsupported format" 而秒退(表现为"播放后瞬间消失")。
    private func cacheFileName(for song: Song) -> String {
        Self.cacheFileName(for: song)
    }

    private nonisolated static func cacheFileName(for song: Song) -> String {
        CacheFileNamePolicy.make(
            path: song.filePath,
            preferredExtension: song.isDiscImageTrack ? "iso" : song.fileFormat.rawValue
        )
    }

    func audioCacheRelativePath(for song: Song) -> String {
        "\(song.sourceID)/\(cacheFileName(for: song))"
    }

    private func legacyAudioCacheFileName(for song: Song) -> String {
        let sanitized = CacheFileNamePolicy.legacySanitized(path: song.filePath)
        let ext = song.fileFormat.rawValue.lowercased()
        if ext.isEmpty || sanitized.lowercased().hasSuffix(".\(ext)") { return sanitized }
        return "\(sanitized).\(ext)"
    }

    /// 同一个源里还有几首歌会落到这个旧文件名上。第二个命中就足以判定
    /// 歧义, 不需要走完整个曲库 —— 这个函数在缓存路径解析的热路径上。
    private func legacyAudioCacheMatchCount(
        legacyName: String,
        sourceID: String,
        stoppingAfter limit: Int
    ) -> Int {
        var matches = 0
        for candidate in songsProvider() where candidate.sourceID == sourceID {
            guard legacyAudioCacheFileName(for: candidate) == legacyName else { continue }
            matches += 1
            if matches >= limit { break }
        }
        return matches
    }

    /// 拒绝也要记住: 大小对不上的旧文件不会自己变好, 再扫一遍全库只是
    /// 白花主线程时间。作用域变化 / 歌曲位置变化时这份记录会被清掉。
    private func rememberResolvedLegacyAudioCacheName(_ legacyName: String, sourceID: String) {
        resolvedLegacyAudioCacheNames[sourceID, default: []].insert(legacyName)
    }

    private func migrateLegacyAudioCacheIfUnambiguous(for song: Song, destination: URL) {
        guard !FileManager.default.fileExists(atPath: destination.path) else { return }
        let legacyName = legacyAudioCacheFileName(for: song)
        guard resolvedLegacyAudioCacheNames[song.sourceID]?.contains(legacyName) != true else { return }
        let legacyURL = audioCacheDirectory(for: song.sourceID).appendingPathComponent(legacyName)
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return }
        // 「这个旧文件名只对得上这一首」要数整座曲库。曲库没装好(或歌曲模型不在内存里)时数出来是 0,
        // 会被当成来源不明而拒掉、并且这一次运行里不再比对 —— 明明缓存着的歌就成了没缓存。数不了就先不动它,
        // 也不记,等数得了再来。
        guard librarySongsAreLoaded() else { return }

        let attributes = try? FileManager.default.attributesOfItem(atPath: legacyURL.path)
        let byteCount = (attributes?[.size] as? NSNumber)?.int64Value
            ?? attributes?[.size] as? Int64
        switch LegacyAudioCacheMigrationPolicy.decision(
            destinationExists: false,
            legacyExists: true,
            matchCount: legacyAudioCacheMatchCount(
                legacyName: legacyName,
                sourceID: song.sourceID,
                stoppingAfter: 2
            ),
            legacyByteCount: byteCount,
            expectedSize: song.fileSize,
            alreadyResolved: false
        ) {
        case .skip:
            return
        case .rejectAndRemember:
            // 来源无法确认的字节留在磁盘上, 只是不再重复比对。
            rememberResolvedLegacyAudioCacheName(legacyName, sourceID: song.sourceID)
        case .move:
            do {
                try FileManager.default.moveItem(at: legacyURL, to: destination)
                rememberResolvedLegacyAudioCacheName(legacyName, sourceID: song.sourceID)
                let oldPath = "\(song.sourceID)/\(legacyName)"
                let newPath = audioCacheRelativePath(for: song)
                Task { await AudioCacheManager.shared.migrateEntry(from: oldPath, to: newPath, byteCount: byteCount) }
            } catch {
                rememberResolvedLegacyAudioCacheName(legacyName, sourceID: song.sourceID)
                plog("⚠️ Legacy audio cache migration failed for '\(song.title)': \(error.localizedDescription)")
            }
        }
    }

    private func forgetLegacyAudioCacheLookups(sourceID: String) {
        legacyAudioCachePresenceBySourceID[sourceID] = nil
        adoptableLegacyAudioCacheBySourceID[sourceID] = nil
    }

    /// Listed once per source: nothing writes the old names any more, so a
    /// directory without one stays that way, and almost every library has
    /// none.
    private func mayHoldLegacyAudioCache(sourceID: String) -> Bool {
        if let known = legacyAudioCachePresenceBySourceID[sourceID] { return known }
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: audioCacheDirectory(for: sourceID).path
        )) ?? []
        let present = names.contains { LegacyAudioCacheMigrationPolicy.mayBeLegacyFileName($0) }
        legacyAudioCachePresenceBySourceID[sourceID] = present
        return present
    }

    /// Read-only twin of `migrateLegacyAudioCacheIfUnambiguous`: would
    /// `cachedURL` adopt an old-name file for this song? Traversal must not
    /// move files, but it must not call a song unplayable that playback would
    /// find on disk either.
    private func hasAdoptableLegacyAudioCache(for song: Song) -> Bool {
        guard mayHoldLegacyAudioCache(sourceID: song.sourceID) else { return false }
        let legacyName = legacyAudioCacheFileName(for: song)
        guard resolvedLegacyAudioCacheNames[song.sourceID]?.contains(legacyName) != true else {
            return false
        }
        if let known = adoptableLegacyAudioCacheBySourceID[song.sourceID]?[song.id] {
            return known
        }
        let legacyURL = audioCacheDirectory(for: song.sourceID).appendingPathComponent(legacyName)
        var adoptable = false
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            // 同 `migrateLegacyAudioCacheIfUnambiguous`:曲库数不了的时候答不了,这一次按「没有」答,不把它记成结论。
            guard librarySongsAreLoaded() else { return false }
            let attributes = try? FileManager.default.attributesOfItem(atPath: legacyURL.path)
            let byteCount = (attributes?[.size] as? NSNumber)?.int64Value
            adoptable = LegacyAudioCacheMigrationPolicy.decision(
                destinationExists: false,
                legacyExists: true,
                matchCount: legacyAudioCacheMatchCount(
                    legacyName: legacyName,
                    sourceID: song.sourceID,
                    stoppingAfter: 2
                ),
                legacyByteCount: byteCount,
                expectedSize: song.fileSize,
                alreadyResolved: false
            ) == .move
        }
        adoptableLegacyAudioCacheBySourceID[song.sourceID, default: [:]][song.id] = adoptable
        return adoptable
    }

    func cachedURL(for song: Song) -> URL? {
        let sanitized = cacheFileName(for: song)
        let relativePath = "\(song.sourceID)/\(sanitized)"
        guard audioCacheReadsAreAllowed(for: song.sourceID),
              !blockedUntrustedAudioCachePaths.contains(relativePath) else { return nil }
        let preservesExistingArtifact = preservingAutomaticRefreshPaths.contains(relativePath)
            || contentChangeProtectionPendingPaths.contains(relativePath)
            || (activePlaybackAudioCachePaths[relativePath] ?? 0) > 0
        let downloads = AudioCacheManager.shared.downloadStore
        if let downloaded = downloads.fileURL(for: relativePath, kind: .original) {
            guard Self.isUsableCacheFile(at: downloaded, expectedSize: preservesExistingArtifact ? 0 : song.fileSize) else {
                return nil
            }
            Task { await AudioCacheManager.shared.recordAccess(path: relativePath) }
            return downloaded
        }
        guard !downloads.manages(relativePath) else { return nil }
        let fileURL = audioCacheDirectory(for: song.sourceID).appendingPathComponent(sanitized)
        migrateLegacyAudioCacheIfUnambiguous(for: song, destination: fileURL)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        // 完整性校验: 云盘断流 / 用户中途切歌时会留下 partial 文件
        // (比如 1MB 但实际应该 9MB)。命中后 SFBDecoder 只能解码前面那段,
        // 引擎播完触发 gapless boundary → 队列死循环。这里把不完整的
        // 缓存当作未命中, 删掉强制重下。 song.fileSize<=0 表示元数据没拿到,
        // 跳过校验避免误删。
        if !preservesExistingArtifact,
           song.fileSize > 0,
           let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let actual = attrs[.size] as? Int64 {
            // 5% tolerance: 部分 sidecar / tag 改写后大小会差几 KB
            let minAcceptable = Int64(Double(song.fileSize) * 0.95)
            if actual < minAcceptable {
                plog("🗑 cachedURL: 缓存不完整 '\(song.title)' actual=\(actual / 1024)KB expected=\(song.fileSize / 1024)KB — 删除并强制重下")
                try? FileManager.default.removeItem(at: fileURL)
                Task {
                    await AudioCacheManager.shared.refreshPathFamily(path: relativePath)
                }
                return nil
            }
        }
        Task { await AudioCacheManager.shared.recordAccess(path: relativePath) }
        return fileURL
    }

    /// 能直接拿来播放的本地副本: 先找 `cachedURL(for:)` 的原文件, 没有时再找
    /// 按离线缓存音质转出来的精简副本。读标签、读内嵌歌词、拖动时整曲物化这些
    /// 要原文件字节的地方继续用 `cachedURL(for:)`。
    func cachedPlaybackURL(for song: Song) -> URL? {
        if song.isDiscImageTrack {
            guard audioCacheReadsAreAllowed(for: song.sourceID),
                  let scope = recordedAudioCacheScopeSignatures[song.sourceID] else { return nil }
            return ISOAudioTrackCache.cachedURL(song: song, scope: scope)
        }
        if let original = cachedURL(for: song) { return original }
        return cachedCompactURL(for: song)
    }

    private func cachedCompactURL(for song: Song) -> URL? {
        let relativePath = audioCacheRelativePath(for: song)
        guard audioCacheReadsAreAllowed(for: song.sourceID),
              !blockedUntrustedAudioCachePaths.contains(relativePath) else { return nil }
        let preservesExistingArtifact = preservingAutomaticRefreshPaths.contains(relativePath)
            || contentChangeProtectionPendingPaths.contains(relativePath)
            || (activePlaybackAudioCachePaths[relativePath] ?? 0) > 0
        let downloads = AudioCacheManager.shared.downloadStore
        if let downloaded = downloads.fileURL(for: relativePath, kind: .compact) {
            return OfflineCompactArtifact.isUsable(at: downloaded, expectedOriginalByteCount: song.fileSize,
                                                    preservesExisting: preservesExistingArtifact) ? downloaded : nil
        }
        guard !downloads.manages(relativePath) else { return nil }
        let compactURL = OfflineCompactArtifact.url(
            forCanonical: audioCacheDirectory(for: song.sourceID)
                .appendingPathComponent(cacheFileName(for: song))
        )
        guard FileManager.default.fileExists(atPath: compactURL.path) else { return nil }
        guard OfflineCompactArtifact.isUsable(
            at: compactURL,
            expectedOriginalByteCount: song.fileSize,
            preservesExisting: preservesExistingArtifact
        ) else {
            // 与原文件不完整时同样处理: 服务器上的文件已经换了, 这份副本不会再变对。
            plog("🗑 cachedPlaybackURL: 精简副本与当前文件对不上 '\(song.title)' — 删除并强制重下")
            try? FileManager.default.removeItem(at: compactURL)
            Task {
                await AudioCacheManager.shared.refreshPathFamily(path: relativePath)
            }
            return nil
        }
        Task { await AudioCacheManager.shared.recordAccess(path: relativePath) }
        return compactURL
    }

    /// Queue traversal must not migrate files, publish cache state or record an
    /// access on every candidate. Resolution still acquires and validates the
    /// selected file's normal security-scoped playback lease.
    func hasUsableCachedAudioForPlayback(_ song: Song) -> Bool {
        let relativePath = audioCacheRelativePath(for: song)
        guard audioCacheReadsAreAllowed(for: song.sourceID),
              !blockedUntrustedAudioCachePaths.contains(relativePath) else { return false }
        let preservesExistingArtifact = preservingAutomaticRefreshPaths.contains(relativePath)
            || contentChangeProtectionPendingPaths.contains(relativePath)
            || (activePlaybackAudioCachePaths[relativePath] ?? 0) > 0
        let downloads = AudioCacheManager.shared.downloadStore
        if downloads.manages(relativePath) {
            if let original = downloads.fileURL(for: relativePath, kind: .original),
               Self.isUsableCacheFile(at: original, expectedSize: preservesExistingArtifact ? 0 : song.fileSize) {
                return true
            }
            guard let compact = downloads.fileURL(for: relativePath, kind: .compact) else { return false }
            return OfflineCompactArtifact.isUsable(at: compact, expectedOriginalByteCount: song.fileSize,
                                                   preservesExisting: preservesExistingArtifact)
        }
        if Self.usableCacheArtifactURL(
            at: cacheURL(for: song),
            expectedSize: song.fileSize,
            preservesExisting: preservesExistingArtifact
        ) != nil { return true }
        // Playback adopts a file cached under the old naming the moment it
        // resolves the song. Answer the same way here, without moving it.
        return hasAdoptableLegacyAudioCache(for: song)
    }

    /// A sparse range cache is excellent for linear playback, but some
    /// decoders cannot seek through a custom InputSource. Materialize one
    /// complete cache file on explicit user seek so the decoder can use true
    /// random access without decoding and discarding minutes of PCM at 100% CPU.
    func materializeCachedURLForSeeking(for song: Song) async -> URL? {
        if song.isDiscImageTrack { return try? await resolveURL(for: song) }
        if let cached = cachedURL(for: song) { return cached }

        let target = cacheURL(for: song)
        let partialPath = target.path + ".partial"
        let streamEpoch = CloudPlaybackSource.streamEpochTicket(
            sourceID: song.sourceID
        )
        guard await CloudPlaybackSource.retireSessionForMaterialization(
            sourceID: song.sourceID,
            streamEpoch: streamEpoch,
            partialPath: partialPath
        ), CloudPlaybackSource.isStreamEpochTicketCurrent(
            sourceID: song.sourceID,
            ticket: streamEpoch
        ) else { return nil }

        guard song.isPlayable, song.sourceID != AppleMusicLibraryIdentity.sourceID,
              await waitForReachableNetwork(), !Task.isCancelled else { return nil }
        let result = await downloadOfflineBatchSong(song, pinIntent: nil, compactsAfterPin: false)
        guard !Task.isCancelled, result.snapshot.isAvailableLocally else { return nil }
        return cachedURL(for: song)
    }

    func cacheURL(for song: Song) -> URL {
        observeOfflineAudioSong(song)
        let url = audioCacheDirectory(for: song.sourceID).appendingPathComponent(cacheFileName(for: song))
        if audioCacheReadsAreAllowed(for: song.sourceID) {
            migrateLegacyAudioCacheIfUnambiguous(for: song, destination: url)
        }
        return url
    }

    #if os(iOS) || os(macOS)
    /// Reserves the canonical cache path and enough disk/cache-budget capacity
    /// before a peer starts sending bytes. The current library row is looked
    /// up again here so a stale discovery plan cannot install into a source
    /// that was edited or removed in the meantime.
    func beginAudioCacheSyncImport(
        for requestedSong: Song,
        expectedByteCount: Int64
    ) async throws -> AudioCacheSyncImportReservation {
        guard expectedByteCount > 0,
              let currentSong = songsProvider().first(where: {
                  $0.id == requestedSong.id
                      && $0.sourceID == requestedSong.sourceID
              }),
              currentSong.filePath == requestedSong.filePath,
              currentSong.fileFormat == requestedSong.fileFormat else {
            throw AudioCacheSyncImportError.invalidRequest
        }
        if currentSong.fileSize > 0 {
            do {
                try OfflineTransferSizePolicy.validate(
                    actualSize: expectedByteCount,
                    expectedSize: currentSong.fileSize
                )
            } catch {
                throw AudioCacheSyncImportError.invalidRequest
            }
        }
        guard await ensureAudioCacheScopeValidated(for: currentSong.sourceID),
              audioCacheReadsAreAllowed(for: currentSong.sourceID) else {
            throw AudioCacheSyncImportError.sourceUnavailable
        }
        if cachedPlaybackURL(for: currentSong) != nil {
            throw AudioCacheSyncImportError.alreadyCached
        }

        let relativePath = audioCacheRelativePath(for: currentSong)
        guard let lease = await AudioCacheManager.shared.acquirePathFamilyLease(
            path: relativePath,
            reserveBytes: 0
        ) else {
            throw AudioCacheSyncImportError.artifactBusy
        }

        do {
            let maximumByteCount = try await prepareOfflineTransferCapacity(
                expectedSize: expectedByteCount,
                lease: lease,
                respectsConfiguredCacheLimit: false
            )
            guard audioCacheReadsAreAllowed(for: currentSong.sourceID) else {
                throw AudioCacheSyncImportError.sourceUnavailable
            }

            let targetURL = audioCacheTargetURL(for: currentSong)
            let incomingDirectory = targetURL.deletingLastPathComponent()
            try await Task.detached(priority: .utility) {
                try FileManager.default.createDirectory(
                    at: incomingDirectory,
                    withIntermediateDirectories: true
                )
            }.value
            let stagingURL = incomingDirectory
                .appendingPathComponent("\(UUID().uuidString).cache-sync")
                .appendingPathExtension("partial")
            setOfflineAudioSnapshot(
                OfflineAudioCacheSnapshot(
                    state: .downloading,
                    progress: 0,
                    byteCount: nil,
                    errorMessage: nil
                ),
                for: currentSong.id
            )
            return AudioCacheSyncImportReservation(
                id: UUID(),
                songID: currentSong.id,
                sourceID: currentSong.sourceID,
                filePath: currentSong.filePath,
                cacheFileName: cacheFileName(for: currentSong),
                relativePath: relativePath,
                stagingURL: stagingURL,
                targetURL: targetURL,
                expectedByteCount: expectedByteCount,
                maximumByteCount: maximumByteCount,
                lease: lease
            )
        } catch {
            await AudioCacheManager.shared.releasePathFamilyLease(lease)
            throw error
        }
    }

    /// Verifies the exact peer-advertised length and installs the staging file
    /// through the same atomic path used by ordinary offline downloads.
    func finishAudioCacheSyncImport(
        _ reservation: AudioCacheSyncImportReservation
    ) async throws {
        do {
            guard let currentSong = songsProvider().first(where: {
                $0.id == reservation.songID
                    && $0.sourceID == reservation.sourceID
            }),
                  currentSong.filePath == reservation.filePath,
                  cacheFileName(for: currentSong) == reservation.cacheFileName,
                  audioCacheReadsAreAllowed(for: reservation.sourceID) else {
                throw AudioCacheSyncImportError.songChanged
            }

            let targetAlreadyUsable = await Task.detached(priority: .utility) {
                Self.isUsableCacheFile(
                    at: reservation.targetURL,
                    expectedSize: currentSong.fileSize
                )
            }.value
            if targetAlreadyUsable {
                try? await Task.detached(priority: .utility) {
                    try FileManager.default.removeItem(at: reservation.stagingURL)
                }.value
            } else {
                try await Task.detached(priority: .utility) {
                    let attributes = try FileManager.default.attributesOfItem(
                        atPath: reservation.stagingURL.path
                    )
                    let actual = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                    guard actual == reservation.expectedByteCount else {
                        throw AudioCacheSyncImportError.incomplete
                    }
                    try Self.validateCompleteCacheFile(
                        at: reservation.stagingURL,
                        expectedSize: reservation.expectedByteCount,
                        maximumBytes: reservation.maximumByteCount
                    )
                    try Self.installCacheFile(
                        from: reservation.stagingURL,
                        to: reservation.targetURL,
                        move: true
                    )
                }.value
            }

            guard await AudioCacheManager.shared.markDownloaded(
                path: reservation.relativePath,
                byteCount: reservation.expectedByteCount,
                pinned: true
            ) else { throw CocoaError(.fileWriteUnknown) }
            setOfflineAudioSnapshot(
                OfflineAudioCacheSnapshot(
                    state: .pinned,
                    progress: nil,
                    byteCount: reservation.expectedByteCount,
                    errorMessage: nil
                ),
                for: reservation.songID
            )
            await AudioCacheManager.shared.releasePathFamilyLease(reservation.lease)
        } catch {
            await AudioCacheManager.shared.releasePathFamilyLease(reservation.lease)
            throw error
        }
    }

    func cancelAudioCacheSyncImport(
        _ reservation: AudioCacheSyncImportReservation
    ) async {
        try? await Task.detached(priority: .utility) {
            try FileManager.default.removeItem(at: reservation.stagingURL)
        }.value
        await AudioCacheManager.shared.releasePathFamilyLease(reservation.lease)
        if let currentSong = songsProvider().first(where: {
            $0.id == reservation.songID && $0.sourceID == reservation.sourceID
        }) {
            await refreshOfflineAudioSnapshot(for: currentSong)
        } else {
            setOfflineAudioSnapshot(.notCached, for: reservation.songID)
        }
    }
    #endif

    /// Read-only cache lookup for artwork and other scrolling-adjacent work.
    /// Legacy migration remains on explicit playback/cache paths; a recycled
    /// list row must never create directories or synchronously touch disk on
    /// the main actor.
    func cachedURLForBackgroundRead(for song: Song) async -> URL? {
        guard await ensureAudioCacheScopeValidated(for: song.sourceID) else { return nil }
        let relativePath = audioCacheRelativePath(for: song)
        guard AutomaticOfflineCachedReadPolicy.allows(
            path: relativePath,
            blockedPaths: blockedUntrustedAudioCachePaths
        ) else { return nil }
        let downloads = AudioCacheManager.shared.downloadStore
        let downloaded = downloads.fileURL(for: relativePath, kind: .original)
        if downloaded == nil, downloads.manages(relativePath) { return nil }
        let target = downloaded ?? audioCacheTargetURL(for: song)
        let preservesExistingArtifact = preservingAutomaticRefreshPaths.contains(relativePath)
            || contentChangeProtectionPendingPaths.contains(relativePath)
        let expectedSize = preservesExistingArtifact ? 0 : song.fileSize
        let isUsable = await Task.detached(priority: .utility) {
            Self.isUsableCacheFile(at: target, expectedSize: expectedSize)
        }.value
        guard isUsable,
              audioCacheReadsAreAllowed(for: song.sourceID),
              AutomaticOfflineCachedReadPolicy.allows(
                path: relativePath,
                blockedPaths: blockedUntrustedAudioCachePaths
              ) else { return nil }
        Task {
            await AudioCacheManager.shared.recordAccess(path: relativePath)
        }
        return target
    }

    /// 只在打开文件不产生任何传输时返回它的本地 URL。本地源的音频文件本来
    /// 就躺在磁盘上, 读它的标签跟读缓存副本一样便宜; 远程源一律返回 nil ——
    /// 界面滚动绝不能顺手触发整文件下载。
    ///
    /// 和 `cachedURLForBackgroundRead` 的区别: 那个只认音频缓存目录里的下载
    /// 副本, 而本地源从不产生副本, 所以在那里永远是 nil。
    func directLocalFileURL(for song: Song) async -> URL? {
        guard let sources = try? await sourcesProvider(),
              let source = sources.first(where: {
                  $0.id == song.sourceID && $0.isEnabled && !$0.isDeleted
              }),
              source.type == .local else {
            return nil
        }
        let connector = connector(for: source)
        // 本地源的 connect 只校验根目录/书签是否还在, 廉价且幂等。跳过它会在
        // 书签权限已失效时返回一个读不了的 URL。
        guard (try? await connector.connect()) != nil else { return nil }
        return try? await connector.localURL(for: song.filePath)
    }

    func embeddedTrackInventory(for song: Song, refreshing: Bool = false) async -> EmbeddedMediaTrackInventory? {
        if !refreshing, let tracks = song.embeddedMediaTracks { return tracks }
        guard !Task.isCancelled, !song.isStreamDescriptor, EmbeddedMediaTrackInventory.supports(song) else { return nil }
        let ext = song.fileFormat.rawValue
        if let file = await directLocalFileURL(for: song),
           !(await UbiquitousPlaybackFile.needsDownload(file)) {
            return await EmbeddedMediaTrackInventory.inspect(at: file, fileExtension: ext)
        }
        if !refreshing, let file = await cachedURLForBackgroundRead(for: song) {
            return await EmbeddedMediaTrackInventory.inspect(at: file, fileExtension: ext)
        }
        do {
            let reader = try await metadataRangeReader(for: song)
            var size = song.fileSize
            if size <= 0, case let .connector(connector, path) = reader.target,
               let sizer = connector as? any RemoteFileSizeProvidingConnector {
                size = try await sizer.remoteFileSize(forPath: path) ?? 0
            }
            let fetch: @Sendable (Int64, Int64) async throws -> Data = { offset, count in
                try await SpeculativeRangeRead.withBoundedResponses(requestedLength: count) {
                    try await reader.fetch(offset: offset, length: count, intent: .bulkBounded)
                }
            }
            return try await EmbeddedMediaTrackInventory.inspect(fileSize: size, fileExtension: ext, fetch: fetch)
        } catch { return nil }
    }

    func offlineAudioSnapshot(for song: Song) -> OfflineAudioCacheSnapshot {
        observeOfflineAudioSong(song)
        guard audioCacheReadsAreAllowed(for: song.sourceID) else { return .notCached }
        if let snapshot = offlineAudioSnapshots[song.id] {
            return snapshot
        }
        let url = cacheURL(for: song)
        let relativePath = audioCacheRelativePath(for: song)
        let preservesExistingArtifact = preservingAutomaticRefreshPaths.contains(relativePath)
            || contentChangeProtectionPendingPaths.contains(relativePath)
        let snapshot: OfflineAudioCacheSnapshot
        let downloads = AudioCacheManager.shared.downloadStore
        let downloadedBytes = downloads.byteCount(for: relativePath)
        if downloadedBytes > 0 {
            snapshot = OfflineAudioCacheSnapshot(state: .pinned, progress: nil,
                                                 byteCount: downloadedBytes, errorMessage: nil)
        } else if !downloads.manages(relativePath), let artifact = Self.usableCacheArtifactURL(
            at: url,
            expectedSize: song.fileSize,
            preservesExisting: preservesExistingArtifact
        ) {
            snapshot = OfflineAudioCacheSnapshot(
                state: .cached,
                progress: nil,
                byteCount: fileSize(at: artifact),
                errorMessage: nil
            )
        } else {
            snapshot = .notCached
        }
        // Source-level cache estimates may inspect thousands of songs once.
        // Persist positive and negative results so progress redraws never
        // repeat those synchronous file-system stats.
        setOfflineAudioSnapshot(snapshot, for: song.id)
        return snapshot
    }

    /// Returns a stable observation node scoped to one song. Reading this
    /// entry from SongRowView does not make that row depend on the complete
    /// SourceManager cache dictionary.
    func offlineAudioSnapshotEntry(for song: Song) -> OfflineAudioSnapshotEntry {
        observeOfflineAudioSong(song)
        noteOfflineAudioEntryUse(song.id)
        guard audioCacheReadsAreAllowed(for: song.sourceID) else {
            if let entry = offlineAudioSnapshotEntries[song.id] {
                entry.update(.notCached)
                return entry
            }
            let entry = OfflineAudioSnapshotEntry(snapshot: .notCached)
            offlineAudioSnapshotEntries[song.id] = entry
            return entry
        }
        if let entry = offlineAudioSnapshotEntries[song.id] {
            return entry
        }
        let entry = OfflineAudioSnapshotEntry(
            snapshot: offlineAudioSnapshots[song.id] ?? .notCached
        )
        offlineAudioSnapshotEntries[song.id] = entry
        return entry
    }

    private func noteOfflineAudioEntryUse(_ songID: String) {
        offlineAudioEntryClock &+= 1
        offlineAudioEntryAccess[songID] = offlineAudioEntryClock
        guard offlineAudioSnapshotEntries.count > Self.offlineAudioEntryCapacity else { return }
        let keep = Self.offlineAudioEntryCapacity / 2
        let recent = offlineAudioEntryAccess.sorted { $0.value > $1.value }.prefix(keep).map(\.key)
        let retained = Set(recent).union(offlineDownloadingSongIDs)
        offlineAudioSnapshotEntries = offlineAudioSnapshotEntries.filter { retained.contains($0.key) }
        offlineAudioEntryAccess = offlineAudioEntryAccess.filter { retained.contains($0.key) }
    }

    func setOfflineAudioSnapshot(
        _ snapshot: OfflineAudioCacheSnapshot,
        for songID: String
    ) {
        offlineAudioSnapshotVersions[songID, default: 0] &+= 1
        let previousSnapshot = offlineAudioSnapshots[songID]
        guard previousSnapshot != snapshot else { return }
        offlineAudioSnapshots[songID] = snapshot
        offlineAudioSnapshotEntries[songID]?.update(snapshot)
        if (previousSnapshot?.isDownloaded ?? false) != snapshot.isDownloaded {
            offlineAudioSnapshotRevision &+= 1
        }
        noteOfflineCatalogState(songID: songID, snapshot: snapshot)
        let wasDownloading = offlineDownloadingSongIDs.contains(songID)
        if snapshot.isDownloading != wasDownloading {
            if snapshot.isDownloading {
                offlineDownloadingSongIDs.insert(songID)
            } else {
                offlineDownloadingSongIDs.remove(songID)
            }
        }
    }

    private func removeOfflineAudioSnapshot(for songID: String) {
        stopObservingOfflineAudioSong(songID)
        offlineAudioSnapshotVersions[songID, default: 0] &+= 1
        let wasDownloaded = offlineAudioSnapshots[songID]?.isDownloaded == true
        offlineAudioSnapshots.removeValue(forKey: songID)
        offlineAudioSnapshotEntries[songID]?.update(.notCached)
        offlineAudioSnapshotEntries.removeValue(forKey: songID)
        offlineDownloadingSongIDs.remove(songID)
        if wasDownloaded {
            offlineAudioSnapshotRevision &+= 1
        }
        noteOfflineCatalogState(songID: songID, snapshot: .notCached)
    }

    /// Removing a complete source can invalidate thousands of downloaded rows.
    /// Publish the aggregate revision once instead of once per song; retained
    /// row observers still receive their individual terminal snapshot.
    private func removeOfflineAudioSnapshots(forSongIDs songIDs: Set<String>) {
        guard !songIDs.isEmpty else { return }
        var trackedIDs = Set(offlineAudioSnapshotVersions.keys)
        trackedIDs.formUnion(offlineAudioSnapshots.keys)
        trackedIDs.formUnion(offlineAudioSnapshotEntries.keys)
        trackedIDs.formUnion(offlineAudioObservedSongs.keys)
        trackedIDs.formUnion(offlineDownloadingSongIDs)
        var removedDownloadedSong = false
        for songID in trackedIDs.intersection(songIDs) {
            stopObservingOfflineAudioSong(songID)
            offlineAudioSnapshotVersions[songID, default: 0] &+= 1
            removedDownloadedSong = removedDownloadedSong
                || offlineAudioSnapshots[songID]?.isDownloaded == true
            offlineAudioSnapshots.removeValue(forKey: songID)
            offlineAudioSnapshotEntries[songID]?.update(.notCached)
            offlineAudioSnapshotEntries.removeValue(forKey: songID)
            offlineDownloadingSongIDs.remove(songID)
        }
        for songID in songIDs where offlineCatalogDownloadedPaths[songID] != nil {
            noteOfflineCatalogState(songID: songID, snapshot: .notCached)
        }
        if removedDownloadedSong {
            offlineAudioSnapshotRevision &+= 1
        }
    }

    /// Populate a row's first snapshot lazily. Negative results are cached as
    /// well, preventing repeated disk stats when the same row is recycled.
    func ensureOfflineAudioSnapshot(for song: Song) async {
        await ensureOfflineAudioSnapshot(for: song, cacheFileName: cacheFileName(for: song))
    }

    /// 文件名要按路径算一遍, 整页预热时在后台成批算好再传进来。
    private func ensureOfflineAudioSnapshot(for song: Song, cacheFileName fileName: String) async {
        let relativePath = "\(song.sourceID)/\(fileName)"
        observeOfflineAudioSong(song, relativePath: relativePath)
        guard await ensureAudioCacheScopeValidated(for: song.sourceID) else {
            setOfflineAudioSnapshot(.notCached, for: song.id)
            return
        }
        guard offlineAudioSnapshots[song.id] == nil else { return }
        let url = Self.audioCacheDirectoryURL(for: song.sourceID)
            .appendingPathComponent(fileName, isDirectory: false)
        let info = await Task.detached(priority: .utility) {
            Self.offlineFileInfo(at: url, expectedSize: song.fileSize)
        }.value
        let snapshot = await AudioCacheManager.shared.snapshot(
            path: relativePath,
            fileExists: info.exists,
            byteCount: info.byteCount
        )
        // A download may have started while the disk probe was in flight.
        guard audioCacheReadsAreAllowed(for: song.sourceID),
              offlineAudioSnapshots[song.id] == nil else { return }
        setOfflineAudioSnapshot(snapshot, for: song.id)
    }

    private func observeOfflineAudioSong(_ song: Song, relativePath: String? = nil) {
        if let existing = offlineAudioObservedSongs[song.id],
           existing.song.sourceID == song.sourceID,
           existing.song.filePath == song.filePath,
           existing.song.fileFormat == song.fileFormat {
            offlineAudioObservedSongs[song.id] = (song, existing.path)
            return
        }
        stopObservingOfflineAudioSong(song.id)
        let path = relativePath ?? audioCacheRelativePath(for: song)
        offlineAudioObservedSongs[song.id] = (song, path)
        offlineAudioSongIDsByPath[path, default: []].insert(song.id)
    }

    private func stopObservingOfflineAudioSong(_ songID: String) {
        guard let previous = offlineAudioObservedSongs.removeValue(forKey: songID) else { return }
        offlineAudioSongIDsByPath[previous.path]?.remove(songID)
        if offlineAudioSongIDsByPath[previous.path]?.isEmpty == true {
            offlineAudioSongIDsByPath.removeValue(forKey: previous.path)
        }
    }

    private func enqueueOfflineAudioCacheRefresh(paths: [String]) {
        pendingOfflineAudioCachePaths.formUnion(paths)
        guard offlineAudioCacheRefreshTask == nil else { return }
        offlineAudioCacheRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Serialize probes so a removal that arrives during a completion
            // refresh is read afterwards rather than losing its invalidation.
            while !pendingOfflineAudioCachePaths.isEmpty {
                let changedPaths = pendingOfflineAudioCachePaths
                pendingOfflineAudioCachePaths.removeAll(keepingCapacity: true)
                let songIDs = changedPaths.reduce(into: Set<String>()) { ids, path in
                    ids.formUnion(offlineAudioSongIDsByPath[path] ?? [])
                }
                for songID in songIDs {
                    guard let observed = offlineAudioObservedSongs[songID],
                          changedPaths.contains(observed.path),
                          let snapshot = offlineAudioSnapshots[songID],
                          !snapshot.isDownloading else { continue }
                    await refreshOfflineAudioSnapshot(for: observed.song)
                }
            }
            offlineAudioCacheRefreshTask = nil
        }
    }

    func refreshOfflineAudioSnapshot(for song: Song) async {
        observeOfflineAudioSong(song)
        let version = offlineAudioSnapshotVersions[song.id, default: 0]
        let scopeValidated = await ensureAudioCacheScopeValidated(for: song.sourceID)
        guard offlineAudioSnapshotVersions[song.id, default: 0] == version else { return }
        guard scopeValidated else {
            setOfflineAudioSnapshot(.notCached, for: song.id)
            return
        }
        let url = cacheURL(for: song)
        let relativePath = audioCacheRelativePath(for: song)
        // 保留中的旧版本按新版本大小校验必然不够；和播放、后台读取一样只看文件在不在。
        let preservesExistingArtifact = preservingAutomaticRefreshPaths.contains(relativePath)
            || contentChangeProtectionPendingPaths.contains(relativePath)
        let expectedSize = song.fileSize
        let info = await Task.detached(priority: .utility) {
            Self.offlineFileInfo(
                at: url,
                expectedSize: expectedSize,
                preservesExisting: preservesExistingArtifact
            )
        }.value
        guard offlineAudioSnapshotVersions[song.id, default: 0] == version else { return }
        guard audioCacheReadsAreAllowed(for: song.sourceID) else {
            setOfflineAudioSnapshot(.notCached, for: song.id)
            return
        }
        let snapshot = await AudioCacheManager.shared.snapshot(
            path: audioCacheRelativePath(for: song),
            fileExists: info.exists,
            byteCount: info.byteCount
        )
        // A newer download, removal or source invalidation owns the row now.
        guard audioCacheReadsAreAllowed(for: song.sourceID),
              offlineAudioSnapshotVersions[song.id, default: 0] == version else { return }
        setOfflineAudioSnapshot(snapshot, for: song.id)
    }

    private nonisolated static func offlineFileInfo(
        at url: URL,
        expectedSize: Int64,
        preservesExisting: Bool = false
    ) -> (exists: Bool, byteCount: Int64?) {
        guard let artifact = usableCacheArtifactURL(
            at: url,
            expectedSize: expectedSize,
            preservesExisting: preservesExisting
        ) else {
            return (false, nil)
        }
        let size = (try? artifact.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
            .totalFileAllocatedSize
            .map(Int64.init)
        return (true, size)
    }

    /// Warms the in-memory snapshot table without performing one synchronous
    /// file-system stat per song on the main actor. The source screen uses this
    /// before presenting its confirmation so the tap receives immediate visual
    /// feedback even for libraries containing thousands of tracks.
    func prepareOfflineAudioSnapshots(for songs: [Song]) async {
        let pending = songs.filter { offlineAudioSnapshots[$0.id] == nil }
        guard !pending.isEmpty else { return }
        // 歌曲页第一次算「已下载」(或扫描进来一大批新歌)时是几万首。逐首探测时每首都要
        // 在主线程上来回好几趟(登记、校验、建路径、写状态), 加起来就是十万次主线程片段。
        // 改成成批: 范围按源校验一次, 路径与文件检查在后台整批做, 每批结果一次写回。
        var readableSourceIDs: Set<String> = []
        for sourceID in Set(pending.map(\.sourceID)) where await ensureAudioCacheScopeValidated(for: sourceID) {
            readableSourceIDs.insert(sourceID)
        }
        let readable = readableSourceIDs
        for chunkStart in stride(from: 0, to: pending.count, by: Self.offlineSnapshotProbeBatchSize) {
            guard !Task.isCancelled else { return }
            let chunk = Array(pending[chunkStart..<min(chunkStart + Self.offlineSnapshotProbeBatchSize, pending.count)])
            let probes = await Task.detached(priority: .utility) {
                chunk.map { song -> OfflineSnapshotProbe in
                    let fileName = Self.cacheFileName(for: song)
                    let relativePath = "\(song.sourceID)/\(fileName)"
                    guard readable.contains(song.sourceID) else {
                        return OfflineSnapshotProbe(relativePath: relativePath, isReadable: false, exists: false, byteCount: nil)
                    }
                    let url = Self.audioCacheDirectoryURL(for: song.sourceID)
                        .appendingPathComponent(fileName, isDirectory: false)
                    let info = Self.offlineFileInfo(at: url, expectedSize: song.fileSize)
                    return OfflineSnapshotProbe(
                        relativePath: relativePath,
                        isReadable: true,
                        exists: info.exists,
                        byteCount: info.byteCount
                    )
                }
            }.value
            let snapshots = await AudioCacheManager.shared.snapshots(
                for: probes.map { ($0.relativePath, $0.exists, $0.byteCount) }
            )
            for (song, (probe, snapshot)) in zip(chunk, zip(probes, snapshots)) {
                observeOfflineAudioSong(song, relativePath: probe.relativePath)
                guard probe.isReadable else {
                    setOfflineAudioSnapshot(.notCached, for: song.id)
                    continue
                }
                // 探测期间开始的下载、或别处先探完的, 以它们为准。
                guard audioCacheReadsAreAllowed(for: song.sourceID),
                      offlineAudioSnapshots[song.id] == nil else { continue }
                setOfflineAudioSnapshot(snapshot, for: song.id)
            }
        }
    }

    /// `offlineSourceCacheEstimate(for:)` 的结果。
    struct OfflineSourceCacheEstimate: Sendable, Equatable {
        var totalCount: Int
        var remainingCount = 0
        var alreadyCachedCount = 0
        /// 上次下载失败、这次还要下的(也算在 `remainingCount` 里)。
        var failedCount = 0
        var knownBytes: Int64 = 0
        var unknownCount = 0
    }

    private struct OfflineSnapshotProbe: Sendable {
        let relativePath: String
        let isReadable: Bool
        let exists: Bool
        let byteCount: Int64?
    }

    /// Resolves the filter membership after the bounded background probe has
    /// populated missing states. Only explicitly retained downloads belong in
    /// this filter; incidental playback cache has a separate lifetime.
    func downloadedSongIDs(in songs: [Song]) async -> Set<String> {
        // 本次启动已与目录的离线表对过账:按表回答(已知状态的以状态为准),不再逐首探测、
        // 也不为整库每首留一份状态。
        if offlineCatalogMirrorReady {
            let snapshots = offlineAudioSnapshots
            let downloaded = offlineCatalogDownloadedPaths
            return await Task.detached(priority: .userInitiated) {
                var matched = Set<String>()
                for song in songs {
                    if let snapshot = snapshots[song.id] {
                        if snapshot.isDownloaded { matched.insert(song.id) }
                    } else if downloaded[song.id] != nil {
                        matched.insert(song.id)
                    }
                }
                return matched
            }.value
        }
        return await songIDs(in: songs) { $0.isDownloaded }
    }

    /// 本机有完整音频的歌: 下载的和播放留下的缓存都算。缓存同步按这个出清单,
    /// 只认下载会把听过的歌全漏掉。
    func locallyAvailableSongIDs(in songs: [Song]) async -> Set<String> {
        await songIDs(in: songs) { $0.isAvailableLocally }
    }

    /// 离线模式下可以直接播放的歌曲 ID：
    /// 1) 本机文件夹 / 系统媒体库源里的歌曲始终本地可用；
    /// 2) 远程音乐源中已显式离线下载（`.pinned`）或已完整播放缓存（`.cached`）的歌曲。
    func offlinePlayableSongIDs(in songs: [Song], localSourceIDs: Set<String>) async -> Set<String> {
        var matched = Set<String>()
        var remoteSongs: [Song] = []
        for song in songs where song.isPlayable {
            if localSourceIDs.contains(song.sourceID) {
                matched.insert(song.id)
            } else {
                remoteSongs.append(song)
            }
        }
        guard !remoteSongs.isEmpty else { return matched }
        let remoteMatched = await locallyAvailableSongIDs(in: remoteSongs)
        matched.formUnion(remoteMatched)
        return matched
    }

    /// 这些歌里有没有离线模式下能直接放的(规则同 `offlinePlayableSongIDs`)。只探测远程源里的那些,
    /// 一首本机源的歌就够了;以传进来的歌为界(一张歌单、一张智能歌单命中的歌)。
    func containsOfflinePlayableSong(in songs: [Song], localSourceIDs: Set<String>) async -> Bool {
        var remoteSongs: [Song] = []
        for song in songs where song.isPlayable {
            if localSourceIDs.contains(song.sourceID) { return true }
            remoteSongs.append(song)
        }
        guard !remoteSongs.isEmpty else { return false }
        return await !locallyAvailableSongIDs(in: remoteSongs).isEmpty
    }

    /// 含有离线模式下能直接放的歌的专辑 id(规则同 `offlinePlayableSongIDs`,按歌的 `albumID` 归到专辑)。
    /// 在曲库目录上按库内顺序成批取可见歌曲,每批探测一次离线状态,不取整库数组;结果以专辑数为界。
    /// 目录还读不了(首次迁移)时为 nil。
    func offlinePlayableAlbumIDs(in library: MusicLibrary, localSourceIDs: Set<String>) async -> Set<String>? {
        guard let reader = PlaybackCatalogAccess.reader(for: library) else { return nil }
        do {
            let rowids = try await reader.rowList(kinds: Set(LibraryCatalogContentKind.allCases), visibility: .visible).rowids
            var albumIDs = Set<String>()
            var start = 0
            while start < rowids.count {
                guard !Task.isCancelled else { return nil }
                let end = min(rowids.count, start + Self.offlineSnapshotProbeBatchSize)
                var remoteSongs: [Song] = []
                for case let song? in try await reader.songs(rowids: Array(rowids[start..<end])) where song.isPlayable {
                    guard let albumID = song.albumID, !albumID.isEmpty, !albumIDs.contains(albumID) else { continue }
                    if localSourceIDs.contains(song.sourceID) {
                        albumIDs.insert(albumID)
                    } else {
                        remoteSongs.append(song)
                    }
                }
                if !remoteSongs.isEmpty {
                    let available = await locallyAvailableSongIDs(in: remoteSongs)
                    for song in remoteSongs where available.contains(song.id) {
                        if let albumID = song.albumID { albumIDs.insert(albumID) }
                    }
                }
                start = end
            }
            return albumIDs
        } catch {
            plog("📴 Offline album filter catalog read failed: \(error)")
            return nil
        }
    }

    // MARK: - 主动离线模式（全局 + 单源）

    var isGlobalOfflineMode: Bool {
        offlineModeState.isGlobalOffline
    }

    var manualOfflineSourceIDs: Set<String> {
        offlineModeState.offlineSourceIDs
    }

    var hasActiveManualOfflineMode: Bool {
        offlineModeState.hasActiveRestriction(validRemoteSourceIDs: remoteOfflineEligibleSourceIDs)
    }

    var activeManualOfflineSourceCount: Int {
        if offlineModeState.isGlobalOffline {
            return remoteOfflineEligibleSourceIDs.count
        }
        return offlineModeState.activeManualOfflineCount(validRemoteSourceIDs: remoteOfflineEligibleSourceIDs)
    }

    func supportsManualOfflineMode(for source: MusicSource) -> Bool {
        OfflineModeState.supportsOfflineMode(for: source.type)
    }

    func isSourceManuallyOffline(_ source: MusicSource) -> Bool {
        offlineModeState.isSourceOffline(source.id, type: source.type)
    }

    func isSourceManuallyOffline(_ sourceID: String) -> Bool {
        guard !nonOfflineEligibleSourceIDs.contains(sourceID) else { return false }
        return offlineModeState.isRemoteSourceOffline(sourceID)
    }

    func isSourceOfflineOrUnreachable(_ sourceID: String) -> Bool {
        isSourceManuallyOffline(sourceID) || unreachablePlaybackSourceIDs.contains(sourceID)
    }

    static func localDeviceSourceIDs(in sources: [MusicSource]) -> Set<String> {
        Set(sources.compactMap { source in
            guard !source.isDeleted,
                  source.type == .local || source.type == .appleMusicLibrary else { return nil }
            return source.id
        })
    }

    func setGlobalOfflineMode(_ enabled: Bool) {
        guard offlineModeState.isGlobalOffline != enabled else { return }
        var next = offlineModeState
        next.isGlobalOffline = enabled
        applyOfflineModeState(next, reason: "global=\(enabled)")
    }

    func clearAllManualOfflineModes() {
        guard offlineModeState.isGlobalOffline || !offlineModeState.offlineSourceIDs.isEmpty else { return }
        applyOfflineModeState(.inactive, reason: "clear-all")
    }

    func setSourceManuallyOffline(_ enabled: Bool, sourceID: String) {
        guard !nonOfflineEligibleSourceIDs.contains(sourceID) else { return }
        let currentlyMarked = offlineModeState.offlineSourceIDs.contains(sourceID)
        guard currentlyMarked != enabled else { return }
        var next = offlineModeState
        next.setSourceOffline(enabled, sourceID: sourceID)
        applyOfflineModeState(next, reason: "source=\(sourceID.prefix(8))=\(enabled)")
    }

    func syncOfflineModeSources(_ sources: [MusicSource]) {
        var nonEligible: Set<String> = [AppleMusicLibraryService.systemSourceID]
        var remoteEligible = Set<String>()
        for source in sources where !source.isDeleted {
            if OfflineModeState.supportsOfflineMode(for: source.type) {
                remoteEligible.insert(source.id)
            } else {
                nonEligible.insert(source.id)
            }
        }
        if nonOfflineEligibleSourceIDs != nonEligible {
            nonOfflineEligibleSourceIDs = nonEligible
        }
        if remoteOfflineEligibleSourceIDs != remoteEligible {
            remoteOfflineEligibleSourceIDs = remoteEligible
        }
        let pruned = offlineModeState.pruned(keeping: remoteEligible)
        if pruned != offlineModeState {
            offlineModeState = pruned
            persistOfflineModeState()
        }
        syncAudioCacheEvictionForOfflineMode()
        probeCloudBackedLocalSources(sources)
    }

    private func applyOfflineModeState(_ next: OfflineModeState, reason: String) {
        offlineModeState = next
        persistOfflineModeState()
        syncAudioCacheEvictionForOfflineMode()
        if next.isGlobalOffline || !next.offlineSourceIDs.isEmpty {
            cancelBackgroundAudioCaching(keeping: [])
        }
        plog("✈️ Offline mode updated (\(reason)) global=\(next.isGlobalOffline) perSource=\(next.offlineSourceIDs.count)")
        onPlaybackSourceAvailabilityChange?()
    }

    private func persistOfflineModeState() {
        if let data = offlineModeState.encoded() {
            UserDefaults.standard.set(data, forKey: OfflineModeState.storageKey)
        }
    }

    private func syncAudioCacheEvictionForOfflineMode() {
        let shouldSuspend = offlineModeState.isGlobalOffline || !offlineModeState.offlineSourceIDs.isEmpty
        Task {
            await AudioCacheManager.shared.setAutomaticEvictionSuspended(shouldSuspend)
        }
    }

    private func songIDs(
        in songs: [Song],
        matching predicate: @escaping @Sendable (OfflineAudioCacheSnapshot) -> Bool
    ) async -> Set<String> {
        // 歌曲页每次打开都要问一遍整库: 几万首各查两遍状态表(长字符串哈希)放在
        // 主线程上就是一顿。已知状态的在后台按快照分拣, 只有还没探测过的回来探测。
        let snapshots = offlineAudioSnapshots
        let (known, unknown) = await Task.detached(priority: .userInitiated) {
            var matched = Set<String>()
            var pending: [Song] = []
            for song in songs {
                if let snapshot = snapshots[song.id] {
                    if predicate(snapshot) { matched.insert(song.id) }
                } else {
                    pending.append(song)
                }
            }
            return (matched, pending)
        }.value
        guard !unknown.isEmpty else { return known }
        // 还没探测过的成批探测,只为命中的那些(已下载、已在本机的,以下载与缓存的数量为界)和有歌曲行
        // 正看着的那些(观察节点有上限)留状态:原来为整库每首都留一份状态和歌曲副本。缓存变化只推给
        // 状态表里有的歌,所以行正看着的那首不留状态的话,之后放完、下完那一行就不变。
        // 结果与原来相同(探测期间别处先探完、开始下载的以它们为准)。
        var matched = known
        for chunkStart in stride(from: 0, to: unknown.count, by: Self.offlineSnapshotProbeBatchSize) {
            guard !Task.isCancelled else { break }
            let chunk = Array(unknown[chunkStart..<min(unknown.count, chunkStart + Self.offlineSnapshotProbeBatchSize)])
            let probed = await probeOfflineAudioSnapshots(for: chunk)
            for (song, snapshot) in zip(chunk, probed) {
                guard let current = currentOfflineSnapshot(for: song, probed: snapshot) else { continue }
                let matches = predicate(current)
                if matches { matched.insert(song.id) }
                guard matches || offlineAudioSnapshotEntries[song.id] != nil,
                      offlineAudioSnapshots[song.id] == nil else { continue }
                observeOfflineAudioSong(song)
                setOfflineAudioSnapshot(current, for: song.id)
            }
        }
        return matched
    }

    /// 探测结果与此刻状态表里的合起来:读不了这个源时没有状态(原来不写表、不算命中);
    /// 表里已有的以表为准。
    private func currentOfflineSnapshot(
        for song: Song,
        probed: OfflineAudioCacheSnapshot?
    ) -> OfflineAudioCacheSnapshot? {
        guard let probed else { return .notCached }
        guard audioCacheReadsAreAllowed(for: song.sourceID) else { return nil }
        return offlineAudioSnapshots[song.id] ?? probed
    }

    /// 后台成批探测一批歌的离线状态(范围按源校验一次,路径与文件检查在后台整批做),不往状态表里写。
    /// 结果与输入一一对应;范围校验没过的源是 nil(调用方当作 notCached)。
    private func probeOfflineAudioSnapshots(for songs: [Song]) async -> [OfflineAudioCacheSnapshot?] {
        guard !songs.isEmpty else { return [] }
        var readableSourceIDs: Set<String> = []
        for sourceID in Set(songs.map(\.sourceID)) where await ensureAudioCacheScopeValidated(for: sourceID) {
            readableSourceIDs.insert(sourceID)
        }
        let readable = readableSourceIDs
        var result: [OfflineAudioCacheSnapshot?] = []
        result.reserveCapacity(songs.count)
        for chunkStart in stride(from: 0, to: songs.count, by: Self.offlineSnapshotProbeBatchSize) {
            let chunk = Array(songs[chunkStart..<min(chunkStart + Self.offlineSnapshotProbeBatchSize, songs.count)])
            let probes = await Task.detached(priority: .utility) {
                chunk.map { song -> OfflineSnapshotProbe in
                    autoreleasepool {
                        let fileName = Self.cacheFileName(for: song)
                        let relativePath = "\(song.sourceID)/\(fileName)"
                        guard readable.contains(song.sourceID) else {
                            return OfflineSnapshotProbe(relativePath: relativePath, isReadable: false, exists: false, byteCount: nil)
                        }
                        let url = Self.audioCacheDirectoryURL(for: song.sourceID)
                            .appendingPathComponent(fileName, isDirectory: false)
                        let info = Self.offlineFileInfo(at: url, expectedSize: song.fileSize)
                        return OfflineSnapshotProbe(
                            relativePath: relativePath,
                            isReadable: true,
                            exists: info.exists,
                            byteCount: info.byteCount
                        )
                    }
                }
            }.value
            let snapshots = await AudioCacheManager.shared.snapshots(
                for: probes.map { ($0.relativePath, $0.exists, $0.byteCount) }
            )
            for (probe, snapshot) in zip(probes, snapshots) {
                result.append(probe.isReadable ? snapshot : nil)
            }
        }
        return result
    }

    /// 整源缓存确认框要的估算:每首此刻是不是已在本机。已知状态的以状态为准,其余后台成批探测,
    /// 探测结果不往逐首状态表里留(原来为整个源每首留一份状态和歌曲副本)。计数口径与原来逐首读
    /// `offlineAudioSnapshot(for:)` 相同。
    func offlineSourceCacheEstimate(for songs: [Song]) async -> OfflineSourceCacheEstimate {
        var estimate = OfflineSourceCacheEstimate(totalCount: songs.count)
        func record(_ song: Song, _ state: OfflineAudioCacheState) {
            switch state {
            case .cached, .pinned:
                estimate.alreadyCachedCount += 1
            case .notCached, .downloading, .failed:
                estimate.remainingCount += 1
                if state == .failed { estimate.failedCount += 1 }
                if song.fileSize > 0 {
                    estimate.knownBytes += song.fileSize
                } else {
                    estimate.unknownCount += 1
                }
            }
        }
        // 与原来一样先按源校验缓存范围,再逐首定状态。
        for sourceID in Set(songs.map(\.sourceID)) {
            _ = await ensureAudioCacheScopeValidated(for: sourceID)
        }
        var unknown: [Song] = []
        for song in songs {
            guard audioCacheReadsAreAllowed(for: song.sourceID) else {
                record(song, .notCached)
                continue
            }
            if let snapshot = offlineAudioSnapshots[song.id] {
                record(song, snapshot.state)
            } else {
                unknown.append(song)
            }
        }
        for chunkStart in stride(from: 0, to: unknown.count, by: Self.offlineSnapshotProbeBatchSize) {
            let chunk = Array(unknown[chunkStart..<min(unknown.count, chunkStart + Self.offlineSnapshotProbeBatchSize)])
            let probed = await probeOfflineAudioSnapshots(for: chunk)
            for (song, snapshot) in zip(chunk, probed) {
                let current = audioCacheReadsAreAllowed(for: song.sourceID)
                    ? (offlineAudioSnapshots[song.id] ?? snapshot ?? .notCached)
                    : .notCached
                record(song, current.state)
            }
        }
        return estimate
    }

    /// 一批歌此刻在本机有没有完整音频(下载或播放缓存),与输入一一对应;不往状态表里留。
    func locallyAvailableStates(of songs: [Song]) async -> [Bool] {
        var result = [Bool](repeating: false, count: songs.count)
        var unknownPositions: [Int] = []
        for (position, song) in songs.enumerated() {
            if let snapshot = offlineAudioSnapshots[song.id], audioCacheReadsAreAllowed(for: song.sourceID) {
                result[position] = snapshot.isAvailableLocally
            } else {
                unknownPositions.append(position)
            }
        }
        guard !unknownPositions.isEmpty else { return result }
        let unknown = unknownPositions.map { songs[$0] }
        let probed = await probeOfflineAudioSnapshots(for: unknown)
        for (position, (song, snapshot)) in zip(unknownPositions, zip(unknown, probed)) {
            result[position] = currentOfflineSnapshot(for: song, probed: snapshot)?.isAvailableLocally ?? false
        }
        return result
    }

    private nonisolated static func isUsableCacheFile(
        at url: URL,
        expectedSize: Int64
    ) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        guard expectedSize > 0 else { return true }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let actualSize = (attributes[.size] as? NSNumber)?.int64Value
        else { return false }
        return actualSize >= Int64(Double(expectedSize) * 0.95)
    }

    /// 这首歌在缓存目录里可以直接播放的那一份: 完整的原文件优先, 其次是按
    /// 离线缓存音质转出来的精简副本。`preservesExisting` 表示这条路径正在
    /// 「保留旧版本、新版本下完再替换」, 那时两种文件都只看在不在。
    private nonisolated static func usableCacheArtifactURL(
        at canonical: URL,
        expectedSize: Int64,
        preservesExisting: Bool
    ) -> URL? {
        if isUsableCacheFile(at: canonical, expectedSize: preservesExisting ? 0 : expectedSize) {
            return canonical
        }
        let compact = OfflineCompactArtifact.url(forCanonical: canonical)
        if OfflineCompactArtifact.isUsable(
            at: compact,
            expectedOriginalByteCount: expectedSize,
            preservesExisting: preservesExisting
        ) {
            return compact
        }
        return nil
    }

    func downloadForOffline(song: Song) {
        Task { [weak self] in
            _ = await self?.waitForOfflineDownload(song, pinIntent: .manual)
        }
    }

    /// - Parameter ownerID: 发起这一轮的页面(歌单、专辑、智能歌单)。这一页已有一轮在跑时不再另开一轮,
    ///   页面上那颗键此时是停止键。多选发起的不传。
    func downloadForOffline(songs: [Song], ownerID: String? = nil) {
        let key = ownerID ?? UUID().uuidString
        guard offlineBatchRuns.value(forKey: key) == nil else { return }
        let totalCount = Self.offlineBatchCandidates(songs).count
        let backgroundRun = OfflineBatchBackgroundRun(
            title: String(localized: "offline_batch_task_title"),
            totalCount: totalCount
        )
        let runID = UUID()
        let batch = Task { [weak self] in
            guard let self else {
                backgroundRun.end(success: false)
                return
            }
            let result = await self.downloadForOfflineBatch(songs: songs) { [weak self] _, _ in
                backgroundRun.recordSongFinished()
                self?.recordOfflineBatchSongFinished(key: key, runID: runID)
            }
            backgroundRun.end(success: result.succeeded)
            self.finishOfflineBatchRun(key: key, runID: runID)
        }
        offlineBatchRuns.register(key: key, value: batch, id: runID)
        offlineBatchRemainingCounts[key] = totalCount
        publishOfflineBatchState()
        backgroundRun.begin { batch.cancel() }
    }

    /// 停下这一页发起的那一轮。和停止整源缓存一样:已下好的留着,下了一半的文件也留着,
    /// 再点「下载」从断点接着下;别的请求者也在等的那首照常下完。
    func cancelOfflineBatch(ownerID: String) {
        guard offlineBatchRuns.value(forKey: ownerID) != nil else { return }
        offlineBatchRuns.cancelAndRemoveAll { $0 == ownerID }
        offlineBatchRemainingCounts[ownerID] = nil
        publishOfflineBatchState()
        plog("⏹️ Offline batch stopped by user owner=\(ownerID.prefix(24))")
    }

    /// 「离线下载」页的停止:所有页面和多选发起的批量下载一起停。整源缓存在音乐源卡片上单独停。
    func cancelAllOfflineBatches() {
        guard !offlineBatchRuns.isEmpty else { return }
        let count = offlineBatchRuns.count
        offlineBatchRuns.cancelAndRemoveAll()
        offlineBatchRemainingCounts.removeAll()
        publishOfflineBatchState()
        plog("⏹️ Offline batches stopped by user count=\(count)")
    }

    func recordOfflineBatchSongFinished(key: String, runID: UUID) {
        guard offlineBatchRuns.run(forKey: key)?.id == runID,
              let remaining = offlineBatchRemainingCounts[key] else { return }
        offlineBatchRemainingCounts[key] = max(0, remaining - 1)
        publishOfflineBatchState()
    }

    /// 停下之后旧那一轮还要排空一会儿,它晚到的收尾不能把同一页新开的一轮一起清掉。
    func finishOfflineBatchRun(key: String, runID: UUID) {
        guard offlineBatchRuns.finish(key: key, runID: runID) != nil else { return }
        offlineBatchRemainingCounts[key] = nil
        publishOfflineBatchState()
    }

    func publishOfflineBatchState() {
        let owners = Set(offlineBatchRemainingCounts.keys)
        if owners != activeOfflineBatchOwnerIDs {
            activeOfflineBatchOwnerIDs = owners
        }
        let remaining = offlineBatchRemainingCounts.values.reduce(0, +)
        if remaining != offlineBatchRemainingSongCount {
            offlineBatchRemainingSongCount = remaining
        }
    }

    /// 同一个源再点一次「整源缓存」按替换处理: UI (`SourcesView.startCaching`)
    /// 直接丢掉上一轮的 run, 记账也必须跟上。`KeyedRunRegistry.register`
    /// 只换登记、不取消旧 run, 所以这里显式取消并等旧那一轮退出 ——
    /// 否则旧 run 脱离 `sourceAvailabilityDidChange` 的取消范围, 关掉源之后
    /// 还在继续下载。等待放在新 run 的 task 里做, 新登记先落下去, 这样
    /// 排空期间源被停用一样能取消到。
    func downloadSourceForOffline(
        sourceID: String,
        sourceName: String? = nil,
        songs: [Song]
    ) async -> OfflineDownloadBatchResult {
        let runID = UUID()
        beginOfflineSourceCacheRun(sourceID: sourceID, runID: runID)
        let batchSongs = Self.offlineBatchCandidates(songs)
        let backgroundRun = OfflineBatchBackgroundRun(
            title: sourceName.map {
                String(format: String(localized: "offline_batch_task_source_title_format"), $0)
            } ?? String(localized: "offline_batch_task_title"),
            totalCount: batchSongs.count
        )
        offlineSourceCacheTallies[sourceID] = OfflineSourceCacheTally(sizes: batchSongs.map(\.fileSize))
        offlineSourceCacheSongSizes[sourceID] = Dictionary(
            batchSongs.map { ($0.id, max($0.fileSize, 0)) },
            uniquingKeysWith: { first, _ in first }
        )
        offlineSourceCacheTallyRunIDs[sourceID] = runID
        let previousRun = offlineSourceCacheBatches.value(forKey: sourceID)
        if previousRun != nil {
            plog("🔁 Offline source cache restarted, draining previous batch source=\(sourceID.prefix(8))")
        }
        // 批量任务单独存起来, 源被停用时才有东西可取消。外层调用者的取消
        // 仍然要传下去, 所以用 withTaskCancellationHandler 桥接。
        let batch = Task { @MainActor in
            if let previousRun {
                previousRun.cancelRun()
                _ = await previousRun.task.value
            }
            return await self.downloadForOfflineBatch(songs: songs) { [weak self] song, completed in
                backgroundRun.recordSongFinished()
                guard let self, self.offlineSourceCacheTallyRunIDs[sourceID] == runID else { return }
                self.offlineSourceCacheTallies[sourceID]?.record(size: song.fileSize, completed: completed)
            }
        }
        offlineSourceCacheBatches.register(
            key: sourceID,
            value: OfflineSourceCacheBatchRun(task: batch),
            id: runID
        )
        // 系统收回后台时间(或用户在系统卡片上点了停止)时 App 不在前台: 按用户
        // 停止处理, 已缓存的和下了一半的都留着。
        backgroundRun.begin { [weak self] in
            guard let self, self.offlineSourceCacheTallyRunIDs[sourceID] == runID else { return }
            self.cancelSourceOfflineCache(sourceID: sourceID)
        }
        defer {
            offlineSourceCacheBatches.finish(key: sourceID, runID: runID)
            endOfflineSourceCacheRun(sourceID: sourceID, runID: runID)
            // 替换时旧那一轮晚收尾,不能把新一轮的计数一起清掉。
            if offlineSourceCacheTallyRunIDs[sourceID] == runID {
                offlineSourceCacheTallyRunIDs[sourceID] = nil
                offlineSourceCacheTallies[sourceID] = nil
                offlineSourceCacheSongSizes[sourceID] = nil
            }
        }
        var result = await withTaskCancellationHandler {
            await batch.value
        } onCancel: {
            batch.cancel()
        }
        if offlineSourceCacheTallyRunIDs[sourceID] == runID,
           offlineSourceCacheTallies[sourceID]?.wasCancelled == true {
            result.wasCancelled = true
        }
        backgroundRun.end(success: result.succeeded)
        return result
    }

    /// 用户在卡片上点了停止整源缓存(#313):只停这一批,别的请求者也在等的那首照常下完;下了一半的文件留着,
    /// 下次再点「缓存」从断点接着下。和停用源不同,后台缓存、MV 下载和精简副本都不动。
    func cancelSourceOfflineCache(sourceID: String) {
        guard offlineSourceCacheBatches.value(forKey: sourceID) != nil else { return }
        offlineSourceCacheTallies[sourceID]?.markCancelled()
        offlineSourceCacheBatches.cancel(key: sourceID)
        plog("⏹️ Offline source cache stopped by user source=\(sourceID.prefix(8))")
    }

    /// 整源缓存这一轮里正在下的那几首已经下到的字节(按资料库记的大小乘下载进度折算)。
    /// 进度不进观察(见 `offlineDownloadingSongIDs` 的说明),卡片按自己的节奏来读。
    func offlineSourceCacheInFlightBytes(sourceID: String) -> Int64 {
        guard let sizes = offlineSourceCacheSongSizes[sourceID] else { return 0 }
        var bytes: Int64 = 0
        for songID in offlineDownloadingSongIDs {
            guard let size = sizes[songID], size > 0,
                  let progress = offlineAudioSnapshots[songID]?.progress else { continue }
            bytes += Int64(Double(size) * min(1, max(0, progress)))
        }
        return bytes
    }

    /// 批量离线下载实际会去下的那些歌:Apple Music 的歌由系统播放器播放、拿不到音频文件,
    /// 和歌曲行菜单一样不进离线下载;混进整张歌单里只会逐首失败, 还按源不可用各重试几轮。
    static func offlineBatchCandidates(_ songs: [Song]) -> [Song] {
        songs.filteredPlayable().filter {
            $0.sourceID != AppleMusicLibraryIdentity.sourceID
        }
    }

    /// `activeOfflineSourceCacheSourceIDs` 是给 UI 看的「这个源正在跑整源
    /// 缓存」。替换期间会短暂有两轮并存, 所以按 run 计数: 旧 run 收尾时
    /// 不能把新 run 的进行中状态一起抹掉 (卡片会提前变回「可缓存」)。
    func beginOfflineSourceCacheRun(sourceID: String, runID: UUID) {
        offlineSourceCacheRunIDs[sourceID, default: []].insert(runID)
        activeOfflineSourceCacheSourceIDs.insert(sourceID)
    }

    func endOfflineSourceCacheRun(sourceID: String, runID: UUID) {
        var runIDs = offlineSourceCacheRunIDs[sourceID] ?? []
        runIDs.remove(runID)
        if runIDs.isEmpty {
            offlineSourceCacheRunIDs[sourceID] = nil
            activeOfflineSourceCacheSourceIDs.remove(sourceID)
        } else {
            offlineSourceCacheRunIDs[sourceID] = runIDs
        }
    }

    /// 停用一个源时把它名下的后台流量全部停掉: 整源离线批量、单曲离线
    /// 下载、后台音频缓存、MV 缓存下载。此前只取消了扫描, 用户在蜂窝网下
    /// 关掉源仍会看到下载继续跑、卡片继续显示批量进行中。
    ///
    /// 与 `cancelAudioCacheWorkForScopeChange` 的区别: 这里不动 scope
    /// generation / blocked 集合, 也不释放播放 lease —— 当前正在发声的歌
    /// 由 `AudioPlayerService.sourceAvailabilityDidChange` 单独处理, 停用
    /// 不等于凭据失效。
    func sourceAvailabilityDidChange(sourceID: String, isEnabled: Bool) {
        guard !isEnabled else { return }
        offlineSourceCacheBatches.cancel(key: sourceID)
        let prefix = "\(sourceID)/"
        let offlineKeys = offlineDownloadTasks.keys.filter { $0.hasPrefix(prefix) }
        for taskKey in offlineKeys {
            offlineDownloadTasks[taskKey]?.task.cancel()
            offlineDownloadTasks[taskKey] = nil
        }
        let backgroundSongIDs = backgroundAudioCacheTasks.compactMap { songID, record in
            record.sourceID == sourceID ? songID : nil
        }
        for songID in backgroundSongIDs {
            backgroundAudioCacheTasks[songID]?.task.cancel()
            backgroundAudioCacheTasks[songID] = nil
        }
        musicVideoCacheDownloads.cancelAndRemoveAll { $0.hasPrefix("\(sourceID):") }
        cancelOfflineCompactions(forSourceIDs: [sourceID])
        plog("⏹️ Source disabled: cancelled background transfers source=\(sourceID.prefix(8))")
    }

    /// 断网、源连不上、空间不够时不再逐首试完剩下的歌(#321): 手机整个断网就停在原地
    /// 等网络回来; 同一个源连续几首都连不上或账号失效, 这个源剩下的不再开始; 空间
    /// 不够整批停下。停下时还没开始的歌记进 `skippedCount`, 下了一半的文件留着。
    ///
    /// - Parameter onSongFinished: 每首下完(`true`)或放弃(`false`)时在主线程上告诉调用者一声,
    ///   整源缓存拿它记进度。
    func downloadForOfflineBatch(
        songs: [Song],
        compactsAfterPin: Bool = true,
        onSongFinished: (@MainActor (Song, Bool) -> Void)? = nil
    ) async -> OfflineDownloadBatchResult {
        let playableSongs = Self.offlineBatchCandidates(songs)
        var completedCount = 0
        var failedCount = 0
        var inProgressCount = 0
        var skippedCount = 0
        var byteCount: Int64 = 0
        var failureCounts: [OfflineBatchFailureCategory: Int] = [:]
        var breaker = OfflineBatchFailureBreaker()
        let maxConcurrent = min(Self.offlineBatchConcurrency, max(playableSongs.count, 1))

        plog("⬇️ Offline batch start songs=\(playableSongs.count) concurrency=\(maxConcurrent)")

        await withTaskGroup(of: OfflineDownloadSongResult.self) { group in
            var nextIndex = 0

            // 跳过已经停下的源, 停在下一首能开始的歌上 (不越过它)。
            func nextAdmittedSong() -> Song? {
                while nextIndex < playableSongs.count {
                    let song = playableSongs[nextIndex]
                    if breaker.admits(sourceID: song.sourceID) { return song }
                    nextIndex += 1
                    skippedCount += 1
                }
                return nil
            }

            func enqueueNext() {
                guard let song = nextAdmittedSong() else { return }
                nextIndex += 1
                group.addTask {
                    await self.downloadOfflineBatchSong(song, compactsAfterPin: compactsAfterPin)
                }
            }

            if nextAdmittedSong() != nil, await waitForReachableNetwork() == false, !Task.isCancelled {
                breaker.stopAll(.networkUnavailable)
            }
            for _ in 0..<maxConcurrent { enqueueNext() }

            while let result = await group.next() {
                let snapshot = result.snapshot
                let sourceID = result.song.sourceID
                switch snapshot.state {
                case .cached, .pinned:
                    completedCount += 1
                    byteCount += snapshot.byteCount ?? result.fallbackByteCount
                    breaker.recordSuccess(sourceID: sourceID)
                    onSongFinished?(result.song, true)
                case .failed, .notCached:
                    failedCount += 1
                    let category = result.failureCategory ?? .other
                    failureCounts[category, default: 0] += 1
                    if let failureCategory = result.failureCategory {
                        let wasAdmitted = breaker.admits(sourceID: sourceID)
                        breaker.recordFailure(sourceID: sourceID, category: failureCategory)
                        if wasAdmitted, !breaker.admits(sourceID: sourceID) {
                            plog("⛔️ Offline batch stopped source=\(sourceID.prefix(8)) after '\(result.song.title)' category=\(failureCategory.rawValue)")
                        }
                    }
                    onSongFinished?(result.song, false)
                case .downloading:
                    inProgressCount += 1
                }

                guard !Task.isCancelled else {
                    group.cancelAll()
                    continue
                }
                if nextAdmittedSong() != nil, await waitForReachableNetwork() == false, !Task.isCancelled {
                    breaker.stopAll(.networkUnavailable)
                }
                enqueueNext()
            }
        }

        let stopReason = Task.isCancelled ? nil : breaker.primaryStopReason
        plog("⬇️ Offline batch done requested=\(playableSongs.count) completed=\(completedCount) failed=\(failedCount) inProgress=\(inProgressCount) skipped=\(skippedCount) stop=\(stopReason?.rawValue ?? "none") bytes=\(byteCount / 1024 / 1024)MB")

        var result = OfflineDownloadBatchResult(
            requestedCount: playableSongs.count,
            completedCount: completedCount,
            failedCount: failedCount,
            inProgressCount: inProgressCount,
            byteCount: byteCount
        )
        result.stopReason = stopReason
        result.skippedCount = skippedCount
        result.failureCounts = failureCounts
        return result
    }

    /// 批量里的一首: 普通失败按 `OfflineBatchRetryPolicy` 退避重试; 手机整个断网时
    /// 不算一次尝试, 等网络回来从断点接着下。
    func downloadOfflineBatchSong(
        _ song: Song,
        pinIntent: OfflineDownloadPinIntent? = .manual,
        compactsAfterPin: Bool
    ) async -> OfflineDownloadSongResult {
        var attempt = 1
        var networkRetries = 0
        var result = await waitForOfflineDownload(
            song,
            pinIntent: pinIntent,
            compactsAfterPin: compactsAfterPin
        )
        while case .failed(let kind, _, let category) = result, !Task.isCancelled {
            if OfflineBatchNetworkWaitPolicy.waitsForNetwork(
                category: category,
                deviceIsOffline: deviceIsOffline,
                networkRetriesSoFar: networkRetries
            ) {
                guard await waitForReachableNetwork() else { break }
                networkRetries += 1
                plog("🔁 Offline batch resume '\(song.title)' after network came back")
            } else {
                guard OfflineBatchRetryPolicy.shouldRetry(
                    afterAttempt: attempt,
                    isRetryable: kind.allowsBatchRetry && category != .storage
                ) else { break }
                let delay = OfflineBatchRetryPolicy.retryDelay(
                    afterAttempt: attempt,
                    isRateLimited: kind == .rateLimited
                )
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                attempt += 1
                plog("🔁 Offline batch retry '\(song.title)' attempt=\(attempt) after \(kind.rawValue) category=\(category.rawValue)")
            }
            result = await waitForOfflineDownload(
                song,
                pinIntent: pinIntent,
                compactsAfterPin: compactsAfterPin
            )
        }
        let failureCategory: OfflineBatchFailureCategory?
        if case .failed(_, _, let category) = result {
            failureCategory = category
        } else {
            failureCategory = nil
        }
        return OfflineDownloadSongResult(
            song: song,
            snapshot: offlineAudioSnapshot(for: song),
            fallbackByteCount: max(song.fileSize, 0),
            failureCategory: failureCategory
        )
    }

    /// 手机此刻整个断网 (不是某个源连不上)。
    private var deviceIsOffline: Bool {
        NetworkMonitor.shared.hasDeterminedPath && !NetworkMonitor.shared.isReachable
    }

    /// 断网时停在这里等网络回来。有网立刻返回 `true`; 等满
    /// `OfflineBatchNetworkWaitPolicy.maximumWait` 或被取消返回 `false`。按轮询次数
    /// 计时而不是墙钟: App 被挂起的那段不算等过, 回到前台网络一恢复就接着下。
    func waitForReachableNetwork() async -> Bool {
        guard deviceIsOffline else { return true }
        plog("📶 Offline batch waiting for network")
        let interval = OfflineBatchNetworkWaitPolicy.pollInterval
        let maximumPolls = Int(OfflineBatchNetworkWaitPolicy.maximumWait / interval)
        var polls = 0
        while deviceIsOffline {
            guard polls < maximumPolls else {
                plog("📶 Offline batch gave up waiting for network")
                return false
            }
            do {
                try await Task.sleep(for: .seconds(interval))
            } catch {
                return false
            }
            polls += 1
        }
        plog("📶 Offline batch network is back after \(polls)s")
        return true
    }

    func removeOfflineDownload(song: Song) {
        let taskKey = audioCacheRelativePath(for: song)
        offlineDownloadTasks[taskKey]?.task.cancel()
        offlineDownloadTasks[taskKey] = nil
        deleteAudioCache(for: song)
        setOfflineAudioSnapshot(.notCached, for: song.id)
        automaticOfflineDownloadRemovedHandler?(song.id)
    }

    struct OfflineDownloadItem: Identifiable, Sendable {
        let song: Song
        /// 同一个文件对应多首歌(CUE 分轨)时只算在第一首上, 合计才不重复。
        let byteCount: Int64
        /// 开着「始终保持离线」、正把这首歌保持离线的歌单。
        let playlistIDs: Set<String>
        let downloadedAt: Date?

        var id: String { song.id }
    }

    /// 存储管理里「离线下载」的清单, 最近下载的在前。曲库里已经没有这首歌的
    /// 离线文件不列出。
    func offlineDownloadItems(in songs: [Song]) async -> [OfflineDownloadItem] {
        await AudioCacheManager.shared.restoreOfflineEntriesIfCacheCleared()
        let entries = await AudioCacheManager.shared.offlineDownloadEntries()
        guard !entries.isEmpty, !songs.isEmpty else { return [] }
        let items = await Task.detached(priority: .userInitiated) {
            Self.offlineDownloadItems(entries: entries, songs: songs)
        }.value
        await registerDownloadNames(for: items.map(\.song))
        return items
    }

    /// 同 `offlineDownloadItems(in:)`,歌从曲库目录流式读:整库(含停用源)或某个源,库内顺序,
    /// 只留路径对得上离线条目的那些,再交给同一套配对与排序。目录不可读或读失败时 nil。
    func catalogOfflineDownloadItems(sourceID: String?) async -> [OfflineDownloadItem]? {
        guard let reader = catalogReaderProvider() else { return nil }
        await AudioCacheManager.shared.restoreOfflineEntriesIfCacheCleared()
        let entries = await AudioCacheManager.shared.offlineDownloadEntries()
        guard !entries.isEmpty else { return [] }
        let paths = Set(entries.map(\.path))
        let scope: LibrarySongScope = sourceID.map { LibrarySongScope.source($0) } ?? .everything
        let matched: [Song]
        do {
            matched = try await reader.reduceSongs(scope, into: [Song]()) { songs, song in
                if paths.contains(Self.offlineEntryPath(for: song)) { songs.append(song) }
                return true
            }
        } catch {
            plog("📚 catalog offline downloads scan failed, using memory: \(error)")
            return nil
        }
        guard !matched.isEmpty else { return [] }
        let items = await Task.detached(priority: .userInitiated) {
            Self.offlineDownloadItems(entries: entries, songs: matched)
        }.value
        await registerDownloadNames(for: items.map(\.song))
        return items
    }

    /// 离线条目的相对路径(与 `offlineDownloadItems(entries:songs:)` 里的拼法一致)。
    private nonisolated static func offlineEntryPath(for song: Song) -> String {
        "\(song.sourceID)/" + CacheFileNamePolicy.make(
            path: song.filePath,
            preferredExtension: song.isDiscImageTrack ? "iso" : song.fileFormat.rawValue
        )
    }

    func registerDownloadNames(for songs: [Song]) async {
        let names = await Task.detached(priority: .utility) {
            Dictionary(songs.map { song in
                let path = "\(song.sourceID)/" + Self.cacheFileName(for: song)
                let name = [song.artistName, song.title].compactMap { $0 }
                    .filter { !$0.isEmpty }.joined(separator: " - ")
                return (path, name)
            }, uniquingKeysWith: { first, _ in first })
        }.value
        await AudioCacheManager.shared.setDownloadDisplayNames(names)
    }

    // MARK: - 离线表(曲库目录 songOffline)

    /// 一首歌的「已下载」变了:记进镜像,排一次写目录(下载、移除、缓存范围变化都走这里)。
    private func noteOfflineCatalogState(songID: String, snapshot: OfflineAudioCacheSnapshot) {
        let wasDownloaded = offlineCatalogDownloadedPaths[songID] != nil
        guard wasDownloaded != snapshot.isDownloaded else { return }
        if snapshot.isDownloaded {
            offlineCatalogDownloadedPaths[songID] = offlineAudioObservedSongs[songID]?.path ?? ""
            offlineCatalogPendingWrites.updateValue(
                LibraryCatalogOfflineEntry(bytes: snapshot.byteCount ?? 0, updatedAt: Date().timeIntervalSinceReferenceDate),
                forKey: songID
            )
        } else {
            offlineCatalogDownloadedPaths.removeValue(forKey: songID)
            offlineCatalogPendingWrites.updateValue(nil, forKey: songID)
        }
        scheduleOfflineCatalogFlush()
    }

    private func scheduleOfflineCatalogFlush() {
        guard offlineCatalogFlushTask == nil else { return }
        offlineCatalogFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            await self?.flushOfflineCatalogWrites()
            self?.offlineCatalogFlushTask = nil
        }
    }

    /// 把攒下的变化写进 `songOffline`。对账进行中先不写(对账完再写,顺序在它之后)。
    private func flushOfflineCatalogWrites() async {
        guard offlineCatalogSyncTask == nil, !offlineCatalogPendingWrites.isEmpty,
              let reader = catalogReaderProvider() else { return }
        let writes = offlineCatalogPendingWrites
        offlineCatalogPendingWrites = [:]
        let entries = writes.map { (songID: $0.key, entry: $0.value) }
        do {
            let missing = try await reader.read { try $0.setOfflineEntries(entries) }
            // 目录里还没有的歌(跟写慢一拍):已下载的留着,目录下次变化时再写;期间又变过的以新的为准。
            for songID in missing where offlineCatalogPendingWrites[songID] == nil {
                if let value = writes[songID], value != nil {
                    offlineCatalogPendingWrites.updateValue(value, forKey: songID)
                }
            }
        } catch {
            for (songID, value) in writes where offlineCatalogPendingWrites[songID] == nil {
                offlineCatalogPendingWrites.updateValue(value, forKey: songID)
            }
            plog("⚠️ Offline catalog write deferred: \(error.localizedDescription)")
        }
    }

    /// 曲库目录变了(由 App 的目录观察者调用):整份重建过(导入会清空离线表)、或本次还没对过账,就对一次账;
    /// 还有没写进去的(歌刚进目录)就再写一次。
    func offlineCatalogDidChange(invalidatesEverything: Bool) {
        if invalidatesEverything || !offlineCatalogMirrorReady { scheduleOfflineCatalogSync() }
        if !offlineCatalogPendingWrites.isEmpty { scheduleOfflineCatalogFlush() }
    }

    /// 排一次离线表对账(防抖)。
    func scheduleOfflineCatalogSync() {
        offlineCatalogSyncRequested = true
        guard offlineCatalogSyncTask == nil else { return }
        offlineCatalogSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            var rounds = 0
            while self.offlineCatalogSyncRequested, rounds < 3 {
                self.offlineCatalogSyncRequested = false
                rounds += 1
                await self.runOfflineCatalogSync()
            }
            self.offlineCatalogSyncTask = nil
            await self.flushOfflineCatalogWrites()
            if self.offlineCatalogSyncRequested { self.scheduleOfflineCatalogSync() }
        }
    }

    /// 与下载清单对一次账。表是满的:按表载入镜像(以下载数为界),清单里已经没有的删掉;
    /// 清单里多出、又对不上已知的歌的,整库流式重填一遍(每批只算缓存路径,内存只占一批)。
    private func runOfflineCatalogSync() async {
        guard let reader = catalogReaderProvider() else { return }
        let entries = await AudioCacheManager.shared.offlineDownloadEntries()
        var readableSourceIDs = Set<String>()
        let sourceIDs = Set(entries.compactMap { $0.path.split(separator: "/", maxSplits: 1).first.map(String.init) })
        for sourceID in sourceIDs where await ensureAudioCacheScopeValidated(for: sourceID) {
            readableSourceIDs.insert(sourceID)
        }
        var pinned: [String: Int64] = [:]
        for entry in entries {
            guard let sourceID = entry.path.split(separator: "/", maxSplits: 1).first.map(String.init),
                  readableSourceIDs.contains(sourceID) else { continue }
            pinned[entry.path] = entry.byteCount
        }
        let current = (try? await reader.offlineStateIsCurrent()) ?? false
        if current {
            if !offlineCatalogMirrorReady {
                let load: @Sendable (inout [String: String], Song, LibraryCatalogOfflineEntry) -> Void = { mirror, song, _ in
                    mirror[song.id] = autoreleasepool { "\(song.sourceID)/" + Self.cacheFileName(for: song) }
                }
                guard let loaded = try? await reader.reduceDownloadedSongs(into: [String: String](), load) else { return }
                offlineCatalogDownloadedPaths = loaded
            }
            let knownPaths = Set(offlineCatalogDownloadedPaths.values)
            let unexplained = Set(pinned.keys).subtracting(knownPaths).subtracting(offlineCatalogOrphanPaths)
            if unexplained.isEmpty {
                for (songID, path) in offlineCatalogDownloadedPaths where pinned[path] == nil {
                    offlineCatalogDownloadedPaths.removeValue(forKey: songID)
                    offlineCatalogPendingWrites.updateValue(nil, forKey: songID)
                }
                offlineCatalogMirrorReady = true
                await registerOfflineCatalogNames(reader: reader)
                return
            }
        }
        let startedAt = ProcessInfo.processInfo.systemUptime
        let snapshot = pinned
        do {
            let mirror = try await reader.read { catalog -> [String: String] in
                try catalog.beginOfflinePopulation()
                var mirror: [String: String] = [:]
                var batch: [(rowid: Int32, entry: LibraryCatalogOfflineEntry?)] = []
                let now = Date().timeIntervalSinceReferenceDate
                try catalog.forEachSong(.everything) { rowid, song in
                    let path = autoreleasepool { "\(song.sourceID)/" + Self.cacheFileName(for: song) }
                    guard let bytes = snapshot[path] else { return true }
                    mirror[song.id] = path
                    batch.append((rowid, LibraryCatalogOfflineEntry(bytes: bytes, updatedAt: now)))
                    if batch.count >= 500 {
                        try catalog.setOfflineEntries(rowids: batch)
                        batch.removeAll(keepingCapacity: true)
                    }
                    return true
                }
                try catalog.setOfflineEntries(rowids: batch)
                try catalog.finishOfflinePopulation()
                return mirror
            }
            offlineCatalogDownloadedPaths = mirror
            offlineCatalogOrphanPaths = Set(snapshot.keys).subtracting(mirror.values)
            offlineCatalogMirrorReady = true
            plog(String(
                format: "📥 Offline catalog populated downloaded=%d orphanPaths=%d ms=%.0f",
                mirror.count, offlineCatalogOrphanPaths.count, (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
            ))
            // 填的期间下载清单又变了:再对一次账。
            let after = await AudioCacheManager.shared.offlineDownloadEntries()
            if Set(after.map(\.path)) != Set(entries.map(\.path)) { offlineCatalogSyncRequested = true }
            await registerOfflineCatalogNames(reader: reader)
        } catch {
            plog("⚠️ Offline catalog population failed; the song list keeps its own downloaded state: \(error.localizedDescription)")
        }
    }

    /// 已下载的歌的显示名交给缓存管理器(原来启动时为整库每首算一遍缓存路径;现在只走已下载的那几行)。
    private func registerOfflineCatalogNames(reader: LibraryCatalogReader) async {
        let collect: @Sendable (inout [String: String], Song, LibraryCatalogOfflineEntry) -> Void = { names, song, _ in
            let path = autoreleasepool { "\(song.sourceID)/" + Self.cacheFileName(for: song) }
            guard names[path] == nil else { return }
            names[path] = [song.artistName, song.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " - ")
        }
        guard let names = try? await reader.reduceDownloadedSongs(into: [String: String](), collect) else { return }
        await AudioCacheManager.shared.setDownloadDisplayNames(names)
        offlineCatalogNamesRegistered = true
        resumeOfflineCatalogNameWaiters(true)
    }

    /// 离线表一直没能对上账时的老路:为整库逐首算缓存路径,找出已下载的歌登记显示名。
    func registerDownloadNamesFromLibrary(downloadedPaths: Set<String>) async {
        let songs = songsProvider()
        let downloadedSongs = await Task.detached(priority: .utility) {
            songs.filter { song in
                autoreleasepool {
                    downloadedPaths.contains("\(song.sourceID)/" + CacheFileNamePolicy.make(
                        path: song.filePath, preferredExtension: song.fileFormat.rawValue
                    ))
                }
            }
        }.value
        await registerDownloadNames(for: downloadedSongs)
    }

    /// 等离线表那边把下载显示名登记完(启动时用);超时返回 false,调用方照旧整库登记。
    func waitForOfflineCatalogNames(timeout: Duration) async -> Bool {
        if offlineCatalogNamesRegistered { return true }
        return await withCheckedContinuation { continuation in
            offlineCatalogNameWaiters.append(continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.resumeOfflineCatalogNameWaiters(false)
            }
        }
    }

    private func resumeOfflineCatalogNameWaiters(_ registered: Bool) {
        let waiters = offlineCatalogNameWaiters
        offlineCatalogNameWaiters = []
        for waiter in waiters { waiter.resume(returning: registered) }
    }

    nonisolated static func offlineDownloadItems(
        entries: [AudioCacheManager.OfflineDownloadEntry],
        songs: [Song]
    ) -> [OfflineDownloadItem] {
        let entriesByPath = Dictionary(
            entries.map { ($0.path, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var countedPaths = Set<String>()
        var items: [OfflineDownloadItem] = []
        for song in songs {
            let path = "\(song.sourceID)/" + CacheFileNamePolicy.make(
                path: song.filePath,
                preferredExtension: song.isDiscImageTrack ? "iso" : song.fileFormat.rawValue
            )
            guard let entry = entriesByPath[path] else { continue }
            items.append(OfflineDownloadItem(
                song: song,
                byteCount: countedPaths.insert(path).inserted ? entry.byteCount : 0,
                playlistIDs: entry.playlistIDs,
                downloadedAt: entry.downloadedAt
            ))
        }
        return items.sorted {
            let lhs = $0.downloadedAt ?? .distantPast
            let rhs = $1.downloadedAt ?? .distantPast
            return lhs == rhs
                ? $0.song.title.localizedStandardCompare($1.song.title) == .orderedAscending
                : lhs > rhs
        }
    }

    /// 移除这些歌的离线下载。还被开着「始终保持离线」的歌单保持着的, 调用方要先
    /// 关掉那些歌单, 否则移除后会被重新下载。
    func removeOfflineDownloads(_ songs: [Song]) {
        for song in songs { removeOfflineDownload(song: song) }
    }

    func reconcileAutomaticPlaylistPins(
        _ desiredSongs: [AlwaysDownloadDesiredSong],
        generation: Int,
        excludedArtifactPaths: Set<String> = []
    ) async -> Set<String>? {
        guard generation >= automaticOfflineReconciliationGeneration else { return nil }
        automaticOfflineReconciliationGeneration = generation
        let nextDesired = Dictionary(
            desiredSongs.map { ($0.song.id, $0.song) },
            uniquingKeysWith: { _, latest in latest }
        )
        let prepared = await Task.detached(priority: .utility) {
            Self.prepareAutomaticOfflinePinReconciliation(desiredSongs)
        }.value
        // 被新一轮顶掉的核对不再进缓存管理器做整库检查。
        guard !Task.isCancelled,
              generation == automaticOfflineReconciliationGeneration else { return nil }
        guard let missingPaths = await AudioCacheManager.shared.reconcileAutomaticPlaylistPins(
            prepared.requests,
            generation: generation,
            excludedPaths: excludedArtifactPaths,
            preservedPaths: preservingAutomaticRefreshPaths
                .union(contentChangeProtectionPendingPaths)
        ) else { return nil }
        guard generation == automaticOfflineReconciliationGeneration else { return nil }
        let previousDesired = automaticPlaylistPinnedSongsByID
        automaticPlaylistPinnedSongsByID = nextDesired
        var missingSongIDs = Set<String>()
        for (index, desired) in desiredSongs.enumerated() {
            guard generation == automaticOfflineReconciliationGeneration else { return nil }
            let path = prepared.pathBySongID[desired.song.id]
                ?? audioCacheRelativePath(for: desired.song)
            if missingPaths.contains(path) {
                missingSongIDs.insert(desired.song.id)
                if offlineAudioSnapshots[desired.song.id]?.isDownloading != true {
                    setOfflineAudioSnapshot(.notCached, for: desired.song.id)
                }
            } else {
                setOfflineAudioSnapshot(OfflineAudioCacheSnapshot(
                    state: .pinned,
                    progress: nil,
                    byteCount: desired.song.fileSize > 0 ? desired.song.fileSize : nil,
                    errorMessage: nil
                ), for: desired.song.id)
            }
            if index.isMultiple(of: 128) {
                await Task.yield()
                guard generation == automaticOfflineReconciliationGeneration else { return nil }
            }
        }
        for song in previousDesired.values
        where automaticPlaylistPinnedSongsByID[song.id] == nil {
            guard generation == automaticOfflineReconciliationGeneration else { return nil }
            if offlineAudioSnapshots[song.id]?.isDownloading != true {
                await refreshOfflineAudioSnapshot(for: song)
                guard generation == automaticOfflineReconciliationGeneration else { return nil }
            }
        }
        return missingSongIDs
    }

    func reconcileAutomaticRefreshProtections(
        _ artifactPaths: Set<String>,
        generation: Int
    ) -> Bool {
        guard generation == automaticOfflineReconciliationGeneration else { return false }
        preservingAutomaticRefreshPaths = artifactPaths
        return true
    }

    /// 「始终保持离线」判断已有文件之前调用：逐个源跑一遍缓存作用域校验，账号或
    /// 内容根变过的源会在这里先把旧目录隔离掉（只改线路的会保留）。返回校验
    /// 通过、目录里现存文件都属于当前账号的源。
    func automaticOfflineVerifiedSourceIDs(_ sourceIDs: Set<String>) async -> Set<String> {
        var verified = Set<String>()
        for sourceID in sourceIDs {
            if await ensureAudioCacheScopeValidated(for: sourceID) {
                verified.insert(sourceID)
            }
        }
        return verified
    }

    func reconcileAutomaticOfflineProvenance(
        _ dispositionsByArtifactPath: [String: AutomaticOfflineRefreshDisposition],
        generation: Int
    ) async -> Set<String>? {
        guard generation >= automaticOfflineReconciliationGeneration else { return nil }
        automaticOfflineReconciliationGeneration = generation
        let untrustedPaths = Set(dispositionsByArtifactPath.compactMap { path, disposition in
            disposition == .discardUntrusted ? path : nil
        })
        let preservingPaths = Set(
            dispositionsByArtifactPath.compactMap { path, disposition in
                disposition == .preserveExisting ? path : nil
            }
        )
        preservingAutomaticRefreshPaths = preservingPaths

        // A newer reconciliation can immediately trust a path again. Older
        // generations are fenced after every suspension point and cannot later
        // delete a path that this generation accepted.
        let staleBlockedPaths = blockedUntrustedAudioCachePaths.filter {
            dispositionsByArtifactPath[$0] == nil
        }
        blockedUntrustedAudioCachePaths = staleBlockedPaths.union(untrustedPaths)

        // Current untrusted artifacts are isolated from every read immediately,
        // but their canonical inode is left in place until a verified staging
        // download atomically replaces it. This lets an already-open playback
        // lease finish without ever making the old account's bytes adoptable.
        let cleanupCandidates = staleBlockedPaths
        var remainingBlocked = untrustedPaths
        for path in cleanupCandidates {
            let isLeased = await AudioCacheManager.shared.isPathFamilyLeased(path: path)
            guard generation == automaticOfflineReconciliationGeneration else { return nil }
            if isLeased {
                remainingBlocked.insert(path)
                continue
            }
            guard generation == automaticOfflineReconciliationGeneration else { return nil }
            let target = FileManager.default
                .primuseDirectoryURL(for: .cachesDirectory)
                .appendingPathComponent(Self.audioCacheDirName)
                .appendingPathComponent(path)
            Self.removeCacheFileFamily(at: target)
            await AudioCacheManager.shared.refreshPathFamily(path: path)
            guard generation == automaticOfflineReconciliationGeneration else { return nil }
            if untrustedPaths.contains(path) {
                // Keep blocking reads until a verified replacement completes.
                remainingBlocked.insert(path)
            }
        }
        guard generation == automaticOfflineReconciliationGeneration else { return nil }
        preservingAutomaticRefreshPaths = preservingPaths
        blockedUntrustedAudioCachePaths = remainingBlocked
        return untrustedPaths
    }

    private nonisolated static func prepareAutomaticOfflinePinReconciliation(
        _ desiredSongs: [AlwaysDownloadDesiredSong]
    ) -> (requests: [AutomaticOfflinePinRequest], pathBySongID: [String: String]) {
        var pathBySongID: [String: String] = [:]
        var ownersByPath: [String: Set<String>] = [:]
        var expectedBytesByPath: [String: Int64] = [:]
        for desired in desiredSongs {
            let fileName = CacheFileNamePolicy.make(
                path: desired.song.filePath,
                preferredExtension: desired.song.fileFormat.rawValue
            )
            let path = "\(desired.song.sourceID)/\(fileName)"
            pathBySongID[desired.song.id] = path
            ownersByPath[path, default: []].formUnion(desired.playlistIDs)
            expectedBytesByPath[path] = max(
                expectedBytesByPath[path] ?? 0,
                desired.song.fileSize
            )
        }
        return (
            ownersByPath.map { path, playlistIDs in
                AutomaticOfflinePinRequest(
                    path: path,
                    playlistIDs: playlistIDs,
                    expectedByteCount: expectedBytesByPath[path] ?? 0
                )
            },
            pathBySongID
        )
    }

    func prepareAutomaticOfflineDownload(
        song: Song,
        forceRedownload: Bool,
        refreshDisposition: AutomaticOfflineRefreshDisposition = .none
    ) async -> Bool {
        guard await ensureAudioCacheScopeValidated(for: song.sourceID) else { return false }
        let relativePath = audioCacheRelativePath(for: song)
        if refreshDisposition == .preserveExisting {
            preservingAutomaticRefreshPaths.insert(relativePath)
        } else if refreshDisposition == .discardUntrusted {
            blockedUntrustedAudioCachePaths.insert(relativePath)
        }
        guard forceRedownload else { return true }
        // Never relabel bytes owned by an in-flight manual request as a newer
        // content revision. Let that shared transfer finish, then the serial
        // worker will retry this preparation and replace the stale file.
        guard offlineDownloadTasks[relativePath] == nil else { return false }
        let conflictingBackgroundTasks = backgroundAudioCacheTasks.values.filter {
            $0.taskKey == relativePath
        }
        if !conflictingBackgroundTasks.isEmpty {
            for record in conflictingBackgroundTasks { record.task.cancel() }
            return false
        }
        let target = cacheURL(for: song)
        Self.removeRefreshCacheFiles(at: target)
        if refreshDisposition == .discardUntrusted {
            setOfflineAudioSnapshot(.notCached, for: song.id)
        }
        return !Self.refreshCacheFilesExist(at: target)
    }

    func automaticOfflineRecoverableBytes(
        song: Song,
        refreshDisposition: AutomaticOfflineRefreshDisposition
    ) async -> Int64 {
        guard refreshDisposition == .discardUntrusted,
              await ensureAudioCacheScopeValidated(for: song.sourceID) else { return 0 }
        let relativePath = audioCacheRelativePath(for: song)
        guard !(await AudioCacheManager.shared.isPathFamilyLeased(path: relativePath)) else {
            return 0
        }
        let target = cacheURL(for: song)
        return AutomaticOfflineUntrustedCleanupPolicy.recoverableAllocatedBytes(
            for: target
        )
    }

    func downloadAutomaticallyForOffline(
        song: Song,
        playlistIDs: Set<String>,
        refreshDisposition: AutomaticOfflineRefreshDisposition = .none,
        artifactSignature: String
    ) async -> AutomaticOfflineDownloadResult {
        guard !playlistIDs.isEmpty else { return .cancelled }
        guard await ensureAudioCacheScopeValidated(for: song.sourceID) else {
            return .failed(
                kind: .sourceUnavailable,
                message: String(localized: "offline_download_failed")
            )
        }
        await waitForBackgroundAudioCache(for: song)
        guard !Task.isCancelled else { return .cancelled }
        let result = await waitForOfflineDownload(
            song,
            pinIntent: .playlists(playlistIDs),
            refreshDisposition: refreshDisposition,
            artifactSignature: artifactSignature
        )
        switch result {
        case .completed:
            return .completed
        case .cancelled:
            return .cancelled
        case .failed(let kind, let message, _):
            if kind.authenticationRequired {
                SourceAuthAlert.report(sourceID: song.sourceID, message: message)
            }
            return .failed(
                kind: kind,
                message: message
            )
        }
    }

    /// 播放恢复只需要普通缓存，不请求离线副本；同时加入的离线请求仍可独立固定文件。
    private func waitForOfflineDownload(
        _ song: Song,
        pinIntent: OfflineDownloadPinIntent?,
        refreshDisposition: AutomaticOfflineRefreshDisposition = .none,
        artifactSignature: String? = nil,
        compactsAfterPin: Bool = true
    ) async -> OfflineDownloadTransferResult {
        guard await ensureAudioCacheScopeValidated(for: song.sourceID) else {
            return .failed(
                kind: .sourceUnavailable,
                message: String(localized: "offline_download_failed")
            )
        }
        // Manual requests have no artifact signature to join the offline task
        // registry, so wait for any existing prefetch before creating a writer.
        if artifactSignature == nil {
            await waitForBackgroundAudioCache(for: song)
            guard !Task.isCancelled else { return .cancelled }
        }
        let handle = offlineDownloadTask(
            for: song,
            requestsOfflineCopy: pinIntent != nil,
            refreshDisposition: refreshDisposition,
            artifactSignature: artifactSignature
        )
        return await withTaskCancellationHandler {
            let result = await handle.task.value
            guard !Task.isCancelled else { return .cancelled }
            if let pinIntent, case .completed(let byteCount) = result {
                guard await applyOfflinePin(
                    pinIntent,
                    song: song,
                    byteCount: byteCount
                ) else {
                    return .failed(kind: .transient, message: String(localized: "offline_download_failed"),
                                   category: .storage)
                }
                if compactsAfterPin, !Task.isCancelled {
                    await compactOfflineArtifactIfNeeded(for: song)
                }
            }
            return result
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelOfflineDownloadRequest(
                    taskKey: handle.taskKey,
                    requesterID: handle.requesterID
                )
            }
        }
    }

    private func offlineDownloadTask(
        for song: Song,
        requestsOfflineCopy: Bool,
        refreshDisposition: AutomaticOfflineRefreshDisposition = .none,
        artifactSignature: String? = nil
    ) -> OfflineDownloadTaskHandle {
        let requesterID = UUID()
        let taskKey = audioCacheRelativePath(for: song)
        if artifactSignature != nil,
           backgroundAudioCacheTasks.values.contains(where: { $0.taskKey == taskKey }) {
            let deferred = Task<OfflineDownloadTransferResult, Never> {
                .failed(
                    kind: .transient,
                    message: String(localized: "offline_wait_background_transfer")
                )
            }
            return OfflineDownloadTaskHandle(
                task: deferred,
                requesterID: requesterID,
                taskKey: taskKey
            )
        }
        if var record = offlineDownloadTasks[taskKey] {
            guard AutomaticOfflineTaskJoinPolicy.canJoin(
                existingArtifactSignature: record.artifactSignature,
                existingDisposition: record.refreshDisposition,
                requestedArtifactSignature: artifactSignature,
                requestedDisposition: refreshDisposition
            ) else {
                let deferred = Task<OfflineDownloadTransferResult, Never> {
                    .failed(
                        kind: .transient,
                        message: String(localized: "offline_wait_incompatible_transfer")
                    )
                }
                return OfflineDownloadTaskHandle(
                    task: deferred,
                    requesterID: requesterID,
                    taskKey: taskKey
                )
            }
            record.requestsOfflineCopy[requesterID] = requestsOfflineCopy
            offlineDownloadTasks[taskKey] = record
            plog("↩️ Offline: join existing download '\(song.title)'")
            return OfflineDownloadTaskHandle(
                task: record.task,
                requesterID: requesterID,
                taskKey: taskKey
            )
        }

        let runID = UUID()
        let task: Task<OfflineDownloadTransferResult, Never> = Task { @MainActor [weak self] in
            guard let self else { return .cancelled }
            let result = await self.performOfflineDownload(
                song,
                refreshDisposition: refreshDisposition,
                offlineRunID: runID
            )
            let requestedOffline = self.hasOfflineCopyRequest(path: taskKey, runID: runID)
            self.finishOfflineDownloadTask(taskKey: taskKey, runID: runID)
            if requestedOffline, case .completed = result {
                self.cacheOfflineCompanions(for: song)
            }
            return result
        }
        offlineDownloadTasks[taskKey] = OfflineDownloadTaskRecord(
            id: runID,
            task: task,
            requestsOfflineCopy: [requesterID: requestsOfflineCopy],
            refreshDisposition: refreshDisposition,
            artifactSignature: artifactSignature
        )
        return OfflineDownloadTaskHandle(
            task: task,
            requesterID: requesterID,
            taskKey: taskKey
        )
    }

    private func cancelOfflineDownloadRequest(
        taskKey: String,
        requesterID: UUID
    ) {
        guard var record = offlineDownloadTasks[taskKey] else { return }
        record.requestsOfflineCopy.removeValue(forKey: requesterID)
        guard !record.requestsOfflineCopy.isEmpty else {
            record.task.cancel()
            offlineDownloadTasks[taskKey] = nil
            return
        }
        offlineDownloadTasks[taskKey] = record
    }

    private func hasOfflineCopyRequest(path: String, runID: UUID?) -> Bool {
        guard let runID, let record = offlineDownloadTasks[path], record.id == runID else { return false }
        return record.requestsOfflineCopy.values.contains(true)
    }

    private func applyOfflinePin(
        _ pinIntent: OfflineDownloadPinIntent,
        song: Song,
        byteCount: Int64?
    ) async -> Bool {
        let relativePath = audioCacheRelativePath(for: song)
        await registerDownloadNames(for: [song])
        let installed: Bool
        switch pinIntent {
        case .manual:
            installed = await AudioCacheManager.shared.pin(
                path: relativePath,
                byteCount: byteCount
            )
        case .playlists(let playlistIDs):
            guard !AudioCacheManager.shared.downloadStore.wasExternallyRemoved(relativePath) else { return false }
            installed = await AudioCacheManager.shared.pin(
                path: relativePath,
                byteCount: byteCount,
                forPlaylistIDs: playlistIDs
            )
        }
        guard installed else {
            await refreshOfflineAudioSnapshot(for: song)
            return false
        }
        setOfflineAudioSnapshot(OfflineAudioCacheSnapshot(
            state: .pinned,
            progress: nil,
            byteCount: byteCount,
            errorMessage: nil
        ), for: song.id)
        return true
    }

    private func finishOfflineDownloadTask(taskKey: String, runID: UUID) {
        guard offlineDownloadTasks[taskKey]?.id == runID else { return }
        offlineDownloadTasks[taskKey] = nil
    }

    /// A downloaded song should still show its artwork and lyrics without a
    /// network. Server libraries only hand those out when a row scrolls into
    /// view or the song plays, so fetch them into the local caches now. Only
    /// the source's own lyrics document is read — never online scraping.
    private func cacheOfflineCompanions(for song: Song) {
        Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
            let sourceType = try? await self.sourcesProvider()
                .first(where: { $0.id == song.sourceID })?.type
            if LyricsAuthoritativeSourcePolicy.supportsServerDocument(sourceType),
               await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id) == nil {
                _ = await LyricsLoader.refreshFromSource(
                    for: song,
                    sourceType: sourceType,
                    sourceManager: self,
                    trigger: .initial
                )
            }
            if let reference = song.coverArtFileName, !reference.isEmpty,
               await MetadataAssetStore.shared.cachedCoverData(forSongID: song.id) == nil {
                // Resolving through the view's loader writes the same
                // song-ID mirror a visible cover would.
                _ = await CachedArtworkView.resolveImage(
                    coverRef: reference,
                    songID: song.id,
                    size: 64,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat,
                    sourceManager: self
                )
            }
        }
    }

    // MARK: - 离线缓存音质

    /// 离线下载完成并固定之后, 按离线音质与格式设置在本机转换副本。
    /// 设置是原始音质、格式不需要转、转换失败时原文件保持原样。整轨 CUE 的
    /// 各分轨共用一个文件, 同一路径的转换只跑一份。返回省下的字节数。
    @discardableResult
    private func compactOfflineArtifactIfNeeded(for song: Song) async -> Int64? {
        let settings = PlaybackSettings.load()
        let preference = settings.offlineDownloadQuality
        guard case .compact(let bitRateKbps) = OfflineDownloadQualityPolicy.plan(
            preference: preference,
            format: song.codecFormat,
            isStreamDescriptor: song.isStreamDescriptor,
            isStandaloneMusicVideo: song.isStandaloneMusicVideo,
            isCueTrack: song.isCueTrack,
            sourceBitRateKbps: song.bitRate,
            fileSize: song.fileSize,
            duration: song.duration
        ) else { return nil }
        let relativePath = audioCacheRelativePath(for: song)
        if let running = offlineCompactionTasks[relativePath] {
            _ = await running.task.value
            return nil
        }
        let id = UUID()
        let task = Task { @MainActor [weak self] () -> Int64? in
            guard let self else { return nil }
            return await self.performOfflineCompaction(
                song: song,
                relativePath: relativePath,
                bitRateKbps: bitRateKbps,
                format: settings.offlineDownloadFormat
            )
        }
        offlineCompactionTasks[relativePath] = OfflineCompactionTaskRecord(id: id, task: task)
        let savedBytes = await task.value
        if offlineCompactionTasks[relativePath]?.id == id {
            offlineCompactionTasks[relativePath] = nil
        }
        return savedBytes
    }

    private func performOfflineCompaction(
        song: Song,
        relativePath: String,
        bitRateKbps: Int,
        format: StreamTranscodeFormat
    ) async -> Int64? {
        guard await ensureAudioCacheScopeValidated(for: song.sourceID),
              compactionMayTouch(relativePath, sourceID: song.sourceID),
              await AudioCacheManager.shared.isPinned(path: relativePath) else { return nil }
        let canonical = audioCacheTargetURL(for: song)
        let compactURL = OfflineCompactArtifact.url(forCanonical: canonical)
        let expectedSize = song.fileSize
        let source = await Task.detached(priority: .utility) {
            Self.offlineCompactionSourceState(
                canonical: canonical,
                compact: compactURL,
                expectedSize: expectedSize
            )
        }.value
        // 原文件已经不在(早就转过了)或不完整: 没有可转的。
        guard let original = source.original, !Task.isCancelled else { return nil }

        if let record = source.compactRecord,
           record.originalByteCount == original.byteCount,
           record.bitRateKbps == bitRateKbps,
           record.format == format {
            // 副本早就转好了, 只是当时原文件正被播放没删掉。
            await removeSupersededOfflineOriginal(
                path: relativePath,
                originalByteCount: original.byteCount
            )
            return nil
        }

        // 转换期间占着这组文件: 不被当成可回收的缓存, 换账号的整目录隔离也会等它。
        guard let lease = await AudioCacheManager.shared.acquirePathFamilyLease(path: relativePath) else {
            return nil
        }
        defer {
            Task { await AudioCacheManager.shared.releasePathFamilyLease(lease) }
        }

        let startedAt = Date()
        let isCueTrack = song.isCueTrack
        let duration = song.duration
        let encoding = Task.detached(priority: .utility) {
            try await OfflineAudioCompactor.encode(
                original: canonical,
                originalByteCount: original.byteCount,
                targetKbps: bitRateKbps,
                format: format,
                expectedDuration: isCueTrack ? nil : duration
            )
        }
        let output: OfflineAudioCompactor.Output
        do {
            output = try await withTaskCancellationHandler {
                try await encoding.value
            } onCancel: {
                encoding.cancel()
            }
        } catch {
            if !(error is CancellationError) {
                plog("ℹ️ Offline compaction kept the original for '\(song.title)': \(String(describing: error))")
            }
            return nil
        }

        // 取消检查与安装之间没有挂起点: 移除下载、停用源这些都在主 actor 上先取消
        // 这个任务, 已取消的转换绝不会再装出一份没人认领的副本。
        guard !Task.isCancelled, compactionMayTouch(relativePath, sourceID: song.sourceID) else {
            try? FileManager.default.removeItem(at: output.url)
            return nil
        }
        do {
            try OfflineCompactArtifact.install(
                staging: output.url,
                at: compactURL,
                record: output.record
            )
        } catch {
            try? FileManager.default.removeItem(at: output.url)
            plog("⚠️ Offline compaction install failed for '\(song.title)': \(String(describing: error))")
            return nil
        }

        let outcome = await AudioCacheManager.shared.finishOfflineCompaction(
            path: relativePath,
            lease: lease,
            originalByteCount: original.byteCount,
            originalModifiedAt: original.modifiedAt
        )
        switch outcome {
        case .abandoned:
            plog("↩️ Offline compaction discarded for '\(song.title)': download removed or replaced meanwhile")
            return nil
        case .keptOriginal:
            scheduleSupersededOfflineOriginalRetry(
                path: relativePath,
                originalByteCount: original.byteCount
            )
        case .replacedOriginal:
            supersededOfflineOriginalByteCounts[relativePath] = nil
        }
        let allocated = fileSize(at: compactURL)
        setOfflineAudioSnapshot(OfflineAudioCacheSnapshot(
            state: .pinned,
            progress: nil,
            byteCount: allocated ?? output.byteCount,
            errorMessage: nil
        ), for: song.id)
        plog(String(
            format: "🗜 Offline: '%@' saved as %@ %ldkbps %lldKB → %lldKB elapsed=%.1fs%@",
            song.title,
            format.displayName,
            output.encodedBitRate / 1000,
            original.byteCount / 1024,
            output.byteCount / 1024,
            Date().timeIntervalSince(startedAt),
            outcome == .keptOriginal ? " (original in use, removed later)" : ""
        ))
        return max(0, original.byteCount - output.byteCount)
    }

    // MARK: 下载全部封面和歌词

    /// 「下载全部封面和歌词」要做的事(#346):本机还没存下的封面和歌词。服务器源的封面和歌词平时要在
    /// 界面上显示过、或者放过才存到本机,Spotlight 缩略图、断网时都用不上。
    struct CompanionAssetPlan: Sendable {
        /// 每组是同一个源、同一个封面引用的歌:取第一首,其余直接指到同一份内容。
        var coverGroups: [[Song]]
        // crash-pattern: allow library-array-property transient explicit user-triggered missing-lyrics download plan released when download ends
        var lyricsSongs: [Song]
        var collectionArtwork: [CompanionCollectionArtwork] = []
        /// 封面库现在的张数与大小,估算下载完会占多大。
        var existingCoverCount: Int
        var existingCoverBytes: Int64

        var coverCount: Int { coverGroups.count + collectionArtwork.count }
        var isEmpty: Bool { itemCount == 0 }
        var itemCount: Int { coverCount + lyricsSongs.count }

        var projectedCoverBytes: Int64 {
            ArtworkStoreLimitPolicy.projectedBytes(
                existingBytes: existingCoverBytes,
                existingCount: existingCoverCount,
                additionalCount: coverCount
            )
        }
    }

    struct CompanionCollectionArtwork: Sendable, Hashable {
        let sourceID: String
        let reference: String
        var artistCacheID: String? = nil
    }

    struct CompanionAssetProgress: Equatable, Sendable {
        var completed: Int
        var total: Int
        var coversSaved: Int
        var lyricsSaved: Int
        var unavailable: Int = 0
        var failed: Int = 0
        var cancelled: Bool = false

        var succeeded: Bool { !cancelled && completed == total && failed == 0 }
    }

    /// 挑出本机还没存下的封面与歌词。只查文件在不在,不联网;整库几万首也只是一轮目录查询。
    nonisolated static func companionAssetPlan(
        for songs: [Song], artists: [Artist] = [], playlists: [Playlist] = [],
        store: MetadataAssetStore = .shared
    ) throws -> CompanionAssetPlan {
        try Task.checkCancellation()
        var groupIndex: [String: Int] = [:]
        var coverGroups: [[Song]] = []
        var lyricsSongs: [Song] = []
        for song in songs {
            try Task.checkCancellation()
            guard song.sourceID != AppleMusicLibraryIdentity.sourceID else { continue }
            if let reference = song.coverArtFileName, !reference.isEmpty,
               !CachedArtworkView.shouldIgnoreGenericFolderCover(ref: reference, filePath: song.filePath),
               !hasStoredCover(song, reference: reference, store: store) {
                let key = song.sourceID + "\u{1F}" + reference
                if let index = groupIndex[key] {
                    coverGroups[index].append(song)
                } else {
                    groupIndex[key] = coverGroups.count
                    coverGroups.append([song])
                }
            }
            if !PodcastPlaybackSong.isEpisode(song),
               !store.hasCachedLyricsFile(forSongID: song.id),
               !store.hasConfirmedSourceLyricsAbsence(for: song),
               !(song.lyricsFileName.map { store.hasLyricsFile(named: $0) } ?? false) {
                lyricsSongs.append(song)
            }
        }
        var collectionArtwork: [CompanionCollectionArtwork] = []
        var seen = Set<CompanionCollectionArtwork>()
        for artist in artists {
            try Task.checkCancellation()
            guard let reference = artist.thumbnailPath,
                  let owned = SourceOwnedArtworkReference.resolve(reference),
                  owned.sourceID != AppleMusicLibraryIdentity.sourceID else { continue }
            let baseID = SubsonicArtistArtworkRequest.cacheID(artistID: artist.id, reference: reference)
            let fullID = ArtistArtworkResolutionPolicy.cacheID(baseID: baseID, maximumPixels: 1536)
            guard !store.hasReadableArtistImage(forArtistID: baseID),
                  !store.hasReadableArtistImage(forArtistID: fullID) else { continue }
            let item = CompanionCollectionArtwork(sourceID: owned.sourceID, reference: owned.reference, artistCacheID: baseID)
            if seen.insert(item).inserted { collectionArtwork.append(item) }
        }
        for playlist in playlists {
            try Task.checkCancellation()
            guard !playlist.isDeleted, playlist.hasDedicatedCoverArt, let reference = playlist.coverArtPath,
                  let sourceID = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlist.id)?.sourceID,
                  sourceID != AppleMusicLibraryIdentity.sourceID,
                  !store.hasFreshSourceCover(sourceID: sourceID, reference: reference, maximumPixels: 480, checksAge: false),
                  groupIndex[sourceID + "\u{1F}" + reference] == nil else { continue }
            let item = CompanionCollectionArtwork(sourceID: sourceID, reference: reference)
            if seen.insert(item).inserted { collectionArtwork.append(item) }
        }
        let usage = try store.artworkContentUsage()
        return CompanionAssetPlan(
            coverGroups: coverGroups,
            lyricsSongs: lyricsSongs,
            collectionArtwork: collectionArtwork,
            existingCoverCount: usage.count,
            existingCoverBytes: usage.bytes
        )
    }

    private nonisolated static func hasStoredCover(
        _ song: Song,
        reference: String,
        store: MetadataAssetStore
    ) -> Bool {
        if SourceArtworkPolicy.cacheID(sourceID: song.sourceID, reference: reference, maximumPixels: 480) != nil {
            let hasSharedCover = store.hasFreshSourceCover(sourceID: song.sourceID, reference: reference,
                                                         maximumPixels: 480, checksAge: false)
            if hasSharedCover {
                return store.hasReadableCoverFile(named: store.expectedCoverFileName(for: song.id))
            }
            return store.hasEmbeddedSourceCover(songID: song.id, sourceID: song.sourceID, reference: reference)
        }
        if MetadataAssetStore.isLocalCoverFileName(reference), store.hasReadableCoverFile(named: reference) {
            return true
        }
        return store.hasReadableCoverFile(named: store.expectedCoverFileName(for: song.id))
    }

    /// 一次只跑一轮。离开 App 之后照常接着下(iOS 26 起系统给一张能看进度、能停止的卡片)。
    func startCompanionAssetDownload(_ plan: CompanionAssetPlan) {
        guard companionAssetTask == nil, !plan.isEmpty else { return }
        lastCompanionAssetResult = nil
        companionAssetProgress = CompanionAssetProgress(
            completed: 0,
            total: plan.itemCount,
            coversSaved: 0,
            lyricsSaved: 0
        )
        companionAssetTask = Task { @MainActor [weak self] in
            await self?.runCompanionAssetDownload(plan)
        }
    }

    func cancelCompanionAssetDownload() {
        companionAssetProgress?.cancelled = true
        companionAssetTask?.cancel()
    }

    private enum CompanionAssetItem: Sendable {
        case cover([Song])
        case collection(CompanionCollectionArtwork)
        case lyrics(Song)

        var sourceID: String {
            switch self {
            case .cover(let songs): songs.first?.sourceID ?? ""
            case .collection(let artwork): artwork.sourceID
            case .lyrics(let song): song.sourceID
            }
        }
    }

    private func runCompanionAssetDownload(_ plan: CompanionAssetPlan) async {
        let backgroundRun = OfflineBatchBackgroundRun(
            title: String(localized: "companion_assets_download_in_progress"),
            totalCount: plan.itemCount
        )
        backgroundRun.begin { [weak self] in
            self?.cancelCompanionAssetDownload()
        }
        defer {
            companionAssetProgress?.cancelled = Task.isCancelled
            let result = companionAssetProgress
            lastCompanionAssetResult = result
            companionAssetProgress = nil
            companionAssetTask = nil
            backgroundRun.end(success: result?.succeeded == true)
            if (result?.coversSaved ?? 0) > 0 {
                onCompanionArtworkDownloaded?()
            }
        }
        // 各个源轮流排:几个源一起下时谁也不会被一个大曲库堵在后面,一个源上同时也只有一两条。
        guard let items = try? await Self.interleavedCompanionItems(plan) else { return }
        plog("📥 Companion assets: covers=\(plan.coverGroups.count) collections=\(plan.collectionArtwork.count) lyrics=\(plan.lyricsSongs.count)")
        await withTaskGroup(of: CompanionAssetOutcome.self) { group in
            var next = 0

            // 停下来之后不再排新的,手头这几条做完就收。
            func enqueueNext() {
                guard next < items.count, !Task.isCancelled else { return }
                let item = items[next]
                next += 1
                _ = group.addTaskUnlessCancelled {
                    await self.processCompanionAsset(item)
                }
            }

            for _ in 0..<Self.companionAssetConcurrency { enqueueNext() }
            while let outcome = await group.next() {
                if Task.isCancelled && !outcome.savedCover && !outcome.savedLyrics && !outcome.unavailable { continue }
                companionAssetProgress?.completed += 1
                if outcome.savedCover { companionAssetProgress?.coversSaved += 1 }
                if outcome.savedLyrics { companionAssetProgress?.lyricsSaved += 1 }
                if outcome.unavailable { companionAssetProgress?.unavailable += 1 }
                if !outcome.savedCover && !outcome.savedLyrics && !outcome.unavailable {
                    companionAssetProgress?.failed += 1
                }
                backgroundRun.recordSongFinished()
                enqueueNext()
            }
        }
        plog(
            "📥 Companion assets done: covers=\(companionAssetProgress?.coversSaved ?? 0) "
                + "lyrics=\(companionAssetProgress?.lyricsSaved ?? 0) unavailable=\(companionAssetProgress?.unavailable ?? 0) "
                + "failed=\(companionAssetProgress?.failed ?? 0) cancelled=\(Task.isCancelled)"
        )
    }

    @concurrent
    private static func interleavedCompanionItems(_ plan: CompanionAssetPlan) async throws -> [CompanionAssetItem] {
        var order: [String] = []
        var bySource: [String: [CompanionAssetItem]] = [:]
        func append(_ item: CompanionAssetItem) throws {
            try Task.checkCancellation()
            let id = item.sourceID
            if bySource[id] == nil { order.append(id) }
            bySource[id, default: []].append(item)
        }
        for songs in plan.coverGroups { try append(.cover(songs)) }
        for artwork in plan.collectionArtwork { try append(.collection(artwork)) }
        for song in plan.lyricsSongs { try append(.lyrics(song)) }

        var result: [CompanionAssetItem] = []
        result.reserveCapacity(plan.itemCount)
        var cursor = 0
        while !order.isEmpty {
            try Task.checkCancellation()
            for id in order {
                if let queue = bySource[id] { result.append(queue[cursor]) }
            }
            cursor += 1
            order.removeAll { cursor == bySource[$0]?.count }
        }
        return result
    }

    private struct CompanionAssetOutcome: Sendable {
        var savedCover = false
        var savedLyrics = false
        var unavailable = false
    }

    private func processCompanionAsset(_ item: CompanionAssetItem) async -> CompanionAssetOutcome {
        guard !Task.isCancelled else { return CompanionAssetOutcome() }
        switch item {
        case .cover(let songs):
            return CompanionAssetOutcome(savedCover: await downloadCompanionCover(songs))
        case .collection(let artwork):
            return CompanionAssetOutcome(savedCover: await downloadCompanionCollectionArtwork(artwork))
        case .lyrics(let song):
            switch await LyricsLoader.cacheSourceProvidedLyrics(for: song, sourceManager: self) {
            case .saved: return CompanionAssetOutcome(savedLyrics: true)
            case .absent, .unsupported: return CompanionAssetOutcome(unavailable: true)
            case .failed: return CompanionAssetOutcome()
            }
        }
    }

    private func downloadCompanionCollectionArtwork(_ artwork: CompanionCollectionArtwork) async -> Bool {
        if let artistID = artwork.artistCacheID {
            guard let data = await artworkData(for: artwork.reference, sourceID: artwork.sourceID,
                maximumBytes: CachedArtworkView.maximumSourceArtworkBytes, purpose: .thumbnail),
                  !Task.isCancelled else { return false }
            let image = await Task.detached(priority: .utility) {
                guard !SourceArtworkDataValidator.isDefaultArtistPlaceholder(data) else { return Data?.none }
                return CachedArtworkView.staticCoverCacheData(from: data)
            }.value
            guard !Task.isCancelled, let image else { return false }
            return await MetadataAssetStore.shared.storeArtistImage(image, forArtistID: artistID) != nil
        }
        _ = await CachedArtworkView.resolveImage(coverRef: artwork.reference, songID: nil, size: 64,
            sourceID: artwork.sourceID, filePath: nil, fileFormat: nil, sourceManager: self)
        return MetadataAssetStore.shared.hasFreshSourceCover(sourceID: artwork.sourceID,
            reference: artwork.reference, maximumPixels: 480, checksAge: false)
    }

    /// 取第一首的封面(和界面上显示时同一条路,存成按歌曲 ID 的镜像),同组其余几首直接指到同一份内容。
    @concurrent
    private func downloadCompanionCover(_ songs: [Song]) async -> Bool {
        guard let first = songs.first, let reference = first.coverArtFileName else { return false }
        _ = await CachedArtworkView.resolveImage(
            coverRef: reference,
            songID: first.id,
            size: 64,
            sourceID: first.sourceID,
            filePath: first.filePath,
            fileFormat: first.fileFormat,
            sourceManager: self
        )
        guard !Task.isCancelled else { return false }
        let store = MetadataAssetStore.shared
        if store.hasEmbeddedSourceCover(songID: first.id, sourceID: first.sourceID, reference: reference),
           let data = store.displayCoverData(songID: first.id, reference: reference) {
            for song in songs.dropFirst() {
                guard !Task.isCancelled else { return false }
                let ticket = await store.beginArtworkLoad(songID: song.id, sourceID: song.sourceID, reference: reference)
                guard await store.cacheEmbeddedSourceCover(data, songID: song.id, sourceID: song.sourceID,
                    reference: reference, ticket: ticket) else { return false }
            }
            return true
        }
        let scopedKeys = [SubsonicArtworkPolicy.fullResolutionPixels, SubsonicArtworkPolicy.thumbnailPixels]
            .compactMap { SourceArtworkPolicy.cacheID(sourceID: first.sourceID, reference: reference, maximumPixels: $0) }
        let mirror: String
        if !scopedKeys.isEmpty {
            guard store.hasFreshSourceCover(sourceID: first.sourceID, reference: reference, maximumPixels: 480, checksAge: false) else { return false }
            guard let cached = store.freshSourceCoverFileName(sourceID: first.sourceID, reference: reference, maximumPixels: 480, checksAge: false) else { return false }
            mirror = cached
        } else {
            mirror = store.expectedCoverFileName(for: first.id)
        }
        guard store.hasReadableCoverFile(named: mirror) else {
            return Self.hasStoredCover(first, reference: reference, store: store)
        }
        if songs.count > 1 || !scopedKeys.isEmpty,
           let identifier = store.coverContentIdentifier(named: mirror),
           identifier.hasPrefix("sha256:") {
            let contentKey = String(identifier.dropFirst("sha256:".count))
            for song in songs.dropFirst(scopedKeys.isEmpty ? 1 : 0) {
                guard !Task.isCancelled else { return false }
                if !scopedKeys.isEmpty, let data = store.readCoverData(named: mirror) {
                    let ticket = await store.beginArtworkLoad(songID: song.id, sourceID: song.sourceID, reference: reference)
                    await store.cacheSourceCover(data, songID: song.id, sourceID: song.sourceID, reference: reference,
                                                 maximumPixels: mirror == store.expectedCoverFileName(for: scopedKeys[0]) ? 1536 : 480,
                                                 ticket: ticket)
                } else {
                    _ = store.linkCoverContentIfPresent(contentKey, forSongID: song.id)
                }
            }
        }
        return true
    }

    // MARK: 转换已缓存的歌曲

    struct OfflineCompactionSweepProgress: Equatable, Sendable {
        var completed: Int
        var total: Int
        var convertedCount: Int
        var savedBytes: Int64
    }

    /// 把已经离线、仍是原文件的歌按当前「离线缓存音质」逐首转换。改了设置之后,
    /// 不必重新下载就能腾出空间。一次只跑一轮, 一次只转一首。
    func startOfflineCompactionSweep() {
        guard offlineCompactionSweepTask == nil,
              PlaybackSettings.load().offlineDownloadQuality != .original else { return }
        lastOfflineCompactionSweepResult = nil
        offlineCompactionSweepProgress = OfflineCompactionSweepProgress(
            completed: 0,
            total: 0,
            convertedCount: 0,
            savedBytes: 0
        )
        offlineCompactionSweepTask = Task { @MainActor [weak self] in
            await self?.runOfflineCompactionSweep()
        }
    }

    /// 停在当前这首转完之后。
    func cancelOfflineCompactionSweep() {
        offlineCompactionSweepTask?.cancel()
    }

    private func runOfflineCompactionSweep() async {
        defer {
            lastOfflineCompactionSweepResult = offlineCompactionSweepProgress
            offlineCompactionSweepProgress = nil
            offlineCompactionSweepTask = nil
        }
        let preference = PlaybackSettings.load().offlineDownloadQuality
        let pinnedPaths = await AudioCacheManager.shared.pinnedRelativePaths()
        let candidates = await catalogOfflineCompactionSweepCandidates(
            pinnedPaths: pinnedPaths, preference: preference
        ) ?? Self.offlineCompactionSweepCandidates(songs: songsProvider(), pinnedPaths: pinnedPaths, preference: preference)
        guard !Task.isCancelled else { return }
        offlineCompactionSweepProgress?.total = candidates.count
        plog("🗜 Offline compaction sweep: \(candidates.count) pinned originals to convert")
        for song in candidates {
            guard !Task.isCancelled else { break }
            let savedBytes = await compactOfflineArtifactIfNeeded(for: song)
            offlineCompactionSweepProgress?.completed += 1
            if let savedBytes {
                offlineCompactionSweepProgress?.convertedCount += 1
                offlineCompactionSweepProgress?.savedBytes += savedBytes
            }
        }
    }

    /// 目录可读时在主线程外流式走整库(含停用源、库内顺序),只留已固定离线原文件的压缩候选。
    private func catalogOfflineCompactionSweepCandidates(
        pinnedPaths: Set<String>,
        preference: StreamQualityPreference
    ) async -> [Song]? {
        guard let reader = catalogReaderProvider() else { return nil }
        guard !pinnedPaths.isEmpty else { return [] }
        struct Accumulator: Sendable {
            var seenPaths = Set<String>()
            // crash-pattern: allow library-array-property bounded by pinnedPaths.count (locally downloaded offline originals on disk)
            var candidates: [Song] = []
        }
        do {
            return try await reader.reduceSongs(.everything, into: Accumulator()) { accumulator, song in
                if let path = Self.offlineCompactionSweepPath(
                    for: song, pinnedPaths: pinnedPaths, preference: preference, seenPaths: accumulator.seenPaths
                ) {
                    accumulator.seenPaths.insert(path)
                    accumulator.candidates.append(song)
                }
                return true
            }.candidates
        } catch {
            plog("📚 catalog offline compaction scan failed, using memory: \(error)")
            return nil
        }
    }

    /// 一首歌是不是压缩候选:返回它的缓存相对路径(与 `offlineCompactionSweepCandidates` 同一套判断)。
    private nonisolated static func offlineCompactionSweepPath(
        for song: Song,
        pinnedPaths: Set<String>,
        preference: StreamQualityPreference,
        seenPaths: Set<String>
    ) -> String? {
        guard case .compact = OfflineDownloadQualityPolicy.plan(
            preference: preference,
            format: song.codecFormat,
            isStreamDescriptor: song.isStreamDescriptor,
            isStandaloneMusicVideo: song.isStandaloneMusicVideo,
            isCueTrack: song.isCueTrack,
            sourceBitRateKbps: song.bitRate,
            fileSize: song.fileSize,
            duration: song.duration
        ) else { return nil }
        let fileName = CacheFileNamePolicy.make(
            path: song.filePath,
            preferredExtension: song.isDiscImageTrack ? "iso" : song.fileFormat.rawValue
        )
        let path = "\(song.sourceID)/\(fileName)"
        guard pinnedPaths.contains(path), !seenPaths.contains(path) else { return nil }
        let original = audioCacheDirectoryURL(for: song.sourceID).appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: original.path) else { return nil }
        return path
    }

    /// 已离线固定、原文件还在、按当前设置该转的歌; 同一个文件(整轨 CUE)只留一首。
    private nonisolated static func offlineCompactionSweepCandidates(
        songs: [Song],
        pinnedPaths: Set<String>,
        preference: StreamQualityPreference
    ) -> [Song] {
        guard !pinnedPaths.isEmpty else { return [] }
        var seenPaths = Set<String>()
        var candidates: [Song] = []
        for song in songs {
            guard case .compact = OfflineDownloadQualityPolicy.plan(
                preference: preference,
                format: song.codecFormat,
                isStreamDescriptor: song.isStreamDescriptor,
                isStandaloneMusicVideo: song.isStandaloneMusicVideo,
                isCueTrack: song.isCueTrack,
                sourceBitRateKbps: song.bitRate,
                fileSize: song.fileSize,
                duration: song.duration
            ) else { continue }
            let fileName = CacheFileNamePolicy.make(
                path: song.filePath,
                preferredExtension: song.isDiscImageTrack ? "iso" : song.fileFormat.rawValue
            )
            let path = "\(song.sourceID)/\(fileName)"
            guard pinnedPaths.contains(path), !seenPaths.contains(path) else { continue }
            let original = audioCacheDirectoryURL(for: song.sourceID).appendingPathComponent(fileName)
            guard FileManager.default.fileExists(atPath: original.path) else { continue }
            seenPaths.insert(path)
            candidates.append(song)
        }
        return candidates
    }

    /// 这组文件此刻还能不能由转换来改: 读缓存被禁、来历不明、正在保留旧版本
    /// 等新内容的路径都不碰。
    private func compactionMayTouch(_ relativePath: String, sourceID: String) -> Bool {
        audioCacheReadsAreAllowed(for: sourceID)
            && !blockedUntrustedAudioCachePaths.contains(relativePath)
            && !preservingAutomaticRefreshPaths.contains(relativePath)
            && !contentChangeProtectionPendingPaths.contains(relativePath)
    }

    private struct OfflineCompactionSourceState: Sendable {
        struct Original: Sendable {
            let byteCount: Int64
            let modifiedAt: Date?
        }
        let original: Original?
        let compactRecord: OfflineCompactArtifactRecord?
    }

    private nonisolated static func offlineCompactionSourceState(
        canonical: URL,
        compact: URL,
        expectedSize: Int64
    ) -> OfflineCompactionSourceState {
        var original: OfflineCompactionSourceState.Original?
        if isUsableCacheFile(at: canonical, expectedSize: expectedSize),
           let attributes = try? FileManager.default.attributesOfItem(atPath: canonical.path),
           let size = (attributes[.size] as? NSNumber)?.int64Value,
           size > 0 {
            original = .init(byteCount: size, modifiedAt: attributes[.modificationDate] as? Date)
        }
        let record = FileManager.default.fileExists(atPath: compact.path)
            ? OfflineCompactArtifact.readRecord(at: compact)
            : nil
        return OfflineCompactionSourceState(original: original, compactRecord: record)
    }

    /// 副本装好时原文件正被播放而留下的, 在这组文件没人用之后补删。播放放开
    /// 文件时会再来一次; 刚下完、下载那把锁还没放开的情况由一次延迟重试接住。
    private func removeSupersededOfflineOriginal(
        path: String,
        originalByteCount: Int64,
        retriesWhenInUse: Bool = true
    ) async {
        let removed = await AudioCacheManager.shared.removeSupersededOfflineOriginal(
            path: path,
            originalByteCount: originalByteCount
        )
        switch removed {
        case .removed, .notApplicable:
            if supersededOfflineOriginalByteCounts[path] == originalByteCount {
                supersededOfflineOriginalByteCounts[path] = nil
            }
        case .inUse:
            supersededOfflineOriginalByteCounts[path] = originalByteCount
            if retriesWhenInUse {
                scheduleSupersededOfflineOriginalRetry(path: path, originalByteCount: originalByteCount)
            }
        }
    }

    private func scheduleSupersededOfflineOriginalRetry(path: String, originalByteCount: Int64) {
        supersededOfflineOriginalByteCounts[path] = originalByteCount
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self,
                  self.supersededOfflineOriginalByteCounts[path] == originalByteCount else { return }
            await self.removeSupersededOfflineOriginal(
                path: path,
                originalByteCount: originalByteCount,
                retriesWhenInUse: false
            )
        }
    }

    private func cancelOfflineCompaction(path: String) {
        offlineCompactionTasks.removeValue(forKey: path)?.task.cancel()
        supersededOfflineOriginalByteCounts[path] = nil
    }

    private func cancelOfflineCompactions(forSourceIDs sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty else { return }
        let paths = Set(offlineCompactionTasks.keys).union(supersededOfflineOriginalByteCounts.keys)
            .filter { sourceIDs.contains(Self.sourceID(in: $0, separator: "/")) }
        for path in paths {
            cancelOfflineCompaction(path: path)
        }
    }

    /// 离线下载单独存放、不计入缓存上限, 这里的传输只受手机剩余空间约束。
    private func performOfflineDownload(
        _ song: Song,
        refreshDisposition: AutomaticOfflineRefreshDisposition = .none,
        offlineRunID: UUID? = nil
    ) async -> OfflineDownloadTransferResult {
        let startedAt = Date()
        let relativePath = audioCacheRelativePath(for: song)
        // Background work is keyed by song ID; CUE tracks and other aliases can
        // still share one staging file. Hold its slot through validation/rename.
        var entry = offlineTransferGates[relativePath] ?? (gate: AsyncSlotGate(), users: 0)
        entry.users += 1
        offlineTransferGates[relativePath] = entry
        let acquired = await entry.gate.acquire()
        defer {
            if acquired { entry.gate.release() }
            if let current = offlineTransferGates[relativePath], current.users > 1 {
                offlineTransferGates[relativePath] = (current.gate, current.users - 1)
            } else {
                offlineTransferGates[relativePath] = nil
            }
        }
        guard acquired, !Task.isCancelled else { return .cancelled }
        // 迁移批次正拿着这个目标路径时先等它做完: 中途开工的暂存文件会被
        // 迁移顺手删掉, 然后以 ENOENT 收场。请求本身不会被丢弃。
        await awaitPathKeyedReconcileReservation(for: relativePath)
        let canonicalTarget = cacheURL(for: song)
        let target = refreshDisposition != .none
            ? Self.refreshCacheURL(for: canonicalTarget)
            : canonicalTarget
        guard let lease = await AudioCacheManager.shared.acquirePathFamilyLease(
            path: relativePath,
            reserveBytes: 0
        ) else {
            return .failed(
                kind: .sourceUnavailable,
                message: String(localized: "offline_download_failed")
            )
        }
        guard audioCacheReadsAreAllowed(for: song.sourceID) else {
            await AudioCacheManager.shared.releasePathFamilyLease(lease)
            return .failed(
                kind: .sourceUnavailable,
                message: String(localized: "offline_download_failed")
            )
        }
        defer {
            Task {
                await AudioCacheManager.shared.releasePathFamilyLease(lease)
            }
        }

        let previousSnapshot = offlineAudioSnapshots[song.id]
        let previousFailure = previousSnapshot.flatMap { $0.state == .failed ? $0 : nil } ?? .notCached
        setOfflineAudioSnapshot(OfflineAudioCacheSnapshot(
            state: .downloading,
            progress: 0,
            byteCount: song.fileSize > 0 ? song.fileSize : nil,
            errorMessage: nil
        ), for: song.id)

        do {
            try Task.checkCancellation()
            var expectedTransferSize = song.isStreamDescriptor ? 0 : song.fileSize
            var maximumTransferBytes: Int64 = 0
            if refreshDisposition == .discardUntrusted {
                let hasOtherLeases = await AudioCacheManager.shared.pathFamilyHasOtherLeases(
                    path: relativePath,
                    excluding: lease
                )
                guard !hasOtherLeases else {
                    throw AutomaticOfflineTransferDeferralError.artifactLeased
                }
                for url in AutomaticOfflineUntrustedCleanupPolicy.canonicalURLs(
                    for: canonicalTarget
                ) {
                    try? FileManager.default.removeItem(at: url)
                }
                await AudioCacheManager.shared.refreshPathFamily(path: relativePath)
            }
            if refreshDisposition == .none, let cached = cachedPlaybackURL(for: song) {
                let size = fileSize(at: cached)
                setOfflineAudioSnapshot(OfflineAudioCacheSnapshot(
                    state: .cached,
                    progress: nil,
                    byteCount: size,
                    errorMessage: nil
                ), for: song.id)
                return .completed(byteCount: size)
            }
            let sources = try await sourcesProvider()
            guard let source = sources.first(where: { $0.id == song.sourceID }) else {
                throw SourceError.fileNotFound("Source not found for song: \(song.title)")
            }
            if OfflineDownloadActionPolicy.transferNeedsNetwork(
                sourceType: source.type, isStreamDescriptor: song.isStreamDescriptor
            ) {
                guard !NetworkMonitor.shared.hasDeterminedPath || NetworkMonitor.shared.isReachable else {
                    throw SourceError.connectionFailed(String(localized: "status_network_unavailable"))
                }
            }

            let connector = connector(for: source)
            try await connector.connect()
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

            // 目录里不带大小的源:先问一次,问得到就和带大小的源一样按 Range 分段下。
            if !song.isStreamDescriptor, expectedTransferSize <= 0,
               let sizer = connector as? any RemoteFileSizeProvidingConnector,
               let probed = try? await sizer.remoteFileSize(forPath: song.filePath), probed > 0 {
                expectedTransferSize = probed
            }

            if song.isStreamDescriptor {
                switch try await resolveSTRMTarget(for: song, connector: connector) {
                case .remote(let url):
                    maximumTransferBytes = try await prepareOfflineTransferCapacity(
                        expectedSize: 0,
                        lease: lease,
                        respectsConfiguredCacheLimit: false
                    )
                    try await downloadOfflineFromURL(
                        url,
                        song: song,
                        target: target,
                        maximumBytes: maximumTransferBytes
                    )
                case .openListSourcePath(let path, _):
                    guard let webDAV = connector as? any OpenListSTRMResolvingConnector else {
                        throw SourceError.connectionFailed("OpenList STRM transport unavailable")
                    }
                    maximumTransferBytes = try await prepareOfflineTransferCapacity(
                        expectedSize: 0,
                        lease: lease,
                        respectsConfiguredCacheLimit: false
                    )
                    let localURL = try await webDAV.downloadBoundedOpenListSTRM(
                        for: path,
                        maximumBytes: maximumTransferBytes
                    )
                    defer { try? FileManager.default.removeItem(at: localURL) }
                    let boundedMaximum = maximumTransferBytes
                    try await Task.detached(priority: .utility) {
                        try Self.validateCompleteCacheFile(
                            at: localURL,
                            expectedSize: 0,
                            maximumBytes: boundedMaximum
                        )
                        try Self.installCacheFile(from: localURL, to: target, move: true)
                    }.value
                case .sourcePath(let path):
                    if OfflineSTRMConnectorMaterializationPolicy
                        .permitsConnectorMaterialization(sourceType: source.type) {
                        let localURL = try await connector.localURL(for: path)
                        try await ensureLocalURLDownloadedForOffline(localURL, song: song, source: source)
                        expectedTransferSize = byteSize(at: localURL)
                        guard expectedTransferSize > 0 else {
                            throw SourceError.fileNotFound(path)
                        }
                        maximumTransferBytes = try await prepareOfflineTransferCapacity(
                            expectedSize: expectedTransferSize,
                            lease: lease,
                            respectsConfiguredCacheLimit: false
                        )
                        let localExpectedSize = expectedTransferSize
                        let localMaximum = maximumTransferBytes
                        try await Task.detached(priority: .utility) {
                            try Self.validateCompleteCacheFile(
                                at: localURL,
                                expectedSize: localExpectedSize,
                                maximumBytes: localMaximum
                            )
                            try Self.installCacheFile(from: localURL, to: target, move: false)
                        }.value
                    } else {
                        guard source.supportsRangeStreaming || source.type == .upnp else {
                            throw AutomaticOfflineTransferDeferralError.unboundedAutomaticTransfer
                        }
                        expectedTransferSize = try await remoteFileSize(
                            at: path,
                            connector: connector
                        )
                        maximumTransferBytes = try await prepareOfflineTransferCapacity(
                            expectedSize: expectedTransferSize,
                            lease: lease,
                            respectsConfiguredCacheLimit: false
                        )
                        try await downloadOfflineByRanges(
                            song: song,
                            connector: connector,
                            target: target,
                            maximumBytes: maximumTransferBytes,
                            sourcePath: path,
                            expectedSize: expectedTransferSize
                        )
                    }
                }
            } else if let oneDrive = connector as? OneDriveSource {
                maximumTransferBytes = try await prepareOfflineTransferCapacity(
                    expectedSize: expectedTransferSize,
                    lease: lease,
                    respectsConfiguredCacheLimit: false
                )
                do {
                    let directURL = try await oneDrive.publicDownloadURL(path: song.filePath)
                    try await downloadOfflineFromDirectURL(
                        directURL,
                        song: song,
                        target: target,
                        expectedSize: expectedTransferSize,
                        maximumBytes: maximumTransferBytes
                    )
                } catch {
                    try Task.checkCancellation()
                    guard OfflineDirectDownloadRetryPolicy.shouldRefreshSignedURL(after: error) else {
                        throw error
                    }
                    await oneDrive.invalidateCachedDownloadURL(path: song.filePath)
                    plog("↩️ Offline direct retry with fresh OneDrive URL for '\(song.title)': \(error.localizedDescription)")
                    let directURL = try await oneDrive.publicDownloadURL(path: song.filePath, forceRefresh: true)
                    try Task.checkCancellation()
                    try await downloadOfflineFromDirectURL(
                        directURL,
                        song: song,
                        target: target,
                        expectedSize: expectedTransferSize,
                        maximumBytes: maximumTransferBytes
                    )
                }
            } else if (source.supportsRangeStreaming || source.type == .upnp),
                      expectedTransferSize > 0 {
                maximumTransferBytes = try await prepareOfflineTransferCapacity(
                    expectedSize: expectedTransferSize,
                    lease: lease,
                    respectsConfiguredCacheLimit: false
                )
                try await downloadOfflineByRanges(
                    song: song,
                    connector: connector,
                    target: target,
                    maximumBytes: maximumTransferBytes,
                    expectedSize: expectedTransferSize
                )
            } else if source.type != .local,
                      source.type != .appleMusicLibrary {
                throw AutomaticOfflineTransferDeferralError.unboundedAutomaticTransfer
            } else {
                let localURL = try await connector.localURL(for: song.filePath)
                try await ensureLocalURLDownloadedForOffline(localURL, song: song, source: source)
                expectedTransferSize = byteSize(at: localURL)
                guard expectedTransferSize > 0 else {
                    throw SourceError.fileNotFound(song.filePath)
                }
                maximumTransferBytes = try await prepareOfflineTransferCapacity(
                    expectedSize: expectedTransferSize,
                    lease: lease,
                    respectsConfiguredCacheLimit: false
                )
                let localExpectedSize = expectedTransferSize
                let localMaximum = maximumTransferBytes
                try await Task.detached(priority: .utility) {
                    try Self.validateCompleteCacheFile(
                        at: localURL,
                        expectedSize: localExpectedSize,
                        maximumBytes: localMaximum
                    )
                    try Self.installCacheFile(from: localURL, to: target, move: false)
                }.value
            }

            try Task.checkCancellation()
            try Self.validateCompleteCacheFile(
                at: target,
                expectedSize: expectedTransferSize,
                maximumBytes: maximumTransferBytes
            )
            if refreshDisposition != .none {
                try await Task.detached(priority: .utility) {
                    try OfflineCacheAtomicReplacement.replace(
                        staging: target,
                        canonical: canonicalTarget
                    )
                }.value
            }
            // 安装与发布之间隔着挂起点: 期间取消 (removeOfflineDownload) 已经
            // 删掉文件并把状态置为未下载, 这里绝不能再把它登记成已下载/已固定。
            // 抛出 CancellationError 走既有的取消分支恢复快照。
            guard OfflineDownloadCommitPolicy.commitsInstalledArtifact(
                isCancelled: Task.isCancelled,
                installSucceeded: true
            ) == .commit else {
                throw CancellationError()
            }
            // 新的原文件到位: 旧副本是从旧内容转出来的, 删掉; 需要时固定之后会按
            // 当前设置重新转。
            try? FileManager.default.removeItem(
                at: OfflineCompactArtifact.url(forCanonical: canonicalTarget)
            )
            let size = fileSize(at: canonicalTarget)
            preservingAutomaticRefreshPaths.remove(relativePath)
            contentChangeProtectionPendingPaths.remove(relativePath)
            contentChangeInvalidationGenerationByPath[relativePath] = nil
            blockedUntrustedAudioCachePaths.remove(relativePath)
            guard await AudioCacheManager.shared.markDownloaded(path: relativePath, byteCount: size, pinned: false) else {
                throw CocoaError(.fileWriteUnknown)
            }
            setOfflineAudioSnapshot(OfflineAudioCacheSnapshot(
                state: .cached,
                progress: nil,
                byteCount: size,
                errorMessage: nil
            ), for: song.id)
            plog(String(format: "✅ Offline: '%@' downloaded size=%lldKB elapsed=%.1fs", song.title, (size ?? 0) / 1024, Date().timeIntervalSince(startedAt)))
            return .completed(byteCount: size)
        } catch {
            if Task.isCancelled {
                await restoreUsableSnapshotAfterRefreshFailure(
                    song: song,
                    canonicalTarget: canonicalTarget,
                    refreshDisposition: refreshDisposition,
                    fallback: previousFailure
                )
                plog(String(format: "↩️ Offline download cancelled for '%@' after %.1fs", song.title, Date().timeIntervalSince(startedAt)))
                return .cancelled
            }
            let partial = URL(fileURLWithPath: target.path + ".offline")
            let partialSize = byteSize(at: partial)
            let failureSnapshot: OfflineAudioCacheSnapshot
            if hasOfflineCopyRequest(path: relativePath, runID: offlineRunID) {
                failureSnapshot = OfflineAudioCacheSnapshot(
                    state: .failed, progress: nil, byteCount: partialSize > 0 ? partialSize : nil,
                    errorMessage: error.localizedDescription
                )
            } else {
                failureSnapshot = previousFailure
            }
            await restoreUsableSnapshotAfterRefreshFailure(
                song: song,
                canonicalTarget: canonicalTarget,
                refreshDisposition: refreshDisposition,
                fallback: failureSnapshot
            )
            plog(String(format: "⚠️ Offline download failed for '%@' after %.1fs partial=%lldKB: %@", song.title, Date().timeIntervalSince(startedAt), partialSize / 1024, error.localizedDescription))
            let failureKind = AutomaticOfflineFailureClassifier.classify(error)
            return .failed(
                kind: failureKind,
                message: error.localizedDescription,
                category: OfflineBatchFailureCategory.classify(
                    error,
                    kind: failureKind,
                    deviceIsOffline: deviceIsOffline
                )
            )
        }
    }

    private func restoreUsableSnapshotAfterRefreshFailure(
        song: Song,
        canonicalTarget: URL,
        refreshDisposition: AutomaticOfflineRefreshDisposition,
        fallback: OfflineAudioCacheSnapshot
    ) async {
        guard offlineAudioSnapshots[song.id]?.isDownloading == true else { return }
        let relativePath = audioCacheRelativePath(for: song)
        if refreshDisposition == .preserveExisting || (refreshDisposition == .none && fallback.state == .notCached),
           let existing = Self.usableCacheArtifactURL(
               at: canonicalTarget,
               expectedSize: song.fileSize,
               preservesExisting: refreshDisposition == .preserveExisting
           ) {
            let version = offlineAudioSnapshotVersions[song.id]
            let size = fileSize(at: existing)
            let snapshot = await AudioCacheManager.shared.snapshot(
                path: relativePath,
                fileExists: true,
                byteCount: size
            )
            guard offlineAudioSnapshotVersions[song.id] == version else { return }
            if snapshot.isAvailableLocally {
                setOfflineAudioSnapshot(snapshot, for: song.id)
                return
            }
        }
        setOfflineAudioSnapshot(fallback, for: song.id)
    }

    private func downloadOfflineByRanges(
        song: Song,
        connector: any MusicSourceConnector,
        target: URL,
        maximumBytes: Int64,
        sourcePath: String? = nil,
        expectedSize: Int64? = nil
    ) async throws {
        let transferPath = sourcePath ?? song.filePath
        let transferSize = expectedSize ?? song.fileSize
        guard transferSize > 0 else {
            throw AutomaticOfflineTransferDeferralError.unboundedAutomaticTransfer
        }
        let partial = URL(fileURLWithPath: target.path + ".offline")
        let existingSize = byteSize(at: partial)
        if existingSize > transferSize {
            await Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: partial)
            }.value
        } else if existingSize == transferSize {
            try await Task.detached(priority: .utility) {
                try Self.validateCompleteCacheFile(
                    at: partial,
                    expectedSize: transferSize,
                    maximumBytes: maximumBytes
                )
                try OfflineCacheAtomicReplacement.replace(
                    staging: partial,
                    canonical: target
                )
            }.value
            return
        }
        if !FileManager.default.fileExists(atPath: partial.path) {
            await Task.detached(priority: .utility) {
                try? FileManager.default.createDirectory(
                    at: partial.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                FileManager.default.createFile(atPath: partial.path, contents: nil)
            }.value
        }
        let chunkSize: Int64 = 2 * 1024 * 1024
        var offset: Int64 = max(0, min(byteSize(at: partial), transferSize))
        if offset > 0 {
            plog("↩️ Offline resume '\(song.title)' from \(offset / 1024)KB / \(transferSize / 1024)KB")
        }
        setOfflineAudioSnapshot(OfflineAudioCacheSnapshot(
            state: .downloading,
            progress: min(0.99, Double(offset) / Double(transferSize)),
            byteCount: transferSize,
            errorMessage: nil
        ), for: song.id)

        while offset < transferSize {
            try Task.checkCancellation()
            let length = min(chunkSize, transferSize - offset)
            let chunkOffset = offset
            let data: Data
            do {
                // 走后台那条读取通道: SMB 前台连接是播放解码在用的串行连接, 离线下载
                // 每块 2 MB 排在它前面会让正在播的歌断粮; 没有独立通道的连接器照旧。
                data = try await OfflineRangeDownloadRetry.fetch(
                    offset: chunkOffset,
                    length: length
                ) { offset, length in
                    try await connector.fetchRange(
                        path: transferPath,
                        offset: offset,
                        length: length,
                        priority: .background
                    )
                }
            } catch let error where Self.isRangeIgnoredFailure(error) {
                // A server or reverse proxy that ignores `Range` answers every
                // chunk with the whole file; one plain transfer of that file
                // is the only download that can succeed.
                plog("↩️ Offline '\(song.title)': server ignored Range; downloading the whole file in one transfer")
                let startedAt = Date()
                let local = try await connector.localURL(for: transferPath)
                // 离线那份是复制出去的; 专为这次下载落进连接器缓存的原文件复制完就删,
                // 否则同一首歌占两份空间, 删掉离线下载也还留着一份。
                defer {
                    Self.discardOneOffSourceDownload(
                        local,
                        sourceID: song.sourceID,
                        downloadedSince: startedAt
                    )
                }
                try Task.checkCancellation()
                try await Task.detached(priority: .utility) {
                    try Self.validateCompleteCacheFile(
                        at: local,
                        expectedSize: transferSize,
                        maximumBytes: maximumBytes
                    )
                    try? FileManager.default.removeItem(at: partial)
                    try FileManager.default.copyItem(at: local, to: partial)
                    try OfflineCacheAtomicReplacement.replace(
                        staging: partial,
                        canonical: target
                    )
                }.value
                return
            }
            try await Task.detached(priority: .utility) {
                try Self.writeOfflineChunk(data, to: partial, offset: chunkOffset)
            }.value
            offset += Int64(data.count)
            setOfflineAudioSnapshot(OfflineAudioCacheSnapshot(
                state: .downloading,
                progress: min(0.99, Double(offset) / Double(transferSize)),
                byteCount: transferSize,
                errorMessage: nil
            ), for: song.id)
        }
        try Task.checkCancellation()
        try await Task.detached(priority: .utility) {
            try Self.validateCompleteCacheFile(
                at: partial,
                expectedSize: transferSize,
                maximumBytes: maximumBytes
            )
            try OfflineCacheAtomicReplacement.replace(
                staging: partial,
                canonical: target
            )
        }.value
    }

    private func downloadOfflineFromDirectURL(
        _ url: URL,
        song: Song,
        target: URL,
        expectedSize: Int64,
        maximumBytes: Int64
    ) async throws {
        let partial = URL(fileURLWithPath: target.path + ".offline")
        let existingSize = byteSize(at: partial)
        if existingSize > expectedSize, expectedSize > 0 {
            try? FileManager.default.removeItem(at: partial)
        } else if existingSize == expectedSize, expectedSize > 0 {
            try Self.validateCompleteCacheFile(
                at: partial,
                expectedSize: expectedSize,
                maximumBytes: maximumBytes
            )
            try OfflineCacheAtomicReplacement.replace(
                staging: partial,
                canonical: target
            )
            return
        }
        if existingSize > maximumBytes {
            try? FileManager.default.removeItem(at: partial)
        }

        let resumeOffset = max(0, min(byteSize(at: partial), maximumBytes))
        if resumeOffset > 0 {
            plog("↩️ Offline direct resume '\(song.title)' from \(resumeOffset / 1024)KB / \(song.fileSize / 1024)KB")
        } else {
            plog("⬇️ Offline direct download '\(song.title)' via \(url.host ?? "?")")
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.setValue(Self.directDownloadUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        if resumeOffset > 0 {
            request.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
        }

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let songID = song.id
        let expectedTotal = expectedSize > 0 ? expectedSize : nil
        let delegate = OfflineDirectDownloadDelegate(
            partial: partial,
            initialBytes: resumeOffset,
            expectedTotalBytes: expectedTotal,
            maximumBytes: maximumBytes
        ) { [weak self] downloadedBytes, totalBytes in
            Task { @MainActor [weak self] in
                let total = totalBytes ?? expectedTotal
                self?.setOfflineAudioSnapshot(OfflineAudioCacheSnapshot(
                    state: .downloading,
                    progress: total.map { $0 > 0 ? min(0.99, Double(downloadedBytes) / Double($0)) : 0 },
                    byteCount: total,
                    errorMessage: nil
                ), for: songID)
            }
        }

        let startedAt = Date()
        let response = try await delegate.run(request: request, configuration: config)
        guard response.statusCode == 200 || response.statusCode == 206 else {
            throw CloudDriveError.apiError(response.statusCode, "Offline direct download failed")
        }

        let finalSize = byteSize(at: partial)
        try Self.validateCompleteCacheFile(
            at: partial,
            expectedSize: expectedSize,
            maximumBytes: maximumBytes
        )
        try OfflineCacheAtomicReplacement.replace(
            staging: partial,
            canonical: target
        )
        plog(String(format: "✅ Offline direct download '%@' size=%lldKB elapsed=%.1fs", song.title, finalSize / 1024, Date().timeIntervalSince(startedAt)))
    }

    private func downloadOfflineFromURL(
        _ url: URL,
        song: Song,
        target: URL,
        maximumBytes: Int64
    ) async throws {
        guard CompleteFileTransferPolicy.route(for: .externalURL) == .genericHTTP else {
            throw SourceError.connectionFailed("External stream transfer route unavailable")
        }
        setOfflineAudioSnapshot(OfflineAudioCacheSnapshot(
            state: .downloading,
            progress: nil,
            byteCount: song.fileSize > 0 ? song.fileSize : nil,
            errorMessage: nil
        ), for: song.id)
        guard TrustedHTTPTransport.requiresPlainSocket(for: url) else {
            try await downloadOfflineFromDirectURL(
                url,
                song: song,
                target: target,
                expectedSize: 0,
                maximumBytes: maximumBytes
            )
            return
        }

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = TrustedHTTPTransport.makeMediaSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.timeoutInterval = 300
        request.setValue(Self.directDownloadUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (tempURL, response) = try await TrustedHTTPTransport.mediaDownload(
            for: request,
            session: session,
            maximumRangedBodyBytes: Int(clamping: maximumBytes),
            wholeResponsePrefixLimit: nil
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw CloudDriveError.apiError(
                http.statusCode,
                "Offline URL download failed"
            )
        }
        try Self.validateCompleteCacheFile(
            at: tempURL,
            expectedSize: 0,
            maximumBytes: maximumBytes
        )
        try OfflineCacheAtomicReplacement.install(
            source: tempURL,
            target: target,
            move: true
        )
    }

    private nonisolated static func writeOfflineChunk(
        _ data: Data,
        to partial: URL,
        offset: Int64
    ) throws {
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: data)
    }

    nonisolated func fileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]),
              let size = values.totalFileAllocatedSize else { return nil }
        return Int64(size)
    }

    nonisolated func byteSize(at url: URL) -> Int64 {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64 else {
            return 0
        }
        return size
    }

    @discardableResult
    func deleteSourceFilesAndCaches(for song: Song, deleteSidecars: Bool = true) async -> SongFileDeletionResult {
        let result = await deleteSourceFiles(for: song, deleteSidecars: deleteSidecars)
        if result.shouldRemoveLibraryRecord {
            deleteLocalCaches(for: song)
        }
        return result
    }

    @discardableResult
    func deleteSourceFiles(for song: Song, deleteSidecars: Bool = true) async -> SongFileDeletionResult {
        do {
            let sources = try await sourcesProvider()
            guard let source = sources.first(where: { $0.id == song.sourceID }) else {
                let result = Self.sourceNotFoundDeletionResult(for: song)
                Self.logDeletionFailures(result, song: song)
                return result
            }
            let conn = connector(for: source)
            return await Self.performSourceFileDeletion(
                for: song,
                connector: conn,
                deleteSidecars: deleteSidecars && Self.guessesSidecarPaths(for: source)
            )
        } catch {
            var result = SongFileDeletionResult()
            result.failedPaths.append(.init(path: song.filePath, error: error))
            Self.logDeletionFailures(result, song: song)
            return result
        }
    }

    /// Delete a collection without reloading the complete source list for every
    /// song. The operation remains serial per call so stateful NAS/cloud
    /// connectors keep their existing ordering, while every actual file
    /// operation runs on the connector's executor and yields the main actor.
    func deleteSourceFiles(
        for songs: [Song],
        deleteSidecarsForSongIDs: Set<String>,
        onProgress: (Int) -> Void
    ) async -> [SongFileDeletionOutcome] {
        guard !songs.isEmpty else { return [] }

        let sourceByID: [String: MusicSource]
        do {
            sourceByID = Dictionary(
                try await sourcesProvider().map { ($0.id, $0) },
                uniquingKeysWith: { current, _ in current }
            )
        } catch {
            let message = error.localizedDescription
            plog("⚠️ Batch source deletion could not load sources: \(message)")
            let outcomes = songs.map { song in
                var result = SongFileDeletionResult()
                result.failedPaths.append(.init(path: song.filePath, error: error))
                return SongFileDeletionOutcome(song: song, result: result)
            }
            onProgress(songs.count)
            return outcomes
        }

        let songsBySourceID = Dictionary(grouping: songs, by: \Song.sourceID)
        var orderedSourceIDs: [String] = []
        var seenSourceIDs = Set<String>()
        for song in songs where seenSourceIDs.insert(song.sourceID).inserted {
            orderedSourceIDs.append(song.sourceID)
        }

        var outcomeBySongID: [String: SongFileDeletionOutcome] = [:]
        outcomeBySongID.reserveCapacity(songs.count)
        var completedCount = 0

        sourceLoop: for sourceID in orderedSourceIDs {
            guard let sourceSongs = songsBySourceID[sourceID], !sourceSongs.isEmpty else { continue }
            guard let source = sourceByID[sourceID] else {
                plog("⚠️ Batch source deletion could not find source \(sourceID)")
                for song in sourceSongs {
                    outcomeBySongID[song.id] = SongFileDeletionOutcome(
                        song: song,
                        result: Self.sourceNotFoundDeletionResult(for: song)
                    )
                    completedCount += 1
                }
                onProgress(completedCount)
                continue
            }

            let conn = connector(for: source)
            do {
                try await conn.connect()
            } catch {
                let message = error.localizedDescription
                plog("⚠️ Batch source deletion connection failed for source \(sourceID): \(message)")
                for song in sourceSongs {
                    var failure = SongFileDeletionResult()
                    failure.failedPaths.append(.init(path: song.filePath, error: error))
                    outcomeBySongID[song.id] = SongFileDeletionOutcome(song: song, result: failure)
                    completedCount += 1
                }
                onProgress(completedCount)
                continue
            }

            let sidecarSongIDs = Self.guessesSidecarPaths(for: source) ? deleteSidecarsForSongIDs : []
            let batchSize = max(1, conn.preferredDeleteBatchSize)
            if batchSize > 1 {
                // Cloud providers such as Baidu expose a real batch recycle-bin
                // API. Deleting 4K duplicates one HTTP call at a time takes
                // minutes and quickly hits rate limits, so process bounded
                // chunks and publish progress once per chunk.
                for start in stride(from: 0, to: sourceSongs.count, by: batchSize) {
                    if Task.isCancelled { break sourceLoop }
                    let end = min(start + batchSize, sourceSongs.count)
                    let chunk = Array(sourceSongs[start..<end])
                    do {
                        try await conn.deleteFiles(at: chunk.map(\.filePath))
                        for song in chunk {
                            var result = SongFileDeletionResult()
                            result.deletedPaths.append(song.filePath)
                            result.audioStatus = .deleted
                            outcomeBySongID[song.id] = SongFileDeletionOutcome(song: song, result: result)
                        }

                        // Sidecars are cleanup-only: once the audio deletion
                        // succeeded, a missing/locked sidecar must never keep a
                        // dead song in the library. Batch them best-effort.
                        let sidecarPaths = Array(Set(chunk
                            .filter { sidecarSongIDs.contains($0.id) }
                            .flatMap { Self.sidecarPathsToDelete(for: $0) }))
                        for sidecarStart in stride(from: 0, to: sidecarPaths.count, by: batchSize) {
                            let sidecarEnd = min(sidecarStart + batchSize, sidecarPaths.count)
                            do {
                                try await conn.deleteFiles(
                                    at: Array(sidecarPaths[sidecarStart..<sidecarEnd])
                                )
                            } catch {
                                plog("⚠️ Batch sidecar deletion failed for source \(sourceID): \(error.localizedDescription)")
                            }
                        }
                    } catch {
                        let aggregateMissing = Self.isMissingFileError(error)
                        if SourceBatchDeletionFailurePolicy.shouldRetryIndividually(
                            batchCount: chunk.count,
                            aggregateErrorIndicatesMissing: aggregateMissing
                        ) {
                            plog("⚠️ Batch source deletion incomplete; confirming \(chunk.count) items individually for source \(sourceID)")
                            for song in chunk {
                                if Task.isCancelled { break sourceLoop }
                                let result = await Self.performSourceFileDeletion(
                                    for: song,
                                    connector: conn,
                                    deleteSidecars: sidecarSongIDs.contains(song.id),
                                    connectFirst: false
                                )
                                outcomeBySongID[song.id] = SongFileDeletionOutcome(
                                    song: song,
                                    result: result
                                )
                                completedCount += 1
                                onProgress(completedCount)
                            }
                            continue
                        }

                        let message = error.localizedDescription
                        for song in chunk {
                            var result = SongFileDeletionResult()
                            if aggregateMissing {
                                result.missingPaths.append(song.filePath)
                                result.audioStatus = .alreadyMissing
                            } else {
                                result.failedPaths.append(.init(path: song.filePath, error: error))
                            }
                            outcomeBySongID[song.id] = SongFileDeletionOutcome(song: song, result: result)
                        }
                        plog("⚠️ Batch source deletion failed for source \(sourceID), paths=\(chunk.count): \(message)")
                    }
                    completedCount += chunk.count
                    onProgress(completedCount)
                }
            } else {
                for song in sourceSongs {
                    if Task.isCancelled { break sourceLoop }
                    let result = await Self.performSourceFileDeletion(
                        for: song,
                        connector: conn,
                        deleteSidecars: sidecarSongIDs.contains(song.id),
                        connectFirst: false
                    )
                    outcomeBySongID[song.id] = SongFileDeletionOutcome(song: song, result: result)
                    completedCount += 1
                    onProgress(completedCount)
                }
            }
        }

        // Preserve caller order even though provider batching is grouped by
        // source. This keeps progress/result handling deterministic.
        return songs.compactMap { outcomeBySongID[$0.id] }
    }

    nonisolated static func isMissingFileError(_ error: Error) -> Bool {
        if case SourceError.fileNotFound = error { return true }
        // A missing source path can mean that its export or access scope
        // changed before deletion reached the file, so it cannot prove absence.
        if case CloudDriveError.fileNotFound = error { return true }

        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOENT) {
            return true
        }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileNoSuchFileError {
            return true
        }

        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoSuchFileError {
            return true
        }
        // Provider text (notably FTP 550) can mean either missing or denied.
        // Never hide a song based on an ambiguous or localized message.
        return false
    }

    /// 同名歌词、封面这些旁挂文件是按歌曲路径猜出来的。路径是网盘条目 ID 的来源(115、123、
    /// 阿里、Google Drive、OneDrive 等)猜出来的只会是 `<ID>.lrc` 这种不存在的路径,每首还要
    /// 白白请求十几次:115 上清 1200 首重复歌要发上万次限频请求,库记录一直等不到删除(PM-TR0559)。
    nonisolated static func guessesSidecarPaths(for source: MusicSource) -> Bool {
        !source.type.usesOpaqueDirectoryIdentifiers
    }

    func deleteSidecars(for songs: [Song], retaining retainedSongs: [Song]) async {
        guard !songs.isEmpty else { return }
        let selectedIDs = await Task.detached(priority: .utility) {
            Self.sidecarDeletionSongIDs(deleting: songs, retaining: retainedSongs)
        }.value
        guard !selectedIDs.isEmpty, let sources = try? await sourcesProvider() else { return }
        let sourcesByID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for song in songs where selectedIDs.contains(song.id) {
            guard let source = sourcesByID[song.sourceID], Self.guessesSidecarPaths(for: source) else { continue }
            let connector = connector(for: source)
            do {
                try await connector.connect()
                for path in Self.sidecarPathsToDelete(for: song) {
                    do { try await connector.deleteFile(at: path) }
                    catch where Self.isMissingFileError(error) { }
                    catch { plog("⚠️ Sidecar cleanup failed: \(error.localizedDescription)") }
                }
            } catch {
                plog("⚠️ Sidecar source unavailable: \(error.localizedDescription)")
            }
        }
    }

    /// Build all sidecar-sharing decisions in one O(librarySize) pass. The old
    /// per-song `retainedSongs.contains` implementation was O(deleteCount ×
    /// librarySize) and repeatedly allocated Sets on the main actor.
    nonisolated static func sidecarDeletionSongIDs(
        deleting songs: [Song],
        retaining retainedSongs: [Song]
    ) -> Set<String> {
        var retainedSidecarPaths = Set<String>()
        retainedSidecarPaths.reserveCapacity(retainedSongs.count * 2)
        for retained in retainedSongs {
            for path in sidecarPathsToDelete(for: retained) {
                retainedSidecarPaths.insert(sidecarSharingKey(sourceID: retained.sourceID, path: path))
            }
        }

        var result = Set<String>()
        result.reserveCapacity(songs.count)
        for song in songs {
            let paths = sidecarPathsToDelete(for: song)
            guard !paths.isEmpty,
                  paths.allSatisfy({
                      !retainedSidecarPaths.contains(sidecarSharingKey(sourceID: song.sourceID, path: $0))
                  })
            else { continue }
            result.insert(song.id)
        }
        return result
    }

    private nonisolated static func sidecarSharingKey(sourceID: String, path: String) -> String {
        "\(sourceID)\u{0}\(path)"
    }

    nonisolated func shouldDeleteSidecars(for song: Song, retaining retainedSongs: [Song]) -> Bool {
        Self.sidecarDeletionSongIDs(deleting: [song], retaining: retainedSongs).contains(song.id)
    }

    private nonisolated static func sourceNotFoundDeletionResult(for song: Song) -> SongFileDeletionResult {
        var result = SongFileDeletionResult()
        result.failedPaths.append(.init(
            path: song.filePath,
            message: String(localized: "source_unavailable"),
            reason: .unavailable
        ))
        return result
    }

    private nonisolated static func performSourceFileDeletion(
        for song: Song,
        connector: any MusicSourceConnector,
        deleteSidecars: Bool,
        connectFirst: Bool = true
    ) async -> SongFileDeletionResult {
        var result = SongFileDeletionResult()

        do {
            if connectFirst {
                try await connector.connect()
            }
            do {
                try await connector.deleteFile(at: song.filePath)
                result.deletedPaths.append(song.filePath)
                result.audioStatus = .deleted
            } catch {
                if isMissingFileError(error) {
                    result.missingPaths.append(song.filePath)
                    result.audioStatus = .alreadyMissing
                } else {
                    result.failedPaths.append(.init(path: song.filePath, error: error))
                    logDeletionFailures(result, song: song)
                    return result
                }
            }

            if deleteSidecars {
                for path in sidecarPathsToDelete(for: song) {
                    do {
                        try await connector.deleteFile(at: path)
                        result.deletedPaths.append(path)
                    } catch {
                        if isMissingFileError(error) {
                            result.missingPaths.append(path)
                        } else {
                            // The audio is already gone. A sidecar cleanup
                            // failure is a warning, not a reason to retain a
                            // library row that can no longer play.
                            plog("⚠️ Delete sidecar failed for '\(song.title)' at \(path): \(error.localizedDescription)")
                            result.sidecarWarnings.append(.init(
                                path: path,
                                message: error.localizedDescription
                            ))
                        }
                    }
                }
            }
        } catch {
            result.failedPaths.append(.init(path: song.filePath, error: error))
        }

        logDeletionFailures(result, song: song)
        return result
    }

    private nonisolated static func logDeletionFailures(_ result: SongFileDeletionResult, song: Song) {
        guard result.hasFailures else { return }
        let failures = result.failedPaths.map { "\($0.path): \($0.message)" }.joined(separator: "; ")
        plog("⚠️ Delete source files failed for '\(song.title)': \(failures)")
    }

    private static var smbCacheDir: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("primuse_smb_cache")
    }

    func audioCacheSize() -> Int64 {
        Self.audioCacheSize(dirs: Self.audioCacheSizeDirs)
    }

    /// 后台线程版 ── 整个 audio cache 目录可达 20GB, 同步枚举会冻结主线程,
    /// 所以「存储管理」页走这个: 用 Task.detached 在后台 walk, 主 actor 只
    /// 拿到最终的 Int64。枚举范围与同步版一致，包含 SMB 与播放转码缓存。
    func audioCacheSizeAsync() async -> Int64 {
        let dirs = Self.audioCacheSizeDirs
        return await Task.detached(priority: .utility) {
            Self.audioCacheSize(dirs: dirs)
        }.value
    }

    /// 主 actor 上算好目录列表 (纯 FileManager 查询, Sendable), 实际枚举可
    /// 在任意线程跑。
    private static var audioCacheSizeDirs: [URL] {
        [
            FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
                .appendingPathComponent(audioCacheDirName),
            smbCacheDir,
            adaptiveTranscodeDirectoryURL(),
        ]
    }

    /// 一个源占用的全部 per-source 缓存目录。下载缓存按协议散落在多个目录,
    /// `deleteSourceCaches` 删除与 `diskUsage` 统计都走这里, 保证口径一致
    /// (否则统计会系统性低估 SMB/SFTP/NFS/云 等源的真实占用)。
    nonisolated static func perSourceCacheDirs(sourceID: String) -> [URL] {
        let fm = FileManager.default
        let caches = fm.primuseDirectoryURL(for: .cachesDirectory)
        let temp = fm.temporaryDirectory
        return [
            caches.appendingPathComponent(audioCacheDirName).appendingPathComponent(sourceID),
            caches.appendingPathComponent(videoCacheDirName).appendingPathComponent(sourceID),
            caches.appendingPathComponent("primuse_cloud_cache").appendingPathComponent(sourceID),
            caches.appendingPathComponent("primuse_s3_cache").appendingPathComponent(sourceID),
            caches.appendingPathComponent("fnmusic_artwork").appendingPathComponent(sourceID),
            temp.appendingPathComponent("primuse_smb_cache").appendingPathComponent(sourceID),
            temp.appendingPathComponent("primuse_sftp_cache").appendingPathComponent(sourceID),
            temp.appendingPathComponent("primuse_ftp_cache").appendingPathComponent(sourceID),
            temp.appendingPathComponent("primuse_webdav_cache").appendingPathComponent(sourceID),
            temp.appendingPathComponent("primuse_nfs_cache").appendingPathComponent(sourceID),
            temp.appendingPathComponent("primuse_upnp_cache").appendingPathComponent(sourceID),
            temp.appendingPathComponent("primuse_media_server_cache_\(sourceID)"),
            temp.appendingPathComponent("primuse_subsonic_cache_\(sourceID)"),
            temp.appendingPathComponent("primuse_scan_\(sourceID)"),
        ]
    }

    /// `url` 是不是从 `startedAt` 起专为一次性用途(重新读取标签、卡拉OK 分离、
    /// 离线下载的整首回退)刚落进连接器缓存的整首下载。见 `OneOffSourceDownloadPolicy`。
    nonisolated static func isOneOffSourceDownload(
        _ url: URL,
        sourceID: String,
        downloadedSince startedAt: Date
    ) -> Bool {
        guard url.isFileURL else { return false }
        // 音频缓存与音乐视频缓存另有淘汰和上限, 不归这里删。
        let excluded: Set<String> = [audioCacheDirName, videoCacheDirName]
        let directories = perSourceCacheDirs(sourceID: sourceID)
            .filter { !excluded.contains($0.deletingLastPathComponent().lastPathComponent) }
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        let file = url.resolvingSymlinksInPath().standardizedFileURL
        return OneOffSourceDownloadPolicy.isDisposable(
            filePath: file.path,
            creationDate: try? file.resourceValues(forKeys: [.creationDateKey]).creationDate,
            startedAt: startedAt,
            connectorCacheDirectories: directories
        )
    }

    /// 一次性用途的整首下载用完就删, 不留在连接器缓存里。
    nonisolated static func discardOneOffSourceDownload(
        _ url: URL,
        sourceID: String,
        downloadedSince startedAt: Date
    ) {
        guard isOneOffSourceDownload(url, sourceID: sourceID, downloadedSince: startedAt) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 单个源占用的磁盘大小(后台枚举, 不卡主线程)。本地导入源算沙箱
    /// Documents/LocalMusic 的原始拷贝; 其它源算全部 per-source 下载缓存目录。
    func diskUsage(for source: MusicSource) async -> Int64 {
        let dirs: [URL] = source.id == LocalImportService.existingSourceID
            ? [LocalImportService.musicDirectory]
            : Self.perSourceCacheDirs(sourceID: source.id)
        return await Task.detached(priority: .utility) {
            Self.audioCacheSize(dirs: dirs)
        }.value
    }

    nonisolated private static func audioCacheSize(dirs: [URL]) -> Int64 {
        var total: Int64 = 0
        for basePath in dirs {
            guard let enumerator = FileManager.default.enumerator(
                at: basePath, includingPropertiesForKeys: [.totalFileAllocatedSizeKey], options: [.skipsHiddenFiles]
            ) else { continue }
            while let fileURL = enumerator.nextObject() as? URL {
                if let size = try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    /// 给「存储管理」页用的统计 —— 把 audio cache 拆成三类:
    /// - completed: 完整下完的歌曲 (rename 成 final 名), 受 2GB LRU 控制
    /// - partial: `.partial` / `.partial.prewarmed` / `.offline` 半成品
    ///   (用户跳过 / prewarm 完没听 / 离线下载中断), 启动时 7 天清一次,
    ///   也可以这里手动一键清
    /// - orphaned: 子目录里的文件, 但 sourceID 已经不在 sources 表里
    ///   (用户删过源 / source ID 变更), 没人会再访问, 全是垃圾
    struct AudioCacheBreakdown {
        var completedBytes: Int64 = 0
        var pinnedBytes: Int64 = 0
        /// 「正在播放/缓存中」—— 当前还有活跃 streaming session 的 .partial,
        /// 以及正在下载 / 后台预热的 `.offline` 暂存文件。用户暂停 / 切到
        /// 下一首前都算这类, 不该跟「真中断」混在一起让人误以为出问题。
        /// session 或下载结束后会自动 finalize / 落入 partialBytes。
        var activeBytes: Int64 = 0
        /// 「真半成品」—— 用户播到一半切走的, 或下载失败的。下次还有用
        /// (sparse cache 复用) 但用户视角是「中断了」。
        var partialBytes: Int64 = 0
        /// 「预热种子」—— prewarmCloudSong 写的 head + tail (合计 ~1.25MB / 首),
        /// 让下次播首次解码秒出。看着是 .partial 但属于设计内的小种子,
        /// 不应该让用户误以为出问题了。判定方法: `.partial` 旁边有
        /// `.partial.prewarmed` marker 文件。
        var prewarmSeedBytes: Int64 = 0
        var orphanedBytes: Int64 = 0
        var orphanedSourceIDs: Set<String> = []
    }

    func audioCacheBreakdown() async -> AudioCacheBreakdown {
        let basePath = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(Self.audioCacheDirName)
        let aliveSourceIDs: Set<String>
        if let sources = try? await sourcesProvider() {
            aliveSourceIDs = Set(sources.map { $0.id })
        } else {
            aliveSourceIDs = []
        }
        // 当前活跃 streaming session 的 .partial 路径, 让 UI 把它们标成
        // 「正在播放」而不是「中断」。
        let activeSessionPaths = CloudPlaybackSource.activeSessionPaths()
        let pinnedRelativePaths = await AudioCacheManager.shared.pinnedRelativePaths()
        // 「半成品」这一栏是用户点「清理」时期望能腾出来的量, 所以口径必须
        // 跟 purgeAllPartialFiles 的保护集一致: 正在下载 / 正在后台预热的
        // `.offline` 清不掉, 就不能算进 partialBytes。
        let protectedInFlightPaths = protectedInFlightAudioCachePaths(basePath: basePath)

        // 主 actor 上只采集需要隔离的输入 (sources / pinned / active session),
        // 把真正会 walk 整个 cache 目录的部分丢到后台线程, 避免冻结 UI。
        return await Task.detached(priority: .utility) {
            Self.audioCacheBreakdown(
                basePath: basePath,
                aliveSourceIDs: aliveSourceIDs,
                activeSessionPaths: activeSessionPaths,
                pinnedRelativePaths: pinnedRelativePaths,
                protectedInFlightPaths: protectedInFlightPaths
            )
        }.value
    }

    /// `onlySourceID` 不为 nil 时只看这一个源的子目录(音乐源 › 本源占用)。
    nonisolated private static func audioCacheBreakdown(
        basePath: URL,
        aliveSourceIDs: Set<String>,
        activeSessionPaths: Set<String>,
        pinnedRelativePaths: Set<String>,
        protectedInFlightPaths: Set<String>,
        onlySourceID: String? = nil
    ) -> AudioCacheBreakdown {
        var result = AudioCacheBreakdown()

        guard var subdirs = try? FileManager.default.contentsOfDirectory(
            at: basePath, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return result }
        if let onlySourceID {
            subdirs = subdirs.filter { $0.lastPathComponent == onlySourceID }
        }

        // 先收集所有 .partial.prewarmed marker 路径, 后面判断 .partial 是否
        // 是「预热种子」时用。
        let fm = FileManager.default
        var prewarmMarkers: Set<String> = []
        for sourceDir in subdirs {
            guard (try? sourceDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if let e = fm.enumerator(at: sourceDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                while let fileURL = e.nextObject() as? URL {
                    if fileURL.lastPathComponent.hasSuffix(".partial.prewarmed") {
                        prewarmMarkers.insert(fileURL.path)
                    }
                }
            }
        }

        for sourceDir in subdirs {
            guard (try? sourceDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let sid = sourceDir.lastPathComponent
            let isOrphan = !aliveSourceIDs.contains(sid)
            if isOrphan { result.orphanedSourceIDs.insert(sid) }

            let enumerator = fm.enumerator(
                at: sourceDir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey], options: [.skipsHiddenFiles]
            )
            while let fileURL = enumerator?.nextObject() as? URL {
                let size = Int64((try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
                let name = fileURL.lastPathComponent
                if isOrphan {
                    result.orphanedBytes += size
                    continue
                }
                if name.hasSuffix(".partial.prewarmed") {
                    // marker 本身, 算到 prewarm 类
                    result.prewarmSeedBytes += size
                } else if name.hasSuffix(".offline") {
                    if protectedInFlightPaths.contains(fileURL.path) {
                        // 正在跑的离线下载 / 后台整文件预热的暂存文件,
                        // 清理半成品会跳过它 —— 算「正在使用」而不是可清。
                        result.activeBytes += size
                    } else {
                        result.partialBytes += size
                    }
                } else if name.hasSuffix(".partial") {
                    let markerPath = fileURL.path + CloudPlaybackSource.prewarmMarkerSuffix
                    if activeSessionPaths.contains(fileURL.path) {
                        // 当前正在播 / 暂停的歌, 不是真"中断"
                        result.activeBytes += size
                    } else if prewarmMarkers.contains(markerPath) {
                        // 旁边有 marker = prewarm 种子 (head+tail sparse), 设计内
                        result.prewarmSeedBytes += size
                    } else {
                        // 之前播过没下完 + 现在不在活跃 session 里 = 真中断
                        result.partialBytes += size
                    }
                } else {
                    let relativePath = "\(sid)/\(name)"
                    let owner = OfflineDownloadQualityPolicy.canonicalRelativePath(forCompact: relativePath)
                        ?? relativePath
                    if pinnedRelativePaths.contains(owner) {
                        result.pinnedBytes += size
                    } else {
                        result.completedBytes += size
                    }
                }
            }
        }
        return result
    }

    /// 一键清掉所有孤立 sourceID 的整个 cache 子目录。
    func purgeOrphanedAudioCache() async {
        let breakdown = await audioCacheBreakdown()
        guard !breakdown.orphanedSourceIDs.isEmpty else { return }
        // 目录枚举期间用户可能重新添加了同 id 的源: 结论要跟当前的源表
        // 再核对一次, 不能按开始扫描时的快照下手。
        let liveSourceIDs = Set(((try? await sourcesProvider()) ?? []).map(\.id))
        // 在途传输先取消: 目录一旦被 stage 走, 还在写的下载只会 ENOENT 失败。
        cancelAudioTransfers(forSourceIDs: breakdown.orphanedSourceIDs.subtracting(liveSourceIDs))
        let purgeable = OrphanedSourceCachePurgePolicy.sourceIDsToPurge(
            observedOrphans: breakdown.orphanedSourceIDs,
            liveSourceIDs: liveSourceIDs,
            sourceIDsWithInFlightTransfers: sourceIDsWithInFlightAudioTransfers()
        )
        guard !purgeable.isEmpty else { return }
        deleteSourceCaches(sourceIDs: purgeable)
    }

    /// 当前还有音频传输在写的源 (离线下载 / 后台缓存)。
    private func sourceIDsWithInFlightAudioTransfers() -> Set<String> {
        var sourceIDs = Set(backgroundAudioCacheTasks.values.map(\.sourceID))
        for key in offlineDownloadTasks.keys {
            sourceIDs.insert(Self.sourceID(in: key, separator: "/"))
        }
        for key in offlineCompactionTasks.keys {
            sourceIDs.insert(Self.sourceID(in: key, separator: "/"))
        }
        return sourceIDs
    }

    private func cancelAudioTransfers(forSourceIDs sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty else { return }
        for record in backgroundAudioCacheTasks.values where sourceIDs.contains(record.sourceID) {
            record.task.cancel()
        }
        backgroundAudioCacheTasks = backgroundAudioCacheTasks.filter {
            !sourceIDs.contains($0.value.sourceID)
        }
        let offlineTaskKeys = offlineDownloadTasks.keys.filter {
            sourceIDs.contains(Self.sourceID(in: $0, separator: "/"))
        }
        for key in offlineTaskKeys {
            offlineDownloadTasks[key]?.task.cancel()
            offlineDownloadTasks[key] = nil
        }
        cancelOfflineCompactions(forSourceIDs: sourceIDs)
    }

    /// 一键清掉所有 `.partial` / `.offline` 半成品 (无视 mtime, 等价于用户主动决定
    /// 「不要任何半下载文件了」)。正在播放的 streaming session 与正在跑的离线
    /// 下载所写的那一份在途文件除外 —— 它们由 `audioCacheBreakdown` 单独算作
    /// 「正在使用」, 删掉只会让当前这首歌反复重拉 / 让下载报错变红。
    ///
    /// 枚举与逐文件删除跑在后台执行器上: 整个 audio cache 目录可达 20GB,
    /// 同步枚举会冻结主线程。删除按批进行, 每批之前回主 actor 复核一次
    /// 保护集 —— 后台删的这几秒里用户完全可能开始播另一首歌。
    @discardableResult
    func purgeAllPartialFiles() async -> (freedBytes: Int64, failedCount: Int) {
        let basePath = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(Self.audioCacheDirName)
        let protectedAbsolutePaths = protectedInFlightAudioCachePaths(basePath: basePath)
        let refreshProtection = audioCacheProtectionRefresher(
            basePath: basePath,
            fallbackProtected: protectedAbsolutePaths
        )
        let result = await Task.detached(priority: .utility) {
            await Self.removePartialFiles(
                basePath: basePath,
                protectedAbsolutePaths: protectedAbsolutePaths,
                refreshProtection: refreshProtection
            )
        }.value
        plog("🧹 purgeAllPartialFiles: freed \(result.freedBytes / 1024 / 1024)MB, failed=\(result.failedCount)")
        return result
    }

    /// nonisolated —— 只吃 Sendable 的 URL / Set, 供 `Task.detached` 在后台跑。
    ///
    /// `refreshProtection` 每批删除前复核一次 pinned / 在途集合, 详见
    /// `AudioCacheProtectionRefresher`。复核新增的文件只是跳过, 不计入
    /// `failedCount` —— 用户没做错任何事, 不该看到「N 个文件删除失败」。
    nonisolated static func removePartialFiles(
        basePath: URL,
        protectedAbsolutePaths: Set<String>,
        batchSize: Int = audioCacheDeletionBatchSize,
        refreshProtection: AudioCacheProtectionRefresher? = nil
    ) async -> (freedBytes: Int64, failedCount: Int) {
        var freed: Int64 = 0
        var failed = 0
        guard let enumerator = FileManager.default.enumerator(
            at: basePath, includingPropertiesForKeys: [.totalFileAllocatedSizeKey], options: [.skipsHiddenFiles]
        ) else { return (0, 0) }
        var partials: [(URL, Int64)] = []
        while let fileURL = enumerator.nextObject() as? URL {
            let name = fileURL.lastPathComponent
            guard name.hasSuffix(".partial") || name.hasSuffix(".partial.prewarmed") || name.hasSuffix(".offline") else { continue }
            if protectedAbsolutePaths.contains(fileURL.path) { continue }
            let size = Int64((try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
            partials.append((fileURL, size))
        }
        var pinned: Set<String> = []
        var protectedPaths = protectedAbsolutePaths
        var index = 0
        let batchStride = max(1, batchSize)
        while index < partials.count {
            if let refreshProtection {
                let refreshed = await refreshProtection()
                pinned = refreshed.pinned
                protectedPaths = refreshed.protected
            }
            let upperBound = min(index + batchStride, partials.count)
            for (url, size) in partials[index..<upperBound] {
                if audioCacheClearShouldSkip(
                    fileURL: url,
                    basePath: basePath,
                    pinnedRelativePaths: pinned,
                    protectedAbsolutePaths: protectedPaths
                ) { continue }
                do {
                    try FileManager.default.removeItem(at: url)
                    freed += size
                } catch {
                    failed += 1
                }
            }
            index = upperBound
        }
        return (freed, failed)
    }

    /// 在途文件的绝对路径快照: 正在播放/暂停的 streaming session `.partial`
    /// (含它的 prewarm marker), 以及正在跑的离线下载 `.offline` 暂存文件。
    ///
    /// 删掉这些文件不会让写入端立刻失败退出 —— CloudPlaybackSource 每次读写
    /// 都重新打开 FileHandle, 于是这首歌之后每次读都 miss、写回永远合并不进
    /// ranges, 播放退化成整块重复拉流且再也无法 promote; 离线任务则在下一个
    /// chunk 抛错、行变红。所以「清缓存」必须跳过它们, 而不是指望 OS 拒绝
    /// unlink。
    ///
    /// 后台自动缓存的「整文件」模式复用同一个 `performOfflineDownload`, 写的
    /// 是同一份 `<canonical>.offline`, 但只登记在 `backgroundAudioCacheTasks`
    /// 里 (`backgroundAudioCacheTask` 明确要求 `offlineDownloadTasks` 里没有
    /// 同 key 的任务), 所以它的 taskKey 必须一起算进保护集 —— 否则「清理
    /// 半成品」会 unlink 掉正在预热的暂存文件, 预热任务在下一个 chunk
    /// 重开 FileHandle 时直接 ENOENT 失败。
    private func protectedInFlightAudioCachePaths(basePath: URL) -> Set<String> {
        Self.protectedInFlightAudioCachePaths(
            basePath: basePath,
            sessionPaths: CloudPlaybackSource.activeSessionPaths(),
            offlineDownloadTaskKeys: Set(offlineDownloadTasks.keys),
            backgroundAudioCacheTaskKeys: Set(backgroundAudioCacheTasks.values.map(\.taskKey))
        )
    }

    /// nonisolated —— 只吃 Sendable 的快照, 两类在途下载的 taskKey 分开传,
    /// 让「后台预热写的 `.offline` 也受保护」可以被单测直接钉住。
    nonisolated static func protectedInFlightAudioCachePaths(
        basePath: URL,
        sessionPaths: Set<String>,
        offlineDownloadTaskKeys: Set<String>,
        backgroundAudioCacheTaskKeys: Set<String>
    ) -> Set<String> {
        var protectedPaths = sessionPaths
        for path in sessionPaths {
            protectedPaths.insert(path + CloudPlaybackSource.prewarmMarkerSuffix)
        }
        for taskKey in offlineDownloadTaskKeys.union(backgroundAudioCacheTaskKeys) {
            let canonical = basePath.appendingPathComponent(taskKey)
            protectedPaths.insert(canonical.path + ".offline")
            protectedPaths.insert(refreshCacheURL(for: canonical).path + ".offline")
        }
        return protectedPaths
    }

    /// 后台删除跑到一半时用来重新取保护快照的回调。
    ///
    /// 枚举 + unlink 整个 audio cache 目录可以跑好几秒, 这期间主 actor
    /// 完全可以开新的 streaming session、或让一次离线下载完成并 pin。用
    /// 最开始那一份快照一路删到底, 等于把这些「快照之后才出现」的在途文件
    /// unlink 掉 —— 写入端 (`writeToCacheInCurrentEpoch` / `writeOfflineChunk`)
    /// 每次都按路径重开 FileHandle, 于是之后每次写都静默丢进被删掉的 inode,
    /// 这首歌再也 promote 不了。所以每批删除前都回主 actor 复核一次。
    typealias AudioCacheProtectionRefresher =
        @Sendable () async -> (pinned: Set<String>, protected: Set<String>)

    /// 组装 `AudioCacheProtectionRefresher`: pinned 走 AudioCacheManager
    /// 这个 actor, 在途集合回主 actor 重算。SourceManager 已经释放时退回
    /// 调用方最初那份快照 —— 宁可少删, 不能误删在途文件。
    private func audioCacheProtectionRefresher(
        basePath: URL,
        fallbackProtected: Set<String>
    ) -> AudioCacheProtectionRefresher {
        { [weak self] in
            let pinned = await AudioCacheManager.shared.pinnedRelativePaths()
            let refreshedProtected = await MainActor.run { () -> Set<String>? in
                self?.protectedInFlightAudioCachePaths(basePath: basePath)
            }
            return (pinned, refreshedProtected ?? fallbackProtected)
        }
    }

    /// 一次整库改名会带来上千首歌的迁移决定。决定、任务取消和保护集合
    /// 全部留在主 actor 上, 真正的文件系统调用 (每首歌二十多个 syscall)
    /// 交给后台执行器, 结果再回主 actor 更新 LRU 账本。
    private struct PathKeyedCacheReconciliation: Sendable {
        let plan: PathKeyedCacheReconciliationPlan
        let previousAudioURL: URL
        let currentAudioURL: URL
        let previousCloudURL: URL
        let currentCloudURL: URL
        let previousRelativePath: String
        let currentRelativePath: String
    }

    private struct PathKeyedCacheReconciliationOutcome: Sendable {
        let plan: PathKeyedCacheReconciliationPlan
        let previousRelativePath: String
        let currentRelativePath: String
        let migratedAudioBytes: Int64?
    }

    /// 连续两次位置变更必须按到达顺序落盘, 所以串成一条链而不是各起一个
    /// 任务: 后一次迁移不能抢在前一次的重命名之前。
    private func enqueuePathKeyedCacheReconciliation(
        previousSongs: [Song],
        currentSongs: [Song]
    ) {
        let observedIDs = Set(previousSongs.map(\.id)).intersection(offlineAudioObservedSongs.keys)
        for songID in observedIDs { stopObservingOfflineAudioSong(songID) }
        for song in currentSongs where observedIDs.contains(song.id) { observeOfflineAudioSong(song) }
        let pending = pathKeyedReconcileTask
        pathKeyedReconcileTask = Task { @MainActor [weak self] in
            await pending?.value
            guard let self else { return }
            await self.reconcilePathKeyedCaches(
                previousSongs: previousSongs,
                currentSongs: currentSongs
            )
        }
    }

    private func reconcilePathKeyedCaches(
        previousSongs: [Song],
        currentSongs: [Song]
    ) async {
        let currentByID = Dictionary(
            currentSongs.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let cachesRoot = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        let activeSessionPaths = CloudPlaybackSource.activeSessionPaths()
        var work: [PathKeyedCacheReconciliation] = []

        for previous in previousSongs {
            guard let current = currentByID[previous.id],
                  current.sourceID == previous.sourceID,
                  current.filePath != previous.filePath else { continue }

            // 改了位置的源, 旧文件名比对结果不再可信。
            resolvedLegacyAudioCacheNames[previous.sourceID] = nil
            forgetLegacyAudioCacheLookups(sourceID: previous.sourceID)

            let previousTaskKey = audioCacheRelativePath(for: previous)
            offlineDownloadTasks[previousTaskKey]?.task.cancel()
            offlineDownloadTasks[previousTaskKey] = nil
            cancelOfflineCompaction(path: previousTaskKey)
            preservingAutomaticRefreshPaths.remove(previousTaskKey)
            contentChangeProtectionPendingPaths.remove(previousTaskKey)
            contentChangeInvalidationGenerationByPath[previousTaskKey] = nil
            blockedUntrustedAudioCachePaths.remove(previousTaskKey)
            backgroundAudioCacheTasks[previous.id]?.task.cancel()
            backgroundAudioCacheTasks[previous.id] = nil

            let decision = SourceStableCacheTransitionPolicy.decision(
                previousPath: previous.filePath,
                currentPath: current.filePath,
                previousRevision: previous.revision,
                currentRevision: current.revision,
                previousSize: previous.fileSize,
                currentSize: current.fileSize,
                serverRekeyedSameObject: SubsonicSongIdentityCarryPolicy.isCanonicalRekey(
                    previousPath: previous.filePath,
                    currentPath: current.filePath,
                    canonicalID: { NavidromeCanonicalIDPolicy.canonicalID($0) }
                )
            )
            let previousAudioURL = audioCacheDirectory(for: previous.sourceID)
                .appendingPathComponent(cacheFileName(for: previous))
            let currentAudioURL = audioCacheDirectory(for: current.sourceID)
                .appendingPathComponent(cacheFileName(for: current))
            let previousRelativePath = audioCacheRelativePath(for: previous)
            let currentRelativePath = audioCacheRelativePath(for: current)
            let cloudCacheDirectory = cachesRoot
                .appendingPathComponent("primuse_cloud_cache")
                .appendingPathComponent(previous.sourceID)
                .appendingPathComponent(
                    MusicSourceSecurityRevision.cacheNamespace(for: previous.sourceID)
                )
            let previousCloudURL = cloudCacheDirectory.appendingPathComponent(
                CloudDriveHelper.cacheFileName(for: previous.filePath)
            )
            let currentCloudURL = cloudCacheDirectory.appendingPathComponent(
                CloudDriveHelper.cacheFileName(for: current.filePath)
            )

            // 迁移会连带删掉目标位置的 `.partial` / `.offline` 兄弟文件,
            // 所以目标路径一旦已经有人在写, 这一份就不能动: 新写入的字节
            // 比旧位置的缓存更值钱, 旧文件留给常规 LRU 回收。
            let plan = PathKeyedCacheReconciliationPolicy.plan(
                decision: decision,
                hasInFlightOfflineDownloadAtDestination: offlineDownloadTasks[currentRelativePath] != nil,
                hasInFlightBackgroundCacheForSong: backgroundAudioCacheTasks.values.contains {
                    $0.taskKey == currentRelativePath
                },
                hasActivePlaybackUseAtDestination: (activePlaybackAudioCachePaths[currentRelativePath] ?? 0) > 0,
                hasActiveStreamingSessionAtDestination: activeSessionPaths.contains(
                    currentAudioURL.path + ".partial"
                )
            )
            guard plan != .skip else { continue }
            if plan == .invalidate {
                setOfflineAudioSnapshot(.notCached, for: previous.id)
            }
            work.append(PathKeyedCacheReconciliation(
                plan: plan,
                previousAudioURL: previousAudioURL,
                currentAudioURL: currentAudioURL,
                previousCloudURL: previousCloudURL,
                currentCloudURL: currentCloudURL,
                previousRelativePath: previousRelativePath,
                currentRelativePath: currentRelativePath
            ))
        }

        guard !work.isEmpty else { return }
        // 主 actor 让出去之前先占住目标路径: 这一批在后台搬文件的几秒里,
        // 自动离线下载与后台缓存完全可能就着新路径开工, 而迁移会把它们的
        // 暂存文件一起删掉。占用在本函数退出时一定释放 (含出错路径)。
        let reservedDestinations = Set(work.map(\.currentRelativePath))
            .subtracting(pathKeyedReconcileReservedDestinations)
        pathKeyedReconcileReservedDestinations.formUnion(reservedDestinations)
        defer { pathKeyedReconcileReservedDestinations.subtract(reservedDestinations) }
        let outcomes = await Task.detached(priority: .utility) { [work] in
            Self.applyPathKeyedCacheReconciliation(work)
        }.value

        for outcome in outcomes {
            switch outcome.plan {
            case .skip:
                continue
            case .migrate:
                guard let migratedAudioBytes = outcome.migratedAudioBytes else { continue }
                await AudioCacheManager.shared.migrateEntry(
                    from: outcome.previousRelativePath,
                    to: outcome.currentRelativePath,
                    byteCount: migratedAudioBytes
                )
            case .invalidate:
                await AudioCacheManager.shared.removeEntry(path: outcome.previousRelativePath)
            }
        }
    }

    /// 等到迁移批次放开这个目标路径为止。等待上限是这条串行链本身, 中途
    /// 不做任何写入决定 —— 调用方回来后照常重新检查缓存是否已经存在。
    private func awaitPathKeyedReconcileReservation(for relativePath: String) async {
        var awaitedBatches = 0
        while pathKeyedReconcileReservedDestinations.contains(relativePath),
              let batch = pathKeyedReconcileTask,
              awaitedBatches < 4 {
            awaitedBatches += 1
            await batch.value
        }
        if pathKeyedReconcileReservedDestinations.contains(relativePath) {
            plog("⚠️ Cache: destination still held by a path migration, continuing for \(relativePath)")
        }
    }

    nonisolated private static func applyPathKeyedCacheReconciliation(
        _ work: [PathKeyedCacheReconciliation]
    ) -> [PathKeyedCacheReconciliationOutcome] {
        var outcomes: [PathKeyedCacheReconciliationOutcome] = []
        outcomes.reserveCapacity(work.count)
        for item in work {
            switch item.plan {
            case .skip:
                continue
            case .migrate:
                let migratedAudioBytes: Int64?
                do {
                    migratedAudioBytes = try SourceStableCacheFileMigration.migrateCompletedFile(
                        from: item.previousAudioURL,
                        to: item.currentAudioURL
                    )
                } catch {
                    migratedAudioBytes = nil
                    plog("⚠️ Stable audio cache migration failed: \(error.localizedDescription)")
                }
                // 转成精简副本的离线歌曲盘上只剩副本, 跟着一起搬。
                let migratedCompactBytes: Int64?
                do {
                    migratedCompactBytes = try SourceStableCacheFileMigration.migrateCompletedFile(
                        from: OfflineCompactArtifact.url(forCanonical: item.previousAudioURL),
                        to: OfflineCompactArtifact.url(forCanonical: item.currentAudioURL)
                    )
                } catch {
                    migratedCompactBytes = nil
                    plog("⚠️ Stable compact audio migration failed: \(error.localizedDescription)")
                }
                do {
                    try SourceStableCacheFileMigration.migrateCompletedFile(
                        from: item.previousCloudURL,
                        to: item.currentCloudURL
                    )
                } catch {
                    plog("⚠️ Stable cloud cache migration failed: \(error.localizedDescription)")
                }
                outcomes.append(PathKeyedCacheReconciliationOutcome(
                    plan: item.plan,
                    previousRelativePath: item.previousRelativePath,
                    currentRelativePath: item.currentRelativePath,
                    migratedAudioBytes: migratedAudioBytes ?? migratedCompactBytes
                ))
            case .invalidate:
                Self.removeCacheFileFamily(at: item.previousAudioURL)
                try? FileManager.default.removeItem(at: item.previousCloudURL)
                outcomes.append(PathKeyedCacheReconciliationOutcome(
                    plan: item.plan,
                    previousRelativePath: item.previousRelativePath,
                    currentRelativePath: item.currentRelativePath,
                    migratedAudioBytes: nil
                ))
            }
        }
        return outcomes
    }

    func deleteAudioCache(for song: Song) {
        if editorTagRead?.key.songID == song.id { editorTagRead = nil }

        backgroundAudioCacheTasks[song.id]?.task.cancel()
        cancelOfflineCompaction(path: audioCacheRelativePath(for: song))
        let cacheURL = cacheURL(for: song)
        let relativePath = audioCacheRelativePath(for: song)
        // Publish removal before unlinking cache aliases. A conversion lease
        // ending concurrently must not restore or re-publish the removed file.
        try? AudioCacheManager.shared.downloadStore.remove(relativePath, recordRemoval: true)
        Self.removeCacheFileFamily(at: cacheURL)
        deleteConnectorTempCaches(for: song)
        preservingAutomaticRefreshPaths.remove(relativePath)
        contentChangeProtectionPendingPaths.remove(relativePath)
        contentChangeInvalidationGenerationByPath[relativePath] = nil
        blockedUntrustedAudioCachePaths.remove(relativePath)
        Task { await AudioCacheManager.shared.removeEntry(path: relativePath) }
        setOfflineAudioSnapshot(.notCached, for: song.id)
    }

    func deleteLocalCaches(for song: Song) {
        deleteLocalCaches(for: [song])
    }

    /// Content revisions are different from removals: an Always Download
    /// artifact remains a valid same-account fallback until the replacement is
    /// fully transferred and atomically installed. Classification consults both
    /// the live desired set and the durable playlist ownership manifest before
    /// any canonical audio bytes are deleted.
    private func invalidateLocalCachesForContentChanges(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        contentChangeInvalidationGeneration += 1
        let generation = contentChangeInvalidationGeneration
        let candidatePaths = Set(songs.map { audioCacheRelativePath(for: $0) })
        for path in candidatePaths {
            contentChangeInvalidationGenerationByPath[path] = generation
        }

        // Fail closed against destructive invalidation while the manifest actor
        // is being consulted. Live playlist ownership can be protected
        // immediately; cold-start ownership is added when the durable query
        // returns.
        contentChangeProtectionPendingPaths.formUnion(candidatePaths)
        preservingAutomaticRefreshPaths.formUnion(songs.compactMap { song in
            automaticPlaylistPinnedSongsByID[song.id] == nil
                ? nil
                : audioCacheRelativePath(for: song)
        })

        Task { [weak self] in
            let persistedPaths = await AudioCacheManager.shared
                .automaticPlaylistPinnedRelativePaths(matching: candidatePaths)
            guard let self else { return }
            let currentPaths = Set(candidatePaths.filter {
                self.contentChangeInvalidationGenerationByPath[$0] == generation
            })
            guard !currentPaths.isEmpty else { return }

            let livePaths = Set(songs.compactMap { song -> String? in
                let path = self.audioCacheRelativePath(for: song)
                guard currentPaths.contains(path),
                      self.automaticPlaylistPinnedSongsByID[song.id] != nil else {
                    return nil
                }
                return path
            })
            let protectedPaths = AutomaticOfflineContentChangePolicy.protectedPaths(
                candidates: currentPaths,
                livePlaylistPaths: livePaths,
                persistedPlaylistPaths: persistedPaths,
                blockedUntrustedPaths: self.blockedUntrustedAudioCachePaths
            )

            for path in currentPaths {
                self.contentChangeInvalidationGenerationByPath[path] = nil
            }
            self.contentChangeProtectionPendingPaths.subtract(currentPaths)
            self.preservingAutomaticRefreshPaths.formUnion(protectedPaths)
            let currentSongs = songs.filter {
                currentPaths.contains(self.audioCacheRelativePath(for: $0))
            }
            self.deleteLocalCaches(
                for: currentSongs,
                preserveFreshMetadataAssets: true,
                preservingAudioPaths: protectedPaths
            )
        }
    }

    @discardableResult
    func deleteLocalCaches(
        for songs: [Song],
        preserveFreshMetadataAssets: Bool = false,
        preservingAudioPaths: Set<String> = [],
        removedFromLibrary: Bool = false
    ) -> Task<Void, Never>? {
        guard !songs.isEmpty else { return nil }
        let needsPathInvalidation = !preservingAudioPaths.isEmpty
            || !offlineCompactionTasks.isEmpty
            || !preservingAutomaticRefreshPaths.isEmpty
            || !contentChangeProtectionPendingPaths.isEmpty
            || !contentChangeInvalidationGenerationByPath.isEmpty
            || !blockedUntrustedAudioCachePaths.isEmpty
        for song in songs {
            autoreleasepool {
                backgroundAudioCacheTasks[song.id]?.task.cancel()
                let hasSnapshot = offlineAudioSnapshots[song.id] != nil
                    || offlineAudioSnapshotEntries[song.id] != nil
                    || offlineAudioSnapshotVersions[song.id] != nil
                if needsPathInvalidation || hasSnapshot || !removedFromLibrary {
                    let path = audioCacheRelativePath(for: song)
                    cancelOfflineCompaction(path: path)
                    if preservingAudioPaths.contains(path) {
                        preservingAutomaticRefreshPaths.insert(path)
                    } else {
                        preservingAutomaticRefreshPaths.remove(path)
                        contentChangeProtectionPendingPaths.remove(path)
                        contentChangeInvalidationGenerationByPath[path] = nil
                        blockedUntrustedAudioCachePaths.remove(path)
                        if hasSnapshot || !removedFromLibrary {
                            setOfflineAudioSnapshot(.notCached, for: song.id)
                        }
                    }
                }
                if let path = Self.normalizedMusicVideoPath(for: song),
                   URL(string: path)?.scheme == nil {
                    musicVideoCacheDownloads.cancel(
                        key: Self.musicVideoCacheKey(sourceID: song.sourceID, path: path)
                    )
                }
            }
        }
        if songs.count == 1, let song = songs.first {
            CachedArtworkView.invalidateCache(for: song.id)
            if let coverRef = song.coverArtFileName {
                CachedArtworkView.invalidateCache(for: coverRef)
            }
        } else if preserveFreshMetadataAssets {
            CachedArtworkView.invalidateCache(forSongs: songs)
        } else {
            CachedArtworkView.clearMemoryCache()
        }

        let cachesRoot = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        let tempRoot = FileManager.default.temporaryDirectory
        let namespaces = Dictionary(uniqueKeysWithValues: Set(songs.map(\.sourceID)).map {
            ($0, MusicSourceSecurityRevision.cacheNamespace(for: $0))
        })
        // Bound both Foundation temporaries and queued actor work. A directory
        // change can remove tens of thousands of tracks at once.
        return Task.detached(priority: .utility) {
            for start in stride(from: 0, to: songs.count, by: 128) {
                if Task.isCancelled { return }
                let batch = Array(songs[start..<min(start + 128, songs.count)])
                let audioPaths = autoreleasepool {
                    var paths: [String] = []
                    for song in batch {
                        autoreleasepool {
                            let targets = Self.localCacheTargets(
                                for: song, cachesRoot: cachesRoot, tempRoot: tempRoot,
                                connectorNamespace: namespaces[song.sourceID]!,
                                preservingAudioPaths: preservingAudioPaths
                            )
                            for target in targets { Self.removeCacheFileFamily(at: target) }
                            let path = "\(song.sourceID)/\(Self.cacheFileName(for: song))"
                            if !preservingAudioPaths.contains(path) { paths.append(path) }
                        }
                    }
                    return paths
                }
                await AudioCacheManager.shared.removeEntries(paths: audioPaths)
                if preserveFreshMetadataAssets {
                    await MetadataAssetStore.shared.invalidateMissingCaches(for: batch)
                } else {
                    await MetadataAssetStore.shared.invalidateCaches(forSongIDs: batch.map(\.id))
                }
                await Task.yield()
            }
        }
    }

    private nonisolated static func localCacheTargets(
        for song: Song, cachesRoot: URL, tempRoot: URL,
        connectorNamespace: String, preservingAudioPaths: Set<String>
    ) -> [URL] {
        var cacheTargets: [URL] = []
        let audioName = Self.cacheFileName(for: song)
        let audioRelativePath = "\(song.sourceID)/\(audioName)"
        if !preservingAudioPaths.contains(audioRelativePath) {
            cacheTargets.append(Self.cacheFileURL(
                cachesRoot,
                [Self.audioCacheDirName, song.sourceID, audioName]
            ))
        }

        let cacheName = CacheFileNamePolicy.make(path: song.filePath)
        let legacyName = CacheFileNamePolicy.legacySanitized(path: song.filePath)
        let sourceID = song.sourceID
        func scoped(_ root: URL, _ directory: String, _ name: String) -> URL {
            Self.cacheFileURL(root, [directory, sourceID, connectorNamespace, name])
        }
        cacheTargets.append(scoped(tempRoot, "primuse_smb_cache", cacheName))
        cacheTargets.append(scoped(tempRoot, "primuse_smb_cache", legacyName))
        cacheTargets.append(scoped(tempRoot, "primuse_ftp_cache", legacyName))
        cacheTargets.append(scoped(tempRoot, "primuse_sftp_cache", cacheName))
        cacheTargets.append(scoped(tempRoot, "primuse_webdav_cache", cacheName))
        cacheTargets.append(scoped(cachesRoot, "primuse_s3_cache", cacheName))
        if let nfsName = NFSSelectionPathCodec.cacheFileName(for: song.filePath) {
            cacheTargets.append(scoped(tempRoot, "primuse_nfs_cache", nfsName))
        }
        if let upnpURL = URL(string: song.filePath),
           let scheme = upnpURL.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            let upnpName = CacheFileNamePolicy.make(
                path: upnpURL.absoluteString,
                preferredExtension: upnpURL.pathExtension.isEmpty ? "bin" : upnpURL.pathExtension
            )
            cacheTargets.append(scoped(tempRoot, "primuse_upnp_cache", upnpName))
        }

        if let mvPath = Self.normalizedMusicVideoPath(for: song),
           URL(string: mvPath)?.scheme == nil {
            cacheTargets.append(scoped(
                cachesRoot,
                Self.videoCacheDirName,
                Self.videoCacheFileName(sourceID: song.sourceID, path: mvPath)
            ))
        }
        return cacheTargets
    }

    /// 拼缓存文件路径且不碰文件系统: 前几级按目录、最后一级按文件给出提示。
    nonisolated static func cacheFileURL(_ root: URL, _ components: [String]) -> URL {
        var url = root
        for (index, component) in components.enumerated() {
            url = url.appending(
                path: component,
                directoryHint: index == components.count - 1 ? .notDirectory : .isDirectory
            )
        }
        return url
    }

    /// Source removal already deletes whole per-source audio/video/temp
    /// directories, so do not expand every song into six individual file
    /// deletion operations. Only legacy WebDAV cache files lack a source
    /// directory and still require per-song paths.
    private func deleteLocalCachesForRemovedSources(
        _ sourceIDs: Set<String>,
        songs: [Song],
        songIDs: Set<String>
    ) {
        guard !sourceIDs.isEmpty else { return }
        removeOfflineAudioSnapshots(forSongIDs: songIDs)
        musicVideoCacheDownloads.cancelAll { sourceIDs.contains(Self.sourceID(in: $0, separator: ":")) }

        CachedArtworkView.clearMemoryCache()

        let legacyWebDAVRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse_webdav_cache")
        let removedAt = Date()
        SourceCacheReclamationQueue.enqueue { [songs, legacyWebDAVRoot] in
            await Self.removeLegacyWebDAVCaches(for: songs, root: legacyWebDAVRoot)
        }
        // 曲库没装好时不知道留下的歌还在用哪些封面、歌词:不知道就不删(多留的缓存以后还能清,删错的回不来)。
        guard librarySongsAreLoaded() else { return }
        let retainingSongs = songsProvider()
        SourceCacheReclamationQueue.enqueue { [songs, songIDs, retainingSongs, removedAt] in
            guard !Task.isCancelled else { return }
            await MetadataAssetStore.shared.invalidateRemovedSongCaches(
                songs: songs, songIDs: songIDs, retainingSongs: retainingSongs, lastWrittenBefore: removedAt
            )
        }
    }

    nonisolated static func removeLegacyWebDAVCaches(for songs: [Song], root: URL) async {
        let fm = FileManager.default
        var pacer = CacheCleanupPacer()
        do {
            let entries = (try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            )) ?? []
            var remaining = Set<String>()
            for entry in entries {
                try await pacer.checkpoint()
                if (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    remaining.insert(entry.lastPathComponent)
                }
            }
            for song in songs {
                guard !remaining.isEmpty else { return }
                try await pacer.checkpoint()
                autoreleasepool {
                    let name = CacheFileNamePolicy.legacySanitized(path: song.filePath)
                    let matches = AudioCachePathFamily.relativePaths(for: name).intersection(remaining)
                    guard !matches.isEmpty else { return }
                    let target = cacheFileURL(root, [name])
                    CloudPlaybackSource.detachSessionFromCache(partialPath: target.path + ".partial")
                    for match in matches {
                        try? fm.removeItem(at: cacheFileURL(root, [match]))
                        remaining.remove(match)
                    }
                }
            }
        } catch is CancellationError { return }
        catch { plog("Source cache cleanup deferred: \(error.localizedDescription)") }
    }

    private func deleteConnectorTempCaches(for song: Song) {
        let cacheName = CacheFileNamePolicy.make(path: song.filePath)
        let legacyName = CacheFileNamePolicy.legacySanitized(path: song.filePath)
        let temp = FileManager.default.temporaryDirectory
        let namespace = MusicSourceSecurityRevision.cacheNamespace(for: song.sourceID)
        func scoped(_ root: String) -> URL {
            temp.appendingPathComponent(root)
                .appendingPathComponent(song.sourceID)
                .appendingPathComponent(namespace)
        }
        let candidates = [
            scoped("primuse_smb_cache").appendingPathComponent(cacheName),
            scoped("primuse_smb_cache").appendingPathComponent(legacyName),
            scoped("primuse_ftp_cache").appendingPathComponent(legacyName),
            scoped("primuse_sftp_cache").appendingPathComponent(cacheName),
            scoped("primuse_sftp_cache").appendingPathComponent(legacyName),
            scoped("primuse_webdav_cache").appendingPathComponent(cacheName),
            temp.appendingPathComponent("primuse_webdav_cache").appendingPathComponent(legacyName),
            FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
                .appendingPathComponent("primuse_s3_cache")
                .appendingPathComponent(song.sourceID)
                .appendingPathComponent(namespace)
                .appendingPathComponent(cacheName),
        ]
        for url in candidates {
            Self.removeCacheFileFamily(at: url)
        }
    }

    private nonisolated static func removeCacheFileFamily(at url: URL) {
        // A song can be playing from these files (a tag edit during
        // playback); it finishes from its own copy instead of losing them.
        CloudPlaybackSource.detachSessionFromCache(partialPath: url.path + ".partial")
        for candidate in cacheFileFamilyURLs(at: url) {
            try? FileManager.default.removeItem(at: candidate)
        }
    }

    private nonisolated static func cacheFileFamilyExists(at url: URL) -> Bool {
        cacheFileFamilyURLs(at: url).contains {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }

    private nonisolated static func cacheFileFamilyURLs(at url: URL) -> [URL] {
        let partial = URL(fileURLWithPath: url.path + ".partial")
        let refresh = refreshCacheURL(for: url)
        return [
            url,
            URL(fileURLWithPath: url.path + ".installing"),
            partial,
            URL(fileURLWithPath: partial.path + CloudPlaybackSource.prewarmMarkerSuffix),
            URL(fileURLWithPath: url.path + ".offline"),
            refresh,
            URL(fileURLWithPath: refresh.path + ".installing"),
            URL(fileURLWithPath: refresh.path + ".offline"),
            OfflineCompactArtifact.url(forCanonical: url),
        ]
    }

    private nonisolated static func refreshCacheURL(for canonical: URL) -> URL {
        URL(fileURLWithPath: canonical.path + ".refresh")
    }

    private nonisolated static func sourceID(in namespacedPath: String, separator: Character) -> String {
        guard let separatorIndex = namespacedPath.firstIndex(of: separator) else {
            return namespacedPath
        }
        return String(namespacedPath[..<separatorIndex])
    }

    private nonisolated static func removeRefreshCacheFiles(at canonical: URL) {
        let refresh = refreshCacheURL(for: canonical)
        try? FileManager.default.removeItem(at: refresh)
        try? FileManager.default.removeItem(
            at: URL(fileURLWithPath: refresh.path + ".installing")
        )
        try? FileManager.default.removeItem(
            at: URL(fileURLWithPath: refresh.path + ".offline")
        )
    }

    private nonisolated static func refreshCacheFilesExist(at canonical: URL) -> Bool {
        let refresh = refreshCacheURL(for: canonical)
        return FileManager.default.fileExists(atPath: refresh.path)
            || FileManager.default.fileExists(atPath: refresh.path + ".installing")
            || FileManager.default.fileExists(atPath: refresh.path + ".offline")
    }

    func deleteSourceCaches(sourceID: String) {
        deleteSourceCaches(sourceIDs: [sourceID])
    }

    /// 删除这些源的全部 per-source 缓存目录 (音频、视频、云盘、S3、封面与
    /// 各传输的临时目录) + LRU 里属于它们的记录。用户删源、停用源, 以及
    /// 清理孤立缓存都走这里。
    func deleteSourceCaches(sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty else { return }
        let removedAt = Date()
        for sourceID in sourceIDs {
            resolvedLegacyAudioCacheNames[sourceID] = nil
            forgetLegacyAudioCacheLookups(sourceID: sourceID)
            MetadataAssetStore.shared.revalidateArtwork(sourceID: sourceID)
        }
        preservingAutomaticRefreshPaths = preservingAutomaticRefreshPaths.filter { path in
            !sourceIDs.contains(Self.sourceID(in: path, separator: "/"))
        }
        contentChangeProtectionPendingPaths = contentChangeProtectionPendingPaths.filter { path in
            !sourceIDs.contains(Self.sourceID(in: path, separator: "/"))
        }
        contentChangeInvalidationGenerationByPath = contentChangeInvalidationGenerationByPath.filter { path, _ in
            !sourceIDs.contains(Self.sourceID(in: path, separator: "/"))
        }
        blockedUntrustedAudioCachePaths = blockedUntrustedAudioCachePaths.filter { path in
            !sourceIDs.contains(Self.sourceID(in: path, separator: "/"))
        }
        for record in backgroundAudioCacheTasks.values where sourceIDs.contains(record.sourceID) {
            record.task.cancel()
        }
        let offlineTaskKeys = offlineDownloadTasks.keys.filter {
            sourceIDs.contains(Self.sourceID(in: $0, separator: "/"))
        }
        for key in offlineTaskKeys {
            offlineDownloadTasks[key]?.task.cancel()
            offlineDownloadTasks[key] = nil
        }
        cancelOfflineCompactions(forSourceIDs: sourceIDs)
        automaticPlaylistPinnedSongsByID = automaticPlaylistPinnedSongsByID.filter {
            !sourceIDs.contains($0.value.sourceID)
        }
        let paths = sourceIDs.flatMap(Self.perSourceCacheDirs(sourceID:))
        // Rename each live directory before scheduling recursive cleanup.
        // Same-volume moves are metadata operations, so even a multi-GB source
        // leaves the active namespace quickly. A restored/re-added source can
        // then create a fresh canonical directory that this cleanup cannot
        // accidentally remove.
        let stagedPaths = Self.stageCacheDirectoriesForDeletion(paths)
        Task { [sourceIDs] in
            await AudioCacheManager.shared.removeAllEntries(
                forSourcePrefixes: sourceIDs.map { "\($0)/" }
            )
        }
        SourceCacheReclamationQueue.enqueue { [stagedPaths] in
            await Self.deleteStagedCacheDirectories(stagedPaths)
        }
        // 同上:共用的封面缓存要对着「留下的歌」筛,曲库没装好时不筛也不删。
        guard librarySongsAreLoaded() else { return }
        let retainingSongs = songsProvider()
        SourceCacheReclamationQueue.enqueue { [sourceIDs, retainingSongs, removedAt] in
            await MetadataAssetStore.shared.invalidateSourceArtworkCaches(
                forSourceIDs: sourceIDs, retainingSongs: retainingSongs, lastWrittenBefore: removedAt
            )
        }
    }

    /// Detach active cache trees with same-parent renames before recursive
    /// deletion. Failed renames are left in place: leaking an OS-reclaimable
    /// cache is safer than a delayed delete racing a newly restored source.
    nonisolated static func stageCacheDirectoriesForDeletion(_ paths: [URL]) -> [URL] {
        let fileManager = FileManager.default
        var staged: [URL] = []
        staged.reserveCapacity(paths.count)
        for path in paths where fileManager.fileExists(atPath: path.path) {
            let destination = path.deletingLastPathComponent().appendingPathComponent(
                "\(SourceFileCacheLayout.stagedDeletionPrefix)\(path.lastPathComponent)-\(UUID().uuidString)",
                isDirectory: true
            )
            do {
                try fileManager.moveItem(at: path, to: destination)
                staged.append(destination)
            } catch {
                plog("⚠️ Source cache detach deferred: \(error.localizedDescription)")
            }
        }
        return staged
    }

    nonisolated static func deleteStagedCacheDirectories(_ paths: [URL]) async {
        let fileManager = FileManager.default
        var pacer = CacheCleanupPacer()
        do {
            for path in paths where SourceFileCacheLayout.isStagedDeletion(entryName: path.lastPathComponent) {
                try await pacer.checkpoint()
                if (try? path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    _ = path.path.withCString { unlink($0) }
                    continue
                }
                guard let enumerator = fileManager.enumerator(
                    at: path, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
                ) else { continue }
                var directories = [path]
                while let entry = enumerator.nextObject() as? URL {
                    try await pacer.checkpoint()
                    autoreleasepool {
                        let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        if values?.isDirectory == true && values?.isSymbolicLink != true {
                            directories.append(entry)
                        } else {
                            _ = entry.path.withCString { unlink($0) }
                        }
                    }
                }
                for directory in directories.reversed() {
                    try await pacer.checkpoint()
                    // Only remove empty directories; never fall back to an
                    // unbounded recursive delete after yielding to other work.
                    _ = directory.path.withCString { rmdir($0) }
                }
            }
        } catch is CancellationError { return }
        catch { plog("Source cache cleanup deferred: \(error.localizedDescription)") }
    }

    /// Retry detached cache trees left by an interrupted reclamation pass.
    /// The worker pauses when the app leaves the foreground.
    func sweepInterruptedCacheDeletions() {
        let parents = Array(Set(
            Self.perSourceCacheDirs(sourceID: "_").map { $0.deletingLastPathComponent() }
        ))
        // 上次没删完的是用户已经删掉的源,接着按默认的 `.utility` 还空间。
        SourceCacheReclamationQueue.enqueue {
            let fileManager = FileManager.default
            var staged: [URL] = []
            for parent in parents {
                guard let names = try? fileManager.contentsOfDirectory(atPath: parent.path) else { continue }
                for name in names where SourceFileCacheLayout.isStagedDeletion(entryName: name) {
                    staged.append(parent.appendingPathComponent(name, isDirectory: true))
                }
            }
            guard !staged.isEmpty else { return }
            await Self.deleteStagedCacheDirectories(staged)
        }
    }

    // MARK: - 存储管理里另外几类缓存

    /// 「音乐源文件缓存」按源分开的占用。`sourceName` 为 nil 表示源已经不在了。
    struct SourceFileCacheUsage: Sendable, Equatable {
        struct Entry: Sendable, Equatable, Identifiable {
            let sourceID: String
            let sourceName: String?
            let bytes: Int64
            var id: String { sourceID }
        }

        /// 从大到小; 已删除的源并成一条放在最后。
        var entries: [Entry] = []
        var totalBytes: Int64 = 0
    }

    private nonisolated static func sourceFileCacheDirectories() -> [(sourceID: String, url: URL)] {
        let fileManager = FileManager.default
        let caches = fileManager.primuseDirectoryURL(for: .cachesDirectory)
        let temp = fileManager.temporaryDirectory
        var result: [(sourceID: String, url: URL)] = []
        for root in SourceFileCacheLayout.roots {
            let base = root.location == .caches ? caches : temp
            let parent = root.isSourcePrefix ? base : base.appendingPathComponent(root.name)
            guard let names = try? fileManager.contentsOfDirectory(atPath: parent.path) else { continue }
            for name in names {
                guard let sourceID = SourceFileCacheLayout.sourceID(entryName: name, root: root) else { continue }
                result.append((sourceID, parent.appendingPathComponent(name, isDirectory: true)))
            }
        }
        return result
    }

    /// 连接器整首下载的原文件、媒体服务器与 Subsonic 的下载、网盘与飞牛封面。
    /// 这些不计入音频缓存上限, 原先存储管理里哪一行都看不到。
    func sourceFileCacheUsage() async -> SourceFileCacheUsage {
        let names = Dictionary(
            ((try? await sourcesProvider()) ?? []).map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let bytesBySource = await Task.detached(priority: .utility) {
            var bytes: [String: Int64] = [:]
            for directory in Self.sourceFileCacheDirectories() {
                bytes[directory.sourceID, default: 0] += Self.allocatedFileBytes(under: directory.url)
            }
            return bytes
        }.value
        var usage = SourceFileCacheUsage()
        var orphanedBytes: Int64 = 0
        for (sourceID, bytes) in bytesBySource where bytes > 0 {
            usage.totalBytes += bytes
            if let name = names[sourceID] {
                usage.entries.append(.init(sourceID: sourceID, sourceName: name, bytes: bytes))
            } else {
                orphanedBytes += bytes
            }
        }
        usage.entries.sort { $0.bytes > $1.bytes }
        if orphanedBytes > 0 {
            usage.entries.append(.init(sourceID: "", sourceName: nil, bytes: orphanedBytes))
        }
        return usage
    }

    /// 只删文件、留着目录: 连接器在创建时建好自己的缓存目录, 之后直接往里写。
    /// 删掉的文件下次需要时会重新下载。
    @discardableResult
    func clearSourceFileCaches() async -> (freedBytes: Int64, failedCount: Int) {
        let result = await Task.detached(priority: .utility) {
            var freed: Int64 = 0
            var failed = 0
            for directory in Self.sourceFileCacheDirectories() {
                let removed = Self.removeFiles(under: directory.url, protectedPaths: [])
                freed += removed.freedBytes
                failed += removed.failedCount
            }
            return (freedBytes: freed, failedCount: failed)
        }.value
        plog("🧹 clearSourceFileCaches: freed \(result.freedBytes / 1024 / 1024)MB, failed=\(result.failedCount)")
        return result
    }

    // MARK: - 一个源在本机的占用(音乐源 › 本源占用)

    /// 「音乐源」里每个源自己的那份本机占用。封面、歌词、简介是各源共用的,
    /// 没法按源分开,仍在「存储」里统一清理,不算在这里。
    struct SourceStorageUsage: Sendable, Equatable {
        var offlineDownloadBytes: Int64 = 0
        var offlineDownloadSongCount = 0
        /// 播过之后留下的缓存:整首的、没听完的片段与预热种子。离线下载不在里面。
        var playbackCacheBytes: Int64 = 0
        /// `playbackCacheBytes` 里没听完的片段与预热种子那部分。
        var partialBytes: Int64 = 0
        /// 正在播放、正在下载的那几首,现在清不掉。
        var inUseBytes: Int64 = 0
        /// 连接器整首下载下来的原文件、网盘与飞牛的封面。
        var sourceFileBytes: Int64 = 0
        var musicVideoBytes: Int64 = 0
        /// 本机导入源:拷进 Primuse 的歌本身。不在这里清,在文件页里删。
        var importedFileBytes: Int64 = 0

        var totalBytes: Int64 {
            offlineDownloadBytes + playbackCacheBytes + inUseBytes + sourceFileBytes + musicVideoBytes
                + importedFileBytes
        }
    }

    /// `songs` 是这个源在曲库里的歌,离线下载按它们对账。
    func sourceStorageUsage(sourceID: String, songs: [Song]) async -> SourceStorageUsage {
        var usage = SourceStorageUsage()
        let offline = await offlineDownloadItems(in: songs)
        usage.offlineDownloadSongCount = offline.count
        usage.offlineDownloadBytes = offline.reduce(0) { $0 + $1.byteCount }

        let caches = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        let basePath = caches.appendingPathComponent(Self.audioCacheDirName)
        let activeSessionPaths = CloudPlaybackSource.activeSessionPaths()
        let pinnedRelativePaths = await AudioCacheManager.shared.pinnedRelativePaths()
        let protectedInFlightPaths = protectedInFlightAudioCachePaths(basePath: basePath)
        let smbDirectory = Self.smbCacheDir.appendingPathComponent(sourceID, isDirectory: true)
        let videoDirectory = caches.appendingPathComponent(Self.videoCacheDirName)
            .appendingPathComponent(sourceID, isDirectory: true)
        let importedDirectory = sourceID == LocalImportService.existingSourceID
            ? LocalImportService.musicDirectory : nil
        let measured = await Task.detached(priority: .utility) {
            let audio = Self.audioCacheBreakdown(
                basePath: basePath,
                aliveSourceIDs: [sourceID],
                activeSessionPaths: activeSessionPaths,
                pinnedRelativePaths: pinnedRelativePaths,
                protectedInFlightPaths: protectedInFlightPaths,
                onlySourceID: sourceID
            )
            let smb = Self.allocatedFileBytes(under: smbDirectory)
            var sourceFiles: Int64 = 0
            for directory in Self.sourceFileCacheDirectories() where directory.sourceID == sourceID {
                sourceFiles += Self.allocatedFileBytes(under: directory.url)
            }
            let video = Self.allocatedFileBytes(under: videoDirectory)
            let imported = importedDirectory.map { Self.allocatedFileBytes(under: $0) } ?? 0
            return (audio: audio, smb: smb, sourceFiles: sourceFiles, video: video, imported: imported)
        }.value
        usage.partialBytes = measured.audio.partialBytes + measured.audio.prewarmSeedBytes
        usage.playbackCacheBytes = measured.audio.completedBytes + measured.smb + usage.partialBytes
        usage.inUseBytes = measured.audio.activeBytes
        usage.sourceFileBytes = measured.sourceFiles
        usage.musicVideoBytes = measured.video
        usage.importedFileBytes = measured.imported
        return usage
    }

    /// 只清这个源播过留下的缓存;离线下载、正在播放和正在下载的照旧留着。
    @discardableResult
    func clearPlaybackCache(sourceID: String) async -> (freedBytes: Int64, failedCount: Int) {
        let songIDs = Set(backgroundAudioCacheTasks.filter { $0.value.sourceID != sourceID }.keys)
        cancelBackgroundAudioCaching(keeping: songIDs)
        let basePath = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(Self.audioCacheDirName)
        let pinnedRelativePaths = await AudioCacheManager.shared.pinnedRelativePaths()
        let protectedAbsolutePaths = protectedInFlightAudioCachePaths(basePath: basePath)
        let refreshProtection = audioCacheProtectionRefresher(
            basePath: basePath,
            fallbackProtected: protectedAbsolutePaths
        )
        let directories = [
            basePath.appendingPathComponent(sourceID, isDirectory: true),
            Self.smbCacheDir.appendingPathComponent(sourceID, isDirectory: true),
        ]
        let result = await Task.detached(priority: .utility) {
            await Self.removeUnpinnedAudioCacheFiles(
                dirs: directories,
                basePath: basePath,
                removableDirPaths: [],
                pinnedRelativePaths: pinnedRelativePaths,
                protectedAbsolutePaths: protectedAbsolutePaths,
                refreshProtection: refreshProtection
            )
        }.value
        await AudioCacheManager.shared.clearUnpinnedAccessEntries(sourceID: sourceID)
        plog("🧹 clearPlaybackCache source=\(sourceID.prefix(8))…: freed \(result.freedBytes / 1024 / 1024)MB, failed=\(result.failedCount)")
        return result
    }

    @discardableResult
    func clearSourceFileCache(sourceID: String) async -> (freedBytes: Int64, failedCount: Int) {
        let result = await Task.detached(priority: .utility) {
            var freed: Int64 = 0
            var failed = 0
            for directory in Self.sourceFileCacheDirectories() where directory.sourceID == sourceID {
                let removed = Self.removeFiles(under: directory.url, protectedPaths: [])
                freed += removed.freedBytes
                failed += removed.failedCount
            }
            return (freedBytes: freed, failedCount: failed)
        }.value
        plog("🧹 clearSourceFileCache source=\(sourceID.prefix(8))…: freed \(result.freedBytes / 1024 / 1024)MB, failed=\(result.failedCount)")
        return result
    }

    @discardableResult
    func clearMusicVideoCache(sourceID: String) async -> (freedBytes: Int64, failedCount: Int) {
        let directory = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(Self.videoCacheDirName)
            .appendingPathComponent(sourceID, isDirectory: true)
        let protectedPaths = protectedVideoCachePaths(including: nil)
        let result = await Task.detached(priority: .utility) {
            Self.removeFiles(under: directory, protectedPaths: protectedPaths)
        }.value
        plog("🧹 clearMusicVideoCache source=\(sourceID.prefix(8))…: freed \(result.freedBytes / 1024 / 1024)MB, failed=\(result.failedCount)")
        return result
    }

    /// 播放过的音乐视频原文件与转换成可播放格式的副本。
    func musicVideoCacheSize() async -> Int64 {
        let root = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(Self.videoCacheDirName)
        let originals = await Task.detached(priority: .utility) {
            Self.allocatedFileBytes(under: root)
        }.value
        let converted = await MusicVideoCompatibilityConverter.shared.diskUsage()
        return originals + converted
    }

    @discardableResult
    func clearMusicVideoCache() async -> (freedBytes: Int64, failedCount: Int) {
        let root = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(Self.videoCacheDirName)
        // 正在下载的那几个(连同 .partial)留着, 与按上限淘汰时同一个保护集。
        let protectedPaths = protectedVideoCachePaths(including: nil)
        let originals = await Task.detached(priority: .utility) {
            Self.removeFiles(under: root, protectedPaths: protectedPaths)
        }.value
        let converted = await MusicVideoCompatibilityConverter.shared.clear()
        let result = (
            freedBytes: originals.freedBytes + converted.freedBytes,
            failedCount: originals.failedCount + converted.failedCount
        )
        plog("🧹 clearMusicVideoCache: freed \(result.freedBytes / 1024 / 1024)MB, failed=\(result.failedCount)")
        return result
    }

    /// 音乐源换了账号或音乐目录后, 原来那份音频缓存整体搬进隔离区留着
    /// (`AudioCacheManager.quarantineSourceCacheDirectoryIfReady`), 之后不再读取。
    func quarantinedAudioCacheSize() async -> Int64 {
        let root = AudioCacheManager.quarantineDirectoryURL
        return await Task.detached(priority: .utility) {
            Self.allocatedFileBytes(under: root)
        }.value
    }

    @discardableResult
    func clearQuarantinedAudioCache() async -> (freedBytes: Int64, failedCount: Int) {
        let root = AudioCacheManager.quarantineDirectoryURL
        let result = await Task.detached(priority: .utility) {
            let removed = Self.removeFiles(under: root, protectedPaths: [])
            // 隔离记录是一组组的目录(metadata.json + payload), 没有别人往里写, 整个删掉。
            if removed.failedCount == 0 {
                try? FileManager.default.removeItem(at: root)
            }
            return removed
        }.value
        plog("🧹 clearQuarantinedAudioCache: freed \(result.freedBytes / 1024 / 1024)MB, failed=\(result.failedCount)")
        return result
    }

    /// 目录下全部普通文件占的磁盘空间, 隐藏文件也算。
    nonisolated static func allocatedFileBytes(under directory: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: keys
        ) else { return 0 }
        var total: Int64 = 0
        while let url = enumerator.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    /// 逐个删掉目录下的普通文件(隐藏文件也删), 目录结构留着。
    /// `protectedPaths` 是 standardized 路径。
    nonisolated static func removeFiles(
        under directory: URL,
        protectedPaths: Set<String>
    ) -> (freedBytes: Int64, failedCount: Int) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: keys
        ) else { return (0, 0) }
        var freed: Int64 = 0
        var failed = 0
        while let url = enumerator.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  !protectedPaths.contains(url.standardizedFileURL.path) else { continue }
            do {
                try FileManager.default.removeItem(at: url)
                freed += Int64(values.totalFileAllocatedSize ?? 0)
            } catch {
                failed += 1
            }
        }
        return (freed, failed)
    }

    /// 清空所有音频缓存。返回 (成功删除字节数, 失败文件数)。
    ///
    /// 之前的版本对整个目录调一次 removeItem(at:), 任何一个文件 handle
    /// 没释放 (audio engine 正在读, NSURLSession 还在写) 就整个失败,
    /// `try?` 又吞错误 — 用户以为清了实际没动。现在先递归枚举每个文件
    /// 单独删, 把 in-flight 文件之外的都干掉, 只对 cache 目录的整个
    /// removeItem 是 best-effort 的最后一步。
    ///
    /// 「in-flight 文件删不掉」不能指望 OS: Darwin 上 unlink 一个还开着
    /// 描述符的文件照样成功。所以正在播放的 session `.partial` 与正在跑的
    /// 离线下载 `.offline` 由 `protectedInFlightAudioCachePaths` 显式跳过,
    /// 既不删也不计入 failed。
    ///
    /// 主 actor 上只取 pinned / in-flight 快照, 枚举与逐文件 unlink 交给
    /// 后台执行器 —— 整个 audio cache 目录可达 20GB, 同步删会冻结主线程。
    /// 但快照只能代表按下按钮那一刻: 删除按批进行, 每批之前回主 actor
    /// 复核一次 pinned / 在途集合, 期间新建的 session `.partial` 与刚
    /// 下完 pin 住的文件都不会被这一轮误删。
    @discardableResult
    func clearAudioCache() async -> (freedBytes: Int64, failedCount: Int) {
        cancelBackgroundAudioCaching(keeping: [])
        let basePath = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(Self.audioCacheDirName)
        let smbCacheDir = Self.smbCacheDir
        let pinnedRelativePaths = await AudioCacheManager.shared.pinnedRelativePaths()
        let protectedAbsolutePaths = protectedInFlightAudioCachePaths(basePath: basePath)
        let refreshProtection = audioCacheProtectionRefresher(
            basePath: basePath,
            fallbackProtected: protectedAbsolutePaths
        )

        let result = await Task.detached(priority: .utility) {
            await Self.removeUnpinnedAudioCacheFiles(
                dirs: [basePath, smbCacheDir],
                basePath: basePath,
                removableDirPaths: [smbCacheDir.path],
                pinnedRelativePaths: pinnedRelativePaths,
                protectedAbsolutePaths: protectedAbsolutePaths,
                refreshProtection: refreshProtection
            )
        }.value

        await AudioCacheManager.shared.clearUnpinnedAccessEntries()
        // 按网络转码产生的临时 mp3 从不进缓存索引, 上面那轮清理看不见它们。
        // 用户按「清理缓存」时把它们一并删掉。
        let freedTranscodeBytes = await Task.detached(priority: .utility) {
            Self.clearAdaptiveTranscodeCache()
        }.value
        plog("🧹 clearAudioCache: freed \((result.freedBytes + freedTranscodeBytes) / 1024 / 1024)MB, failed=\(result.failedCount)")
        return (result.freedBytes + freedTranscodeBytes, result.failedCount)
    }

    /// 清空转码临时目录, 返回释放的字节数。
    @discardableResult
    nonisolated static func clearAdaptiveTranscodeCache() -> Int64 {
        let directory = adaptiveTranscodeDirectoryURL()
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var freed: Int64 = 0
        for entry in entries {
            let size = Int64((try? entry.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            do {
                try manager.removeItem(at: entry)
                freed += size
            } catch {
                continue
            }
        }
        return freed
    }

    /// nonisolated —— 只吃 Sendable 的 URL / Set, 供 `Task.detached` 在后台跑。
    /// `removableDirPaths` 里的目录在本轮没有任何跳过文件时整体删掉。
    ///
    /// `refreshProtection` 每批删除前复核一次 pinned / 在途集合, 详见
    /// `AudioCacheProtectionRefresher`; 复核期间新受保护的文件只是跳过,
    /// 不计入 `failedCount`, 但会让本轮 `skipped` 变成非零 —— 目录整删的
    /// 前提同样是「这一轮真的什么都没留下」。
    nonisolated static func removeUnpinnedAudioCacheFiles(
        dirs: [URL],
        basePath: URL,
        removableDirPaths: Set<String>,
        pinnedRelativePaths: Set<String>,
        protectedAbsolutePaths: Set<String>,
        batchSize: Int = audioCacheDeletionBatchSize,
        refreshProtection: AudioCacheProtectionRefresher? = nil
    ) async -> (freedBytes: Int64, failedCount: Int) {
        var freed: Int64 = 0
        var failed = 0

        for dir in dirs {
            guard let enumerator = FileManager.default.enumerator(
                at: dir,
                includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            // 先收集再删, 避免 enumerator 边删边遍历崩。
            var skipped = 0
            var files: [(URL, Int64)] = []
            while let fileURL = enumerator.nextObject() as? URL {
                guard let values = try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                if audioCacheClearShouldSkip(
                    fileURL: fileURL,
                    basePath: basePath,
                    pinnedRelativePaths: pinnedRelativePaths,
                    protectedAbsolutePaths: protectedAbsolutePaths
                ) {
                    skipped += 1
                    continue
                }
                files.append((fileURL, Int64(values.totalFileAllocatedSize ?? 0)))
            }
            var pinned = pinnedRelativePaths
            var protectedPaths = protectedAbsolutePaths
            var index = 0
            let batchStride = max(1, batchSize)
            while index < files.count {
                if let refreshProtection {
                    let refreshed = await refreshProtection()
                    pinned = refreshed.pinned
                    protectedPaths = refreshed.protected
                }
                let upperBound = min(index + batchStride, files.count)
                for (url, size) in files[index..<upperBound] {
                    if audioCacheClearShouldSkip(
                        fileURL: url,
                        basePath: basePath,
                        pinnedRelativePaths: pinned,
                        protectedAbsolutePaths: protectedPaths
                    ) {
                        skipped += 1
                        continue
                    }
                    do {
                        try FileManager.default.removeItem(at: url)
                        freed += size
                    } catch {
                        failed += 1
                        plog("⚠️ clearAudioCache: cannot remove \(url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                index = upperBound
            }
            // 文件都删完了, 临时目录可以一把删掉。主 audio cache 目录里可能
            // 还保留离线固定文件, 不能递归删目录; 有跳过的在途文件时同理。
            if skipped == 0, removableDirPaths.contains(dir.path) {
                try? FileManager.default.removeItem(at: dir)
            }
        }

        return (freed, failed)
    }

    /// 清缓存时必须留下的文件: 已 pin 的离线文件, 以及正在播放 / 正在下载
    /// 的在途文件。pinned 只按 audio cache 根目录下的相对路径判断, 与
    /// AudioCacheManager 的记账口径一致。
    nonisolated static func audioCacheClearShouldSkip(
        fileURL: URL,
        basePath: URL,
        pinnedRelativePaths: Set<String>,
        protectedAbsolutePaths: Set<String>
    ) -> Bool {
        if protectedAbsolutePaths.contains(fileURL.path) { return true }
        guard let relative = AudioCachePathResolver(root: basePath).relativePath(for: fileURL) else { return false }
        // 离线歌曲转成的精简副本跟着它所属原文件路径的固定走。
        let owner = OfflineDownloadQualityPolicy.canonicalRelativePath(forCompact: relative) ?? relative
        return pinnedRelativePaths.contains(owner)
    }

    /// 启动时清掉超过 `olderThanDays` 没动的 `.partial` 半成品 + 对应的
    /// `.partial.prewarmed` marker。这些文件平时无人管 —— Range streaming
    /// 路径只在歌完整下完后 rename, 用户跳过 / prewarm 完没接着播的歌
    /// 会留下一堆 `.partial` 永久占盘。LRU 也只盯 final 文件, 看不到
    /// `.partial`。
    ///
    /// 只清 mtime 超过阈值的, 现在正在 streaming 的 `.partial` (mtime
    /// 是新的) 不会被误删。
    @discardableResult
    nonisolated static func pruneStalePartialFiles(olderThanDays days: Int = 7) -> Bool {
        // 转精简副本时被打断(退出、被系统挂起)留下的临时 m4a。
        OfflineAudioCompactor.removeStaleStagingFiles()
        let basePath = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(Self.audioCacheDirName)
        guard let enumerator = FileManager.default.enumerator(
            at: basePath,
            includingPropertiesForKeys: [.contentModificationDateKey, .totalFileAllocatedSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return true }

        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        var removedBytes: Int64 = 0
        var removedCount = 0
        while let fileURL = enumerator.nextObject() as? URL {
            guard !withUnsafeCurrentTask(body: { $0?.isCancelled ?? false }) else {
                return false
            }
            let name = fileURL.lastPathComponent
            guard name.hasSuffix(".partial") || name.hasSuffix(".partial.prewarmed") else { continue }
            guard let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .totalFileAllocatedSizeKey]),
                  let mtime = values.contentModificationDate,
                  mtime < cutoff else { continue }
            let size = Int64(values.totalFileAllocatedSize ?? 0)
            if (try? FileManager.default.removeItem(at: fileURL)) != nil {
                removedBytes += size
                removedCount += 1
            }
        }
        if removedCount > 0 {
            let mb = Double(removedBytes) / 1_048_576
            plog("🧹 pruned \(removedCount) stale .partial files (\(String(format: "%.1f", mb)) MB)")
        }
        return true
    }

    /// Starts single-flight cache work for a song without waiting for it.
    /// Streamable Range formats only seed their sparse head/tail cache. Formats
    /// that require a complete local file (notably DTS/FFmpeg) materialize the
    /// canonical audio cache so switching tracks can reuse the finished file.
    /// 返回这一次有没有排上(或接上已有的)后台缓存任务;缓存范围没校验过、已经缓存过等情况下没有。
    @discardableResult
    func cacheInBackground(song: Song, cacheEnabled: Bool = true) -> Bool {
        backgroundAudioCacheTask(for: song, cacheEnabled: cacheEnabled) != nil
    }

    /// Queue prefetch awaits each song in order so a large complete-file format
    /// cannot split bandwidth with the second and third queued tracks.
    /// `rangePrewarmOnly` keeps a sweep to sparse head/tail seeds: the startup
    /// sweep must never turn into a full download of a complete-file format.
    /// - Parameter prefersCompleteFile: download the whole file where only its
    ///   head and tail would be prewarmed. A medley starts the song mid-file and
    ///   blends into it, which needs the audio on this device.
    /// - Parameter queueRank: position after the current song (0 = next).
    ///   The next song gets a longer head; complete files are limited to the
    ///   songs about to play (`UpcomingPlaybackPrefetchPolicy`).
    func cacheForUpcomingPlayback(
        song: Song,
        cacheEnabled: Bool = true,
        rangePrewarmOnly: Bool = false,
        prefersCompleteFile: Bool = false,
        queueRank: Int? = nil
    ) async {
        guard !isSourceManuallyOffline(song.sourceID) else { return }
        // A song that moved closer to the playhead deserves more than the
        // seed started for it at its old position: let that run finish, then
        // lengthen it.
        if let queueRank,
           let existing = backgroundAudioCacheTasks[song.id],
           let existingRank = existing.queueRank,
           existingRank > queueRank {
            await BackgroundAudioCacheTaskWaiter.wait(for: existing.task)
            guard !Task.isCancelled else { return }
        }
        guard let task = backgroundAudioCacheTask(
            for: song,
            cacheEnabled: cacheEnabled,
            rangePrewarmOnly: rangePrewarmOnly,
            prefersCompleteFile: prefersCompleteFile,
            queueRank: queueRank
        ) else { return }
        await task.value
    }

    /// Startup queue prewarm. The caller supplies the resume song first and the
    /// bounded queue projection after it; every admitted song is routed through
    /// the same single-flight registry as queue prefetch, so it deduplicates
    /// against `prefetchNextSong` and stops with `cancelBackgroundAudioCaching`.
    func prewarmStartupQueue(_ songs: [Song]) {
        cancelStartupPrewarm()
        // 需要完整本地文件的格式 (DTS / FFmpeg) 根本不适合稀疏种子, 直接在
        // 登记之前剔除: 否则这条只做种子的记录会被随后的 prefetch 加入,
        // 让那首歌的完整下载在本轮被跳过。
        var songs = songs.filter { song in
            guard !song.isDiscImageTrack else { return false }
            if isCloudBackedLocalSourceID(song.sourceID) { return true }
            return !FileFormatRouter.requiresCompleteLocalFile(song.fileFormat)
        }
        guard automaticAudioCachingEnabled, !songs.isEmpty else { return }
        // 按流量计费的网络上只热恢复的那首和它后面一首。
        let meteredLimit = UpcomingPlaybackPrefetchPolicy.plannedSongCount(
            configured: songs.count,
            isMeteredNetwork: NetworkMonitor.shared.isExpensive || NetworkMonitor.shared.isConstrained
        )
        songs = Array(songs.prefix(meteredLimit))
        guard !songs.isEmpty else { return }

        let admittedIDs = StartupPrewarmAdmissionPolicy.songsToPrewarm(
            resumeSongID: songs.first?.id,
            queueSongIDs: songs.dropFirst().map(\.id),
            alreadyPrewarmedIDs: Set(songs.filter { isPrewarmed(song: $0) }.map(\.id)),
            inFlightBackgroundCacheSongIDs: Set(backgroundAudioCacheTasks.keys),
            requestedCount: max(0, songs.count - 1),
            automaticCachingEnabled: automaticAudioCachingEnabled
        )
        guard !admittedIDs.isEmpty else { return }
        let songsByID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let admitted = admittedIDs.compactMap { songsByID[$0] }
        guard !admitted.isEmpty else { return }

        let runID = UUID()
        startupPrewarmRunID = runID
        startupPrewarmTask = Task { @MainActor [weak self] in
            for song in admitted {
                guard let self, !Task.isCancelled, self.automaticAudioCachingEnabled else { break }
                await self.cacheForUpcomingPlayback(
                    song: song,
                    cacheEnabled: true,
                    rangePrewarmOnly: true,
                    // 恢复播放通常从上次的位置接着放, 开头只要够打开文件即可。
                    queueRank: 1
                )
            }
            self?.finishStartupPrewarm(runID: runID)
        }
    }

    private func cancelStartupPrewarm() {
        startupPrewarmTask?.cancel()
        startupPrewarmTask = nil
        startupPrewarmRunID = nil
    }

    private func finishStartupPrewarm(runID: UUID) {
        guard startupPrewarmRunID == runID else { return }
        startupPrewarmTask = nil
        startupPrewarmRunID = nil
    }

    /// If a user selects a song while its prefetch is still running, join that
    /// transfer instead of starting a duplicate foreground full download.
    func waitForBackgroundAudioCache(for song: Song) async {
        let record = backgroundAudioCacheTasks[song.id]
        let hasUsableCachedAudio = cachedPlaybackURL(for: song) != nil
        guard OfflinePlaybackPolicy.shouldWaitForBackgroundCache(
            hasUsableCachedAudio: hasUsableCachedAudio,
            hasInFlightTask: record != nil
        ), let task = record?.task else {
            if hasUsableCachedAudio {
                record?.task.cancel()
            }
            return
        }
        plog("↩️ Cache: joining in-flight prefetch for '\(song.title)'")
        await BackgroundAudioCacheTaskWaiter.wait(for: task)
    }

    /// Playback is about to start `song`. Join its in-flight prefetch only
    /// when those bytes are needed before the first sound anyway (the open
    /// seed, or a complete file the format requires); otherwise cancel it so
    /// a whole-file transfer or a still-queued seed never delays the start.
    func settleBackgroundAudioCacheForPlayback(of song: Song) async {
        guard let record = backgroundAudioCacheTasks[song.id] else { return }
        if cachedPlaybackURL(for: song) != nil {
            record.task.cancel()
            return
        }
        let requiresCompleteFile = (song.isDiscImageTrack || FileFormatRouter.requiresCompleteLocalFile(song.fileFormat))
            || song.fileSize <= 0
            || song.isStreamDescriptor
        let decision = UpcomingPlaybackPrefetchPolicy.joinDecision(
            phase: record.phase,
            playbackRequiresCompleteFile: requiresCompleteFile,
            completedFraction: offlineAudioSnapshots[song.id]?.progress
        )
        switch decision {
        case .wait:
            plog("↩️ Cache: joining in-flight prefetch for '\(song.title)' phase=\(record.phase)")
            await BackgroundAudioCacheTaskWaiter.wait(for: record.task)
        case .cancelAndProceed:
            plog("⏭ Cache: playback starts without waiting for prefetch of '\(song.title)' phase=\(record.phase)")
            record.task.cancel()
            // A cancelled seed never publishes over a live session (it checks
            // again right before), so this only lets its request wind down
            // instead of sharing the first reads' bandwidth. Rapid Next presses
            // land here, so it stays short.
            await BackgroundAudioCacheTaskWaiter.wait(for: record.task, timeout: .milliseconds(250))
        }
    }

    func cancelBackgroundAudioCaching(keeping songIDs: Set<String>) {
        // 启动预热整体让位: 播放器紧接着会为它真正需要的歌重新排 prefetch。
        cancelStartupPrewarm()
        for (songID, record) in backgroundAudioCacheTasks where !songIDs.contains(songID) {
            record.task.cancel()
        }
    }

    func setAutomaticAudioCachingEnabled(_ enabled: Bool) {
        guard automaticAudioCachingEnabled != enabled else { return }
        automaticAudioCachingEnabled = enabled
        guard !enabled else { return }
        cancelBackgroundAudioCaching(keeping: [])
        CloudPlaybackSource.disablePersistenceForActiveSessions()
    }

    private func backgroundAudioCacheTask(
        for song: Song,
        cacheEnabled: Bool,
        rangePrewarmOnly: Bool = false,
        prefersCompleteFile: Bool = false,
        queueRank: Int? = nil
    ) -> Task<Void, Never>? {
        guard !song.isDiscImageTrack, cacheEnabled,
              automaticAudioCachingEnabled,
              audioCacheReadsAreAllowed(for: song.sourceID),
              cachedPlaybackURL(for: song) == nil,
              offlineDownloadTasks[audioCacheRelativePath(for: song)] == nil else { return nil }
        if let record = backgroundAudioCacheTasks[song.id] {
            return record.task
        }

        let runID = UUID()
        let task = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
            if let queueRank {
                await self.performUpcomingPlaybackCache(
                    song: song,
                    rank: queueRank,
                    rangeSeedOnly: rangePrewarmOnly,
                    prefersCompleteFile: prefersCompleteFile,
                    runID: runID
                )
            } else {
                await self.performBackgroundAudioCache(
                    song: song,
                    cacheEnabled: cacheEnabled,
                    rangePrewarmOnly: rangePrewarmOnly,
                    prefersCompleteFile: prefersCompleteFile,
                    runID: runID
                )
            }
            self.finishBackgroundAudioCacheTask(songID: song.id, runID: runID)
        }
        backgroundAudioCacheTasks[song.id] = BackgroundAudioCacheTaskRecord(
            id: runID,
            sourceID: song.sourceID,
            taskKey: audioCacheRelativePath(for: song),
            task: task,
            queueRank: queueRank
        )
        return task
    }

    /// 这个缓存路径上有没有正在跑的手动离线下载(它与播放缓存写的是同一份文件)。
    func hasOfflineDownloadTask(at relativePath: String) -> Bool {
        offlineDownloadTasks[relativePath] != nil
    }

    private func setBackgroundAudioCachePhase(
        _ phase: UpcomingPlaybackPrefetchPolicy.InFlightPhase,
        songID: String,
        runID: UUID
    ) {
        guard backgroundAudioCacheTasks[songID]?.id == runID else { return }
        backgroundAudioCacheTasks[songID]?.phase = phase
    }

    private func finishBackgroundAudioCacheTask(songID: String, runID: UUID) {
        guard backgroundAudioCacheTasks[songID]?.id == runID else { return }
        backgroundAudioCacheTasks[songID] = nil
    }

    private func performBackgroundAudioCache(
        song: Song,
        cacheEnabled: Bool,
        rangePrewarmOnly: Bool = false,
        prefersCompleteFile: Bool = false,
        runID: UUID
    ) async {
        do {
            try Task.checkCancellation()
            // 任务已经登记在单飞表里, 这里只是让它等迁移批次放开目标路径,
            // 不会被丢掉; 等完照常重新判断缓存是否已经就位。
            await awaitPathKeyedReconcileReservation(for: audioCacheRelativePath(for: song))
            try Task.checkCancellation()
            guard await ensureAudioCacheScopeValidated(for: song.sourceID) else { return }
            guard cachedPlaybackURL(for: song) == nil else { return }

            let sources = try await sourcesProvider()
            guard let source = sources.first(where: { $0.id == song.sourceID }) else {
                plog("⚠️ Cache: source not found for '\(song.title)'")
                return
            }

            // Plain local-disk audio is already durable locally and does not belong
            // in the cache. Cloud-backed local sources (iCloud Drive / File Provider)
            // can be evicted by the OS at any time, so copy materialized tracks into
            // the bounded LRU playback cache.
            if source.type == .local {
                guard isCloudBackedLocalSource(source) else { return }
                try await cacheCloudBackedLocalFile(
                    song: song,
                    source: source,
                    allowsICloudDownload: false,
                    downloadIfNeeded: false,
                    writesToPlaybackCache: true
                )
                return
            }
            // 本次会以转码流播放的曲目, 预取的是**转码产物**而不是原文件:
            // 原文件那份播放根本用不到, 体积还大得多, 在移动网络上正好抵消掉
            // 转码省下的流量。而转码这条链路是「整份下完再解码」, 冷转码的
            // 下载速度受服务端编码速度限制, 不提前备好每首歌开头都要静音等待。
            let plan = transcodePlan(for: song, source: source)
            if case .transcode(let bitRateKbps, let format) = plan {
                setBackgroundAudioCachePhase(.completeFile(.transcoded), songID: song.id, runID: runID)
                await prefetchAdaptiveTranscode(
                    song: song,
                    source: source,
                    bitRateKbps: bitRateKbps,
                    format: format
                )
                return
            }
            guard RangeStreamingPrefetchPolicy.allowsBackgroundPrewarm(for: source.type) else {
                plog("⏩ Cache: skip \(source.type.rawValue) prewarm for '\(song.title)' (foreground Range playback keeps priority)")
                return
            }

            // 计划上面已经解过了, 直接传下去, 别再解一遍设置 JSON。
            let usesRangeStreaming = shouldUseRangeStreamingForPlayback(
                source: source,
                song: song,
                plan: plan
            )
            var mode = RangeStreamingPrefetchPolicy.backgroundCacheMode(
                cacheEnabled: cacheEnabled,
                supportsRangeStreaming: source.supportsRangeStreaming,
                hasKnownFileSize: song.fileSize > 0,
                usesRangeStreamingForPlayback: usesRangeStreaming,
                requiresCompleteLocalFile: (song.isDiscImageTrack || FileFormatRouter.requiresCompleteLocalFile(song.fileFormat))
            )
            guard mode != .disabled else {
                plog("⏩ Cache: skip full prefetch for '\(song.title)' (\(source.type.displayName) demand-stream policy)")
                return
            }
            if prefersCompleteFile, mode == .rangePrewarm, !rangePrewarmOnly {
                mode = .completeFile
            }

            guard !(await playbackSourceEndpointsAreUnavailable(for: source)) else { return }
            try Task.checkCancellation()
            let conn = connector(for: source)
            try await conn.connect()
            try Task.checkCancellation()

            switch mode {
            case .disabled:
                return
            case .rangePrewarm:
                setBackgroundAudioCachePhase(.openSeed, songID: song.id, runID: runID)
                await prewarmCloudSong(song: song, connector: conn)
            case .completeFile:
                // 只做稀疏种子的清扫 (启动预热) 不允许升级成整曲下载。
                guard !rangePrewarmOnly else { return }
                setBackgroundAudioCachePhase(
                    .completeFile(prefersCompleteFile ? .medley : .original),
                    songID: song.id,
                    runID: runID
                )
                _ = await performOfflineDownload(song)
            }
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                plog("↩️ Cache prefetch cancelled for '\(song.title)'")
            } else {
                plog("⚠️ Cache failed for '\(song.title)': \(error.localizedDescription)")
            }
        }
    }

    /// Queue prefetch for the song `rank` places after the current one.
    /// Every step waits for the current song's reads to go quiet first, and
    /// a seed moves one bounded request at a time.
    private func performUpcomingPlaybackCache(
        song: Song,
        rank: Int,
        rangeSeedOnly: Bool,
        prefersCompleteFile: Bool,
        runID: UUID
    ) async {
        do {
            try Task.checkCancellation()
            await awaitPathKeyedReconcileReservation(for: audioCacheRelativePath(for: song))
            try Task.checkCancellation()
            guard automaticAudioCachingEnabled,
                  await ensureAudioCacheScopeValidated(for: song.sourceID),
                  cachedPlaybackURL(for: song) == nil else { return }

            let sources = try await sourcesProvider()
            guard let source = sources.first(where: { $0.id == song.sourceID }) else {
                plog("⚠️ Cache: source not found for '\(song.title)'")
                return
            }
            if source.type == .local {
                guard isCloudBackedLocalSource(source) else { return }
                if rangeSeedOnly || (rank > 0 && !prefersCompleteFile) {
                    try await cacheCloudBackedLocalFile(
                        song: song,
                        source: source,
                        allowsICloudDownload: true,
                        downloadIfNeeded: false,
                        writesToPlaybackCache: false
                    )
                    return
                }
                await waitForPlaybackQuietBeforePrefetch()
                try Task.checkCancellation()
                setBackgroundAudioCachePhase(
                    .completeFile(prefersCompleteFile ? .medley : .original),
                    songID: song.id,
                    runID: runID
                )
                try await cacheCloudBackedLocalFile(
                    song: song,
                    source: source,
                    allowsICloudDownload: true,
                    downloadIfNeeded: true,
                    writesToPlaybackCache: true
                )
                return
            }

            let plan = transcodePlan(for: song, source: source)
            if case .transcode(let bitRateKbps, let format) = plan {
                // 转码的歌播放时也是整份下完再解码, 预取的就是那一份。
                guard !rangeSeedOnly,
                      UpcomingPlaybackPrefetchPolicy.allowsCompleteFile(rank: rank, kind: .transcoded) else { return }
                await waitForPlaybackQuietBeforePrefetch()
                try Task.checkCancellation()
                setBackgroundAudioCachePhase(.completeFile(.transcoded), songID: song.id, runID: runID)
                await prefetchAdaptiveTranscode(song: song, source: source, bitRateKbps: bitRateKbps, format: format)
                return
            }
            // 旧式服务端转码流(CUE 里的 WMA 等): 播放用的是转码产物, 预取原文件没用。
            guard !usesServerTranscodedStream(source: source, song: song, plan: plan) else { return }

            let transport = upcomingPlaybackTransport(for: song, source: source, plan: plan)
            let mode = RangeStreamingPrefetchPolicy.upcomingPrefetchMode(
                sourceType: source.type,
                transport: transport,
                hasKnownFileSize: song.fileSize > 0 || song.isStreamDescriptor,
                rank: rank,
                prefersCompleteFile: prefersCompleteFile,
                rangeSeedOnly: rangeSeedOnly
            )
            let seedKey = Self.speculativeRangeKey(sourceID: source.id, mode: mode)
            switch mode {
            case .disabled:
                return
            case .connectorSeed, .directSeed:
                guard !speculativeRangeUnsupportedKeys.contains(seedKey) else { return }
                guard !isPrewarmed(
                    song: song,
                    minimumHeadBytes: upcomingSeedHeadBytes(for: song, rank: rank)
                ) else { return }
            case .completeFile:
                break
            }

            guard !(await playbackSourceEndpointsAreUnavailable(for: source)) else { return }
            await waitForPlaybackQuietBeforePrefetch()
            try Task.checkCancellation()
            let conn = connector(for: source)
            try await conn.connect()
            try Task.checkCancellation()

            switch mode {
            case .disabled:
                return
            case .connectorSeed:
                let path = song.filePath
                await seedUpcomingSong(
                    song,
                    rank: rank,
                    runID: runID,
                    seedKey: seedKey
                ) { offset, length in
                    try await conn.fetchRange(
                        path: path,
                        offset: offset,
                        length: length,
                        priority: .background
                    )
                }
            case .directSeed:
                guard let url = await directPlaybackURLForUpcomingSeed(song: song, connector: conn) else {
                    return
                }
                let fetcher = HTTPRangeFetcher(url: url, totalLength: song.fileSize)
                await seedUpcomingSong(
                    song,
                    rank: rank,
                    runID: runID,
                    seedKey: seedKey
                ) { offset, length in
                    try await fetcher.fetch(offset: offset, length: length)
                }
            case .completeFile:
                setBackgroundAudioCachePhase(
                    .completeFile(prefersCompleteFile ? .medley : .original),
                    songID: song.id,
                    runID: runID
                )
                _ = await performOfflineDownload(song)
            }
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                plog("↩️ Cache prefetch cancelled for '\(song.title)'")
            } else {
                plog("⚠️ Cache failed for '\(song.title)': \(error.localizedDescription)")
            }
        }
    }

    /// Whether queue prefetch seeds `song` as the next song. Playback only
    /// opens a song ahead of time where it would also have been seeded.
    func queuePrefetchSeedsNextSong(_ song: Song) async -> Bool {
        guard automaticAudioCachingEnabled,
              let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == song.sourceID }),
              source.type != .local else { return false }
        let plan = transcodePlan(for: song, source: source)
        if case .transcode = plan { return false }
        guard !usesServerTranscodedStream(source: source, song: song, plan: plan) else { return false }
        let mode = RangeStreamingPrefetchPolicy.upcomingPrefetchMode(
            sourceType: source.type,
            transport: upcomingPlaybackTransport(for: song, source: source, plan: plan),
            hasKnownFileSize: song.fileSize > 0 || song.isStreamDescriptor,
            rank: 0,
            prefersCompleteFile: false,
            rangeSeedOnly: false
        )
        switch mode {
        case .connectorSeed, .directSeed:
            return !speculativeRangeUnsupportedKeys.contains(
                Self.speculativeRangeKey(sourceID: source.id, mode: mode)
            )
        case .completeFile, .disabled:
            return false
        }
    }

    /// Queue prefetch slots into the gaps of the current song's own reads.
    /// If playback never goes quiet (a link barely keeping up), prefetch
    /// still proceeds after the bound rather than starving forever.
    private func waitForPlaybackQuietBeforePrefetch() async {
        await CloudPlaybackSource.waitForPlaybackNetworkQuiet(maximumWait: .seconds(15))
    }

    /// Mirrors the route `resolveURL` will take for `song`, without resolving
    /// or downloading anything.
    private func upcomingPlaybackTransport(
        for song: Song,
        source: MusicSource,
        plan: SourceTranscodePlan
    ) -> RangeStreamingPrefetchPolicy.UpcomingPlaybackTransport {
        if (song.isDiscImageTrack || FileFormatRouter.requiresCompleteLocalFile(song.fileFormat)) || song.isStreamDescriptor {
            return .completeFile
        }
        if shouldUseRangeStreamingForPlayback(source: source, song: song, plan: plan) {
            return .connectorRange
        }
        guard song.fileSize > 0 else { return .completeFile }
        if shouldPreferAuthenticatedSubsonicWANStream(source: source, song: song, plan: plan)
            || permitsConfiguredDirectURL(for: source, song: song, plan: plan) {
            return .directHTTPRange
        }
        return .completeFile
    }

    /// The plain HTTP URL playback will open for `song` (Priority 3 in
    /// `resolveURL`), or nil when playback would not use one.
    private func directPlaybackURLForUpcomingSeed(
        song: Song,
        connector: any MusicSourceConnector
    ) async -> URL? {
        guard let url = try? await connector.streamingURL(for: song.filePath),
              url.scheme == "http" || url.scheme == "https",
              !Self.isTranscodedStreamURL(url),
              !Self.isAdaptiveTranscodedStreamURL(url) else { return nil }
        return url
    }

    private static func speculativeRangeKey(
        sourceID: String,
        mode: RangeStreamingPrefetchPolicy.UpcomingPrefetchMode
    ) -> String {
        mode == .directSeed ? "\(sourceID)#direct" : "\(sourceID)#connector"
    }

    private func upcomingSeedHeadBytes(for song: Song, rank: Int) -> Int64 {
        UpcomingPlaybackPrefetchPolicy.headByteCount(
            rank: rank,
            fileSize: song.fileSize,
            duration: song.duration,
            chunkSize: CloudPlaybackSource.chunkSize
        )
    }

    /// Seeds `song`'s sparse cache: first the head chunk and tail a decoder
    /// needs to open the file (published immediately), then, for the next
    /// song, the rest of a head worth about twenty seconds, one chunk per
    /// quiet gap in current playback. Every response is bounded, so a server
    /// or proxy that ignores `Range` costs one chunk, after which seeds for
    /// that source stop.
    private func seedUpcomingSong(
        _ song: Song,
        rank: Int,
        runID: UUID,
        seedKey: String,
        fetch: @escaping @Sendable (Int64, Int64) async throws -> Data
    ) async {
        guard automaticAudioCachingEnabled else { return }
        let fileSize = song.fileSize
        guard fileSize > 0 else { return }
        let chunk = CloudPlaybackSource.chunkSize
        let targetHead = upcomingSeedHeadBytes(for: song, rank: rank)
        guard targetHead > 0 else { return }
        let tailSize = min(Self.prewarmTailSize, max(0, fileSize - targetHead))
        let seedSize = targetHead + tailSize
        guard let lease = await AudioCacheManager.shared.acquirePathFamilyLease(
            path: audioCacheRelativePath(for: song),
            reserveBytes: 0
        ) else { return }
        defer {
            Task {
                await AudioCacheManager.shared.releasePathFamilyLease(lease)
            }
        }
        guard audioCacheReadsAreAllowed(for: song.sourceID),
              (try? await prepareOfflineTransferCapacity(
                  expectedSize: seedSize,
                  lease: lease
              )) != nil else { return }

        let boundedFetch: @Sendable (Int64, Int64) async throws -> Data = { offset, length in
            let data = try await SpeculativeRangeRead.withBoundedResponses(requestedLength: length) {
                try await fetch(offset, length)
            }
            guard Int64(data.count) <= max(length, fileSize) else {
                throw SpeculativeRangeReadError.rangeUnsupported
            }
            return data
        }

        do {
            var head: Data
            var tail: Data
            let openHead = min(chunk, targetHead)
            if let existing = await existingPrewarmSeed(for: song),
               Int64(existing.head.count) >= openHead {
                head = existing.head
                tail = tailSize > 0 && Int64(existing.tail.count) >= tailSize
                    ? Data(existing.tail.suffix(Int(tailSize)))
                    : Data()
                if tailSize > 0, tail.isEmpty {
                    tail = try await boundedFetch(fileSize - tailSize, tailSize)
                }
            } else {
                setBackgroundAudioCachePhase(.openSeed, songID: song.id, runID: runID)
                // 头尾同时取 —— 解码器打开 mp3 就要读结尾的 ID3v1。
                async let headData = boundedFetch(0, openHead)
                async let tailData: Data = tailSize > 0
                    ? boundedFetch(fileSize - tailSize, tailSize)
                    : Data()
                let fetched = try await (headData, tailData)
                head = fetched.0
                tail = fetched.1
                try Task.checkCancellation()
                guard !head.isEmpty else { return }
                notePlaybackTransferSucceeded(sourceID: song.sourceID)
                await seedPrewarmCache(song: song, head: head, tail: tail, fileSize: fileSize)
            }

            // Cover art and tags in front of the audio count against the head,
            // and an MP4 whose index follows the audio is opened from its end.
            // Grow both ends so the seed still opens the file and holds the
            // first seconds of audio.
            var layout = AudioPayloadLayout.locate(head: head, fileSize: fileSize)
            var headTarget = UpcomingPlaybackPrefetchPolicy.seedHeadByteCount(
                headByteCount: targetHead,
                layout: layout,
                fileSize: fileSize,
                chunkSize: chunk
            )
            let reservedSize = seedSize
            func reserveGrownSeed() async -> Bool {
                let tailTarget = UpcomingPlaybackPrefetchPolicy.seedTailByteCount(
                    defaultTail: Int64(tail.count),
                    headByteCount: headTarget,
                    layout: layout,
                    fileSize: fileSize
                )
                guard headTarget + tailTarget > reservedSize else { return true }
                return (try? await prepareOfflineTransferCapacity(
                    expectedSize: headTarget + tailTarget,
                    lease: lease
                )) != nil
            }
            if headTarget > targetHead {
                plog("⏩ Prewarm: '\(song.title)' has large tags or cover art before the audio; seed head grows to \(headTarget / 1024)KB")
            }
            guard await reserveGrownSeed() else { return }

            if Int64(head.count) < headTarget {
                setBackgroundAudioCachePhase(.extendingSeed, songID: song.id, runID: runID)
                var offset = Int64(head.count)
                while offset < headTarget {
                    await CloudPlaybackSource.waitForPlaybackNetworkQuiet(maximumWait: .seconds(6))
                    try Task.checkCancellation()
                    let data = try await boundedFetch(offset, min(chunk, headTarget - offset))
                    try Task.checkCancellation()
                    guard !data.isEmpty else { break }
                    head.append(data)
                    offset += Int64(data.count)
                    if case .beyond = layout.audioStart {
                        layout = AudioPayloadLayout.locate(head: head, fileSize: fileSize)
                        headTarget = max(headTarget, UpcomingPlaybackPrefetchPolicy.seedHeadByteCount(
                            headByteCount: targetHead,
                            layout: layout,
                            fileSize: fileSize,
                            chunkSize: chunk
                        ))
                        guard await reserveGrownSeed() else { break }
                    }
                }
            }
            let tailTarget = UpcomingPlaybackPrefetchPolicy.seedTailByteCount(
                defaultTail: Int64(tail.count),
                headByteCount: Int64(head.count),
                layout: layout,
                fileSize: fileSize
            )
            if tailTarget > Int64(tail.count) {
                await CloudPlaybackSource.waitForPlaybackNetworkQuiet(maximumWait: .seconds(6))
                try Task.checkCancellation()
                let missing = tailTarget - Int64(tail.count)
                let front = try await boundedFetch(fileSize - tailTarget, missing)
                try Task.checkCancellation()
                if Int64(front.count) == missing {
                    tail = front + tail
                }
            }
            guard Int64(head.count) > openHead || tail.count > Int(tailSize) else { return }
            await seedPrewarmCache(song: song, head: head, tail: tail, fileSize: fileSize)
        } catch {
            if Self.isRangeIgnoredFailure(error) {
                speculativeRangeUnsupportedKeys.insert(seedKey)
                plog("⏭ Prefetch: source \(song.sourceID.prefix(8)) ignored Range for '\(song.title)'; queue seeds for it stop until relaunch")
            } else if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                plog("↩️ Prewarm cancelled for '\(song.title)'")
            } else {
                plog("⚠️ Prewarm failed for '\(song.title)': \(error.localizedDescription)")
            }
        }
    }

    /// A server or proxy that ignores `Range`: it answered a bounded read with
    /// more than the window, or a connector said so outright.
    private static func isRangeIgnoredFailure(_ error: Error) -> Bool {
        if error is SpeculativeRangeReadError { return true }
        if (error as? URLError)?.code == .dataLengthExceedsMaximum { return true }
        let message: String
        if let sourceError = error as? SourceError,
           case .connectionFailed(let text) = sourceError {
            message = text
        } else if let decoderError = error as? AudioDecoderError,
                  case .decodingFailed(let text) = decoderError {
            message = text
        } else {
            return false
        }
        return message.contains("ignored") && message.contains("Range")
    }

    /// Bytes the prefetched seed already holds for `song`, for the probes
    /// playback runs before opening the stream (container profile, WAV
    /// payload). Negative offsets count from the end, like a suffix range.
    /// nil means the seed does not cover the window.
    func prewarmedBytes(for song: Song, offset: Int64, length: Int64) async -> Data? {
        let fileSize = song.fileSize
        guard length > 0, fileSize > 0, !song.isStreamDescriptor,
              audioCacheReadsAreAllowed(for: song.sourceID) else { return nil }
        let start = offset >= 0 ? offset : max(0, fileSize + offset)
        let end = min(fileSize, start + (offset >= 0 ? length : min(length, -offset)))
        guard end > start else { return nil }
        let partial = URL(fileURLWithPath: cacheURL(for: song).path + ".partial")
        let marker = URL(fileURLWithPath: partial.path + CloudPlaybackSource.prewarmMarkerSuffix)
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let parsed = CloudPlaybackSource.PrewarmMarker.read(from: marker) else { return nil }
            // Head and tail of a short file touch; treat them as one span.
            var coveredEnd: Int64?
            for range in parsed.swiftRanges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let current = coveredEnd, range.lowerBound <= current {
                    coveredEnd = max(current, range.upperBound)
                } else if range.lowerBound <= start {
                    coveredEnd = range.upperBound
                } else {
                    break
                }
            }
            guard let coveredEnd, coveredEnd >= end,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: partial.path),
                  let size = attributes[.size] as? Int64, size >= end,
                  let handle = try? FileHandle(forReadingFrom: partial) else { return nil }
            defer { try? handle.close() }
            guard (try? handle.seek(toOffset: UInt64(start))) != nil,
                  let bytes = try? handle.read(upToCount: Int(end - start)),
                  Int64(bytes.count) == end - start else { return nil }
            return bytes
        }.value
    }

    /// The seed already on disk for `song`, if any, so lengthening it only
    /// fetches what is missing. A live session's file is not a seed.
    private func existingPrewarmSeed(for song: Song) async -> (head: Data, tail: Data)? {
        guard audioCacheReadsAreAllowed(for: song.sourceID), song.fileSize > 0 else { return nil }
        let partial = URL(fileURLWithPath: cacheURL(for: song).path + ".partial")
        guard !CloudPlaybackSource.activeSessionPaths().contains(partial.path) else { return nil }
        let marker = URL(fileURLWithPath: partial.path + CloudPlaybackSource.prewarmMarkerSuffix)
        let fileSize = song.fileSize
        return await Task.detached(priority: .utility) {
            Self.readPrewarmSeed(partial: partial, marker: marker, fileSize: fileSize)
        }.value
    }

    nonisolated private static func readPrewarmSeed(
        partial: URL,
        marker: URL,
        fileSize: Int64
    ) -> (head: Data, tail: Data)? {
        guard let parsed = CloudPlaybackSource.PrewarmMarker.read(from: marker) else { return nil }
        let ranges = parsed.swiftRanges.sorted { $0.lowerBound < $1.lowerBound }
        guard let first = ranges.first,
              first.lowerBound == 0,
              first.upperBound > 0,
              let maxEnd = ranges.map(\.upperBound).max(),
              maxEnd <= fileSize,
              let attributes = try? FileManager.default.attributesOfItem(atPath: partial.path),
              let size = attributes[.size] as? Int64,
              size >= maxEnd,
              let handle = try? FileHandle(forReadingFrom: partial) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: Int(first.upperBound)),
              Int64(head.count) == first.upperBound else { return nil }
        var tail = Data()
        if ranges.count > 1, let last = ranges.last, last.upperBound == fileSize,
           last.lowerBound >= first.upperBound {
            do {
                try handle.seek(toOffset: UInt64(last.lowerBound))
                let bytes = try handle.read(upToCount: Int(last.upperBound - last.lowerBound)) ?? Data()
                if Int64(bytes.count) == last.upperBound - last.lowerBound { tail = bytes }
            } catch {
                tail = Data()
            }
        }
        return (head, tail)
    }

    func prepareOfflineTransferCapacity(
        expectedSize: Int64,
        lease: AudioCachePathLease,
        respectsConfiguredCacheLimit: Bool = true
    ) async throws -> Int64 {
        let maximum = try await offlineTransferMaximumBytes(
            expectedSize: expectedSize,
            lease: lease,
            respectsConfiguredCacheLimit: respectsConfiguredCacheLimit
        )
        if respectsConfiguredCacheLimit {
            guard await AudioCacheManager.shared.evictIfNeeded(reserveBytes: 0) else {
                throw OfflineTransferValidationError.insufficientCapacity(
                    required: maximum,
                    available: 0
                )
            }
        }
        return maximum
    }

    private func remoteFileSize(
        at path: String,
        connector: any MusicSourceConnector
    ) async throws -> Int64 {
        let parent = (path as NSString).deletingLastPathComponent
        let listingPath = parent.isEmpty ? "/" : parent
        let targetPath = Self.normalizedRemotePath(path)
        let targetName = (path as NSString).lastPathComponent
        let items = try await connector.listFiles(at: listingPath)
        guard let item = items.first(where: {
            !$0.isDirectory && Self.normalizedRemotePath($0.path) == targetPath
        }) ?? items.first(where: {
            !$0.isDirectory && $0.name == targetName
        }) else {
            throw SourceError.fileNotFound(path)
        }
        guard item.size > 0 else {
            throw AutomaticOfflineTransferDeferralError.unboundedAutomaticTransfer
        }
        return item.size
    }

    private func offlineTransferMaximumBytes(
        expectedSize: Int64,
        lease: AudioCachePathLease,
        respectsConfiguredCacheLimit: Bool
    ) async throws -> Int64 {
        let availableDiskBytes = Self.availableAudioCacheDiskBytes()
        let minimum = OfflineTransferSizePolicy.minimumAllowedBytes(
            expectedSize: expectedSize
        )
        let requiredCapacity = expectedSize > 0 ? expectedSize : max(1, minimum)
        let approval = await AudioCacheManager.shared.approveTransferReservation(
            lease,
            expectedSize: expectedSize,
            physicalAvailableBytes: availableDiskBytes,
            minimumRequiredBytes: requiredCapacity,
            respectsConfiguredCacheLimit: respectsConfiguredCacheLimit
        )
        let maximum: Int64
        switch approval {
        case .approved(let approved):
            maximum = approved
        case .invalidLease:
            throw AutomaticOfflineTransferDeferralError.artifactLeased
        case .insufficientCapacity(let available):
            throw OfflineTransferValidationError.insufficientCapacity(
                required: requiredCapacity,
                available: available
            )
        }
        guard maximum > 0, maximum >= requiredCapacity else {
            throw OfflineTransferValidationError.insufficientCapacity(
                required: requiredCapacity,
                available: maximum
            )
        }
        return maximum
    }

    private nonisolated static func availableAudioCacheDiskBytes() -> Int64 {
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        guard let attributes = try? FileManager.default.attributesOfFileSystem(
            forPath: base.path
        ), let value = attributes[.systemFreeSize] as? NSNumber else { return 0 }
        return value.int64Value
    }

    nonisolated static func validateCompleteCacheFile(
        at url: URL,
        expectedSize: Int64,
        maximumBytes: Int64? = nil
    ) throws {
        let actualSize = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64) ?? 0
        try OfflineTransferSizePolicy.validate(
            actualSize: actualSize,
            expectedSize: expectedSize,
            maximumBytes: maximumBytes
        )
    }

    nonisolated static func installCacheFile(
        from source: URL,
        to target: URL,
        move: Bool
    ) throws {
        try OfflineCacheAtomicReplacement.install(
            source: source,
            target: target,
            move: move
        )
    }

    /// Prewarm a cloud song so the next "play" is instant:
    /// - Resolve and cache the dlink (saves the 200-500ms multi-API round trip)
    /// - Pull the first 256KB into the `.partial` cache file
    ///
    /// `CloudPlaybackSource` recognises a `.partial` file at exactly the
    /// prewarm head size as a trustworthy seed and re-uses the bytes when
    /// the actual play session starts — so the very first SFB read hits
    /// disk, not the network. Idempotent on repeat calls.
    private func prewarmCloudSong(song: Song, connector: any MusicSourceConnector) async {
        guard automaticAudioCachingEnabled else { return }
        if isPrewarmed(song: song) { return }
        let fileSize = song.fileSize
        guard fileSize > 0 else { return }
        let seedSize = min(fileSize, Self.prewarmHeadSize + Self.prewarmTailSize)
        guard let lease = await AudioCacheManager.shared.acquirePathFamilyLease(
            path: audioCacheRelativePath(for: song),
            reserveBytes: 0
        ) else { return }
        guard audioCacheReadsAreAllowed(for: song.sourceID) else {
            await AudioCacheManager.shared.releasePathFamilyLease(lease)
            return
        }
        defer {
            Task {
                await AudioCacheManager.shared.releasePathFamilyLease(lease)
            }
        }
        guard (try? await prepareOfflineTransferCapacity(
            expectedSize: seedSize,
            lease: lease
        )) != nil else {
            return
        }
        do {
            // 并发拉 head + tail —— SFB.open() 必读 mp3 ID3v1 (tail 128B),
            // 不预热 tail 就会触发 1-2s 的 user-facing fetch 卡顿。
            // 短文件 (head + tail overlap) 时 tail 直接为空。
            let tailSize = min(Self.prewarmTailSize, max(0, fileSize - Self.prewarmHeadSize))
            async let headData = connector.fetchRange(
                path: song.filePath,
                offset: 0,
                length: Self.prewarmHeadSize,
                priority: .background
            )
            async let tailData: Data = tailSize > 0
                ? connector.fetchRange(
                    path: song.filePath,
                    offset: fileSize - tailSize,
                    length: tailSize,
                    priority: .background
                )
                : Data()
            let (head, tail) = try await (headData, tailData)
            try Task.checkCancellation()
            guard automaticAudioCachingEnabled else { return }
            await seedPrewarmCache(song: song, head: head, tail: tail, fileSize: fileSize)
        } catch {
            if Task.isCancelled {
                plog("↩️ Prewarm cancelled for '\(song.title)'")
            } else {
                plog("⚠️ Prewarm failed for '\(song.title)': \(error.localizedDescription)")
            }
        }
    }

    /// Same as `prewarmCloudSong` but accepts a Song directly and resolves
    /// the connector itself. Exposed so `ScanService` can run a serialized
    /// prewarm sweep over every cloud song in a fresh scan (avoiding the
    /// fire-and-forget `cacheInBackground` which spawns one Task per song
    /// and would stampede the connector).
    func prewarmCloudSongPublic(song: Song) async {
        guard automaticAudioCachingEnabled,
              await ensureAudioCacheScopeValidated(for: song.sourceID),
              let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == song.sourceID }),
              shouldUseRangeStreamingForPlayback(source: source, song: song) else { return }
        guard RangeStreamingPrefetchPolicy.allowsBackgroundPrewarm(for: source.type) else { return }
        let conn = connector(for: source)
        do { try await conn.connect() } catch { return }
        await prewarmCloudSong(song: song, connector: conn)
    }

    /// 主动结束 `song` 对应的 streaming session: 把 .partial 推向 final
    /// (如果缺口在自动补齐阈值内) 或者保持原状。AudioPlayerService 在
    /// 切歌 / stop / 播完时调, 让 .partial 不依赖 SFB 是否还会读字节就能
    /// 走完应有的 rename 路径。缓存关闭时还要 unregister temp session,
    /// 避免 registry 持有已结束的临时流。
    func finalizeStreamingSession(for song: Song) {
        guard playbackAudioCacheLeaseFinalizations[song.id] == nil else { return }

        var trailingFills: [Task<Void, Never>] = []
        let cache = cacheURL(for: song)
        if let fill = CloudPlaybackSource.finalizeSession(
            partialPath: cache.path + ".partial"
        ) {
            trailingFills.append(fill)
        }

        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
        for prefix in ["primuse-stream", "primuse-http"] {
            let partialPath = tempDir
                .appendingPathComponent("\(prefix)-\(song.id)")
                .path + ".partial"
            if let fill = CloudPlaybackSource.finalizeSession(partialPath: partialPath) {
                trailingFills.append(fill)
            }
        }

        guard let leaseRecord = playbackAudioCacheLeases[song.id] else { return }
        guard !trailingFills.isEmpty else {
            releaseAudioCacheLeaseForPlayback(
                songID: song.id,
                expectedGeneration: leaseRecord.generation
            )
            return
        }

        let finalizationID = UUID()
        let generation = leaseRecord.generation
        let finalizedTrailingFills = trailingFills
        let finalizationTask = Task { @MainActor [weak self] in
            await withTaskCancellationHandler {
                for fill in finalizedTrailingFills {
                    await fill.value
                }
            } onCancel: {
                finalizedTrailingFills.forEach { $0.cancel() }
            }
            guard let self,
                  let current = self.playbackAudioCacheLeaseFinalizations[song.id],
                  current.id == finalizationID,
                  current.generation == generation else { return }
            self.playbackAudioCacheLeaseFinalizations[song.id] = nil
            self.releaseAudioCacheLeaseForPlayback(
                songID: song.id,
                expectedGeneration: generation
            )
        }
        playbackAudioCacheLeaseFinalizations[song.id] = PlaybackAudioCacheLeaseFinalization(
            id: finalizationID,
            generation: generation,
            sourceID: song.sourceID,
            task: finalizationTask
        )
    }

    func cancelStreamingSessionForMaterialization(
        for song: Song,
        expectedStreamEpoch streamEpoch: UInt64
    ) async -> Bool {
        let canonical = cacheURL(for: song)
        let cachePartial = URL(fileURLWithPath: canonical.path + ".partial")
        guard await CloudPlaybackSource.retireSessionForMaterialization(
            sourceID: song.sourceID,
            streamEpoch: streamEpoch,
            partialPath: cachePartial.path
        ) else { return false }
        let tempDir = FileManager.default.temporaryDirectory
        for prefix in ["primuse-stream", "primuse-http"] {
            let partial = URL(fileURLWithPath: tempDir
                .appendingPathComponent("\(prefix)-\(song.id)")
                .path + ".partial")
            guard await CloudPlaybackSource.retireSessionForMaterialization(
                sourceID: song.sourceID,
                streamEpoch: streamEpoch,
                partialPath: partial.path
            ) else { return false }
        }
        await AudioCacheManager.shared.refreshPathFamily(
            path: audioCacheRelativePath(for: song)
        )
        return CloudPlaybackSource.isStreamEpochTicketCurrent(
            sourceID: song.sourceID,
            ticket: streamEpoch
        )
    }

    /// - Parameter expectedTransferBytes: 预期要传多少字节。默认用原文件大小。
    ///   服务端转码流的长度与原文件无关(实测冷转码既没有 Content-Length 也不
    ///   支持 Range), 调用方要按码率×时长自行估算后传进来, 否则配额会按一个
    ///   毫不相干的数字批下来。
    func prepareHTTPStreamingCache(
        for song: Song,
        prefersPersistentCache: Bool,
        expectedTransferBytes: Int64? = nil
    ) async -> (
        url: URL,
        relativePath: String?,
        persistOnComplete: Bool,
        maximumTransferBytes: Int64
    )? {
        let reserveBytes = expectedTransferBytes ?? song.fileSize
        if prefersPersistentCache,
           await ensureAudioCacheScopeValidated(for: song.sourceID),
           await retainAudioCacheLeaseForPlayback(
               song,
               reserveBytes: reserveBytes,
               mode: .persistentCache,
               requiresTransferReservation: true
           ),
           let maximum = playbackAudioCacheLeases[song.id]?.maximumTransferBytes {
            return (
                cacheURL(for: song),
                audioCacheRelativePath(for: song),
                true,
                maximum
            )
        }

        // The sparse decoder file lives on the same data volume as Caches.
        // Even a non-persistent playback therefore reserves its worst-case
        // physical growth before the first byte is written; this reservation
        // deliberately ignores the configured cache limit but still preserves
        // global disk headroom and all concurrent reservations.
        let physicalMode: PlaybackAudioCacheReservationMode =
            playbackAudioCacheLeases[song.id]?.mode == .canonicalPhysical
                || (!prefersPersistentCache
                    && playbackAudioCacheLeases[song.id]?.mode.usesCanonicalStorage == true)
            ? .canonicalPhysical
            : .temporaryPhysical
        guard await retainAudioCacheLeaseForPlayback(
            song,
            reserveBytes: reserveBytes,
            mode: physicalMode,
            requiresTransferReservation: true
        ), let maximum = playbackAudioCacheLeases[song.id]?.maximumTransferBytes else {
            return nil
        }
        return (
            physicalMode.usesCanonicalStorage
                ? cacheURL(for: song)
                : FileManager.default.temporaryDirectory
                    .appendingPathComponent("primuse-http-\(song.id)"),
            nil,
            false,
            maximum
        )
    }

    private func retainAudioCacheLeaseForPlayback(
        _ song: Song,
        reserveBytes: Int64 = 0,
        mode: PlaybackAudioCacheReservationMode = .readOnly,
        requiresTransferReservation: Bool = false
    ) async -> Bool {
        if var existingRecord = playbackAudioCacheLeases[song.id] {
            // One lease protects exactly one sparse-file storage location for
            // its lifetime. A persistent canonical writer may drop only its
            // configured-cache charge while retaining the same physical path.
            if existingRecord.mode != mode {
                // Turning automatic caching off mid-track converts the live
                // sparse writer into a temporary session. Preserve the same
                // physical reservation and lease so an immediate seek/recovery
                // cannot fail merely because persistence was disabled.
                guard existingRecord.mode == .persistentCache,
                      mode == .canonicalPhysical,
                      await AudioCacheManager.shared
                          .downgradeTransferReservationToPhysicalOnly(
                              existingRecord.lease
                          ),
                      var currentRecord = playbackAudioCacheLeases[song.id],
                      currentRecord.lease == existingRecord.lease,
                      currentRecord.mode == .persistentCache
                        || currentRecord.mode == .canonicalPhysical else {
                    return false
                }
                if currentRecord.mode == .persistentCache {
                    currentRecord.mode = .canonicalPhysical
                    playbackAudioCacheLeases[song.id] = currentRecord
                }
                existingRecord = currentRecord
            }
            if mode != .temporaryPhysical,
               !audioCacheReadsAreAllowed(for: song.sourceID) {
                return false
            }
            var approvedMaximum = existingRecord.maximumTransferBytes
            if reserveBytes > 0 || requiresTransferReservation {
                guard let maximum = try? await prepareOfflineTransferCapacity(
                   expectedSize: reserveBytes,
                   lease: existingRecord.lease,
                   respectsConfiguredCacheLimit: mode.respectsConfiguredCacheLimit
                ) else { return false }
                approvedMaximum = maximum
            }
            // Capacity checks above can yield. A finalizer or security-scope
            // change may have retired the snapshot while we were waiting.
            guard var currentRecord = playbackAudioCacheLeases[song.id],
                  currentRecord.lease == existingRecord.lease,
                  currentRecord.generation == existingRecord.generation,
                  currentRecord.mode == existingRecord.mode else {
                return false
            }
            var finalizationToAwait: PlaybackAudioCacheLeaseFinalization?
            if let finalization = playbackAudioCacheLeaseFinalizations[song.id],
               finalization.generation == currentRecord.generation {
                playbackAudioCacheLeaseFinalizations[song.id] = nil
                currentRecord.generation &+= 1
                finalizationToAwait = finalization
            }
            currentRecord.maximumTransferBytes = approvedMaximum
            playbackAudioCacheLeases[song.id] = currentRecord
            if let finalizationToAwait {
                finalizationToAwait.task.cancel()
                await finalizationToAwait.task.value
                guard let resumedRecord = playbackAudioCacheLeases[song.id],
                      resumedRecord.lease == currentRecord.lease,
                      resumedRecord.generation == currentRecord.generation,
                      resumedRecord.mode == currentRecord.mode else {
                    return false
                }
            }
            return true
        }
        let relativePath = audioCacheRelativePath(for: song)
        guard let lease = await AudioCacheManager.shared.acquirePathFamilyLease(
            path: relativePath,
            reserveBytes: 0
        ) else { return false }
        guard !mode.usesCanonicalStorage
                || audioCacheReadsAreAllowed(for: song.sourceID) else {
            await AudioCacheManager.shared.releasePathFamilyLease(lease)
            return false
        }
        var approvedMaximum: Int64?
        if reserveBytes > 0 || requiresTransferReservation {
            guard let maximum = try? await prepareOfflineTransferCapacity(
               expectedSize: reserveBytes,
               lease: lease,
               respectsConfiguredCacheLimit: mode.respectsConfiguredCacheLimit
            ) else {
                await AudioCacheManager.shared.releasePathFamilyLease(lease)
                return false
            }
            approvedMaximum = maximum
        }
        playbackAudioCacheLeases[song.id] = PlaybackAudioCacheLeaseRecord(
            lease: lease,
            sourceID: song.sourceID,
            relativePath: relativePath,
            generation: 1,
            mode: mode,
            maximumTransferBytes: approvedMaximum
        )
        activePlaybackAudioCachePaths[relativePath, default: 0] += 1
        return true
    }

    private func cachedURLWithPlaybackLease(for song: Song) async -> URL? {
        if var record = playbackAudioCacheLeases[song.id] {
            // 复用已有 lease 之前必须先消化掉挂起的 finalization (与
            // retainAudioCacheLeaseForPlayback 同一套动作): 它记的是「这一代」
            // lease, 不消化就直接复用的话, 它稍后回到主 actor 会把这次
            // 播放正在用的 lease 释放掉, 文件随即失去驱逐保护。
            var reusable = true
            if let finalization = playbackAudioCacheLeaseFinalizations[song.id],
               finalization.generation == record.generation {
                playbackAudioCacheLeaseFinalizations[song.id] = nil
                record.generation &+= 1
                playbackAudioCacheLeases[song.id] = record
                finalization.task.cancel()
                await finalization.task.value
                // 只有整条记录在等待期间被退场时才重新获取。若期间换成了
                // 另一份 lease, 这首歌仍然被保护着, 再拿一把只会多计一次
                // activePlaybackAudioCachePaths 并泄漏 lease。
                reusable = playbackAudioCacheLeases[song.id] != nil
            }
            // lease 已经退场, 落到下面重新获取。
            if reusable {
                return cachedPlaybackURL(for: song)
            }
        }
        let relativePath = audioCacheRelativePath(for: song)
        guard let lease = AudioCacheManager.shared.acquirePlaybackReadLease(path: relativePath) else {
            return nil
        }
        guard audioCacheReadsAreAllowed(for: song.sourceID) else {
            AudioCacheManager.shared.releasePlaybackReadLease(lease)
            return nil
        }
        guard let cached = cachedPlaybackURL(for: song) else {
            AudioCacheManager.shared.releasePlaybackReadLease(lease)
            await removeBlockedArtifactIfPossible(path: relativePath)
            return nil
        }
        playbackAudioCacheLeases[song.id] = PlaybackAudioCacheLeaseRecord(
            lease: lease,
            sourceID: song.sourceID,
            relativePath: relativePath,
            generation: 1,
            mode: .readOnly,
            maximumTransferBytes: nil
        )
        activePlaybackAudioCachePaths[relativePath, default: 0] += 1
        return cached
    }

    private func releaseAudioCacheLeaseForPlayback(
        songID: String,
        expectedGeneration: UInt64? = nil
    ) {
        guard let record = playbackAudioCacheLeases[songID],
              expectedGeneration == nil || record.generation == expectedGeneration else {
            return
        }
        playbackAudioCacheLeases[songID] = nil
        let releasedPath = record.relativePath
        let remaining = max(0, (activePlaybackAudioCachePaths[releasedPath] ?? 1) - 1)
        activePlaybackAudioCachePaths[releasedPath] = remaining == 0 ? nil : remaining
        let releasedReadLease = AudioCacheManager.shared.releasePlaybackReadLease(record.lease)
        Task { @MainActor [weak self] in
            if !releasedReadLease { await AudioCacheManager.shared.releasePathFamilyLease(record.lease) }
            await self?.removeBlockedArtifactIfPossible(path: releasedPath)
            if let originalByteCount = self?.supersededOfflineOriginalByteCounts[releasedPath] {
                await self?.removeSupersededOfflineOriginal(
                    path: releasedPath,
                    originalByteCount: originalByteCount
                )
            }
        }
    }

    private func releasePlaybackAudioCacheLeases(sourceID: String) {
        let songIDs = playbackAudioCacheLeases.compactMap { songID, record in
            record.sourceID == sourceID ? songID : nil
        }
        for songID in songIDs {
            if let finalization = playbackAudioCacheLeaseFinalizations.removeValue(
                forKey: songID
            ) {
                finalization.task.cancel()
            }
            releaseAudioCacheLeaseForPlayback(songID: songID)
        }
    }

    private func removeBlockedArtifactIfPossible(path: String) async {
        guard blockedUntrustedAudioCachePaths.contains(path),
              !(await AudioCacheManager.shared.isPathFamilyLeased(path: path)) else { return }
        let target = FileManager.default
            .primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(Self.audioCacheDirName)
            .appendingPathComponent(path)
        for url in AutomaticOfflineUntrustedCleanupPolicy.canonicalURLs(for: target) {
            try? FileManager.default.removeItem(at: url)
        }
        await AudioCacheManager.shared.refreshPathFamily(path: path)
    }

    /// True if `song` lives on a source that supports HTTP Range streaming
    /// (i.e. would go through `CloudPlaybackSource` at play time). Used by
    /// metadata backfill to decide whether to seed the prewarm cache —
    /// local/file sources never hit `CloudPlaybackSource`, so writing a
    /// `.partial` for them would waste disk for nothing.
    func songSupportsRangeStreaming(_ song: Song) async -> Bool {
        guard let sources = try? await sourcesProvider() else { return false }
        return sources.first(where: { $0.id == song.sourceID })?.supportsRangeStreaming ?? false
    }

    /// Already-prewarmed marker check. Marker JSON 存在 + partial 文件
    /// 大小覆盖所有 listed ranges + head range 长度 >= 当前 prewarmHeadSize
    /// 才算 prewarm。head 长度检查让 prewarm head 调大后旧 partial 自然
    /// 重新 prewarm (不会被旧 256KB head 短路)。
    func isPrewarmed(song: Song) -> Bool {
        isPrewarmed(song: song, minimumHeadBytes: Self.prewarmHeadSize)
    }

    /// Whether a trusted seed covering at least `minimumHeadBytes` of the
    /// head (or the whole of a smaller file) is already on disk.
    func isPrewarmed(song: Song, minimumHeadBytes: Int64) -> Bool {
        guard audioCacheReadsAreAllowed(for: song.sourceID) else { return false }
        let requiredHead = song.fileSize > 0
            ? min(minimumHeadBytes, song.fileSize)
            : minimumHeadBytes
        let cache = cacheURL(for: song)
        let partial = URL(fileURLWithPath: cache.path + ".partial")
        let marker = URL(fileURLWithPath: partial.path + CloudPlaybackSource.prewarmMarkerSuffix)
        guard let m = CloudPlaybackSource.PrewarmMarker.read(from: marker),
              FileManager.default.fileExists(atPath: partial.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: partial.path),
              let size = attrs[.size] as? Int64,
              let maxEnd = m.swiftRanges.map(\.upperBound).max(),
              size >= maxEnd,
              let firstRange = m.swiftRanges.first,
              firstRange.lowerBound == 0,
              (firstRange.upperBound - firstRange.lowerBound) >= requiredHead
        else { return false }
        return true
    }

    /// 兼容旧调用方 (MetadataBackfillService 拿到 head bytes 时只 seed head)。
    /// 新代码应使用 `seedPrewarmCache(song:head:tail:fileSize:)`。
    func seedPrewarmCache(song: Song, head: Data) {
        guard let work = prewarmSeedWork(song: song, head: head, tail: Data(), fileSize: 0) else { return }
        do {
            try Self.writePrewarmSeed(work)
            try Self.publishPrewarmSeed(work)
            plog("⏩ Prewarm: '\(song.title)' head=\(head.count / 1024)KB tail=0KB cached")
        } catch {
            Self.discardPrewarmSeed(work)
            plog("⚠️ Prewarm seed failed for '\(song.title)': \(error.localizedDescription)")
        }
    }

    /// Write `head` (+ optional `tail`) to the song's sparse `.partial` cache
    /// and place the prewarm marker JSON. Used by `prewarmCloudSong` and
    /// MetadataBackfillService (head-only, via the compatibility overload).
    /// fileSize=0 means "tail unknown, only seed head".
    ///
    /// 归属判定与所有字典读取留在主 actor 上, 只有 ~1.25MB 的落盘放到
    /// 后台执行器。写完再复核一次: 写的这几毫秒里如果有播放会话认领了
    /// 这个路径, 刚写的种子必须撤掉, 不能压在活跃会话的文件上。
    func seedPrewarmCache(song: Song, head: Data, tail: Data, fileSize: Int64) async {
        guard let work = prewarmSeedWork(song: song, head: head, tail: tail, fileSize: fileSize) else { return }
        do {
            try await Task.detached(priority: .utility) { [work] in
                try Self.writePrewarmSeed(work)
            }.value
        } catch {
            plog("⚠️ Prewarm seed failed for '\(song.title)': \(error.localizedDescription)")
            return
        }

        let relativePath = audioCacheRelativePath(for: song)
        guard AudioCachePrewarmSeedPolicy.keepsSeedAfterWrite(
            isActiveSessionPath: CloudPlaybackSource.activeSessionPaths().contains(work.partial.path),
            activePlaybackUses: activePlaybackAudioCachePaths[relativePath] ?? 0,
            hasPlaybackLease: playbackAudioCacheLeases[song.id] != nil
        ) else {
            Self.discardPrewarmSeed(work)
            plog("⏭ Prewarm seed skipped for '\(song.title)': cache path is owned by an active playback session")
            return
        }
        // 复核与改名之间没有 await: 会话不可能在这两步之间认领这个路径。
        // 改名只是一次 rename, 1.25MB 的写盘已经在上面的后台任务里做完了。
        do {
            try Self.publishPrewarmSeed(work)
        } catch {
            Self.discardPrewarmSeed(work)
            plog("⚠️ Prewarm seed failed for '\(song.title)': \(error.localizedDescription)")
            return
        }
        plog("⏩ Prewarm: '\(song.title)' head=\(head.count / 1024)KB tail=\(tail.count / 1024)KB cached")
    }

    private struct PrewarmSeedWork: Sendable {
        let partial: URL
        let marker: URL
        let head: Data
        let tail: Data
        let fileSize: Int64

        /// 种子先写到暂存路径, 确认没有会话认领目标路径之后才改名发布。
        /// 这样写盘的那一段时间里活跃会话的 `.partial` 完全不受影响。
        var stagedPartial: URL { URL(fileURLWithPath: partial.path + Self.stageSuffix) }
        var stagedMarker: URL { URL(fileURLWithPath: marker.path + Self.stageSuffix) }

        static let stageSuffix = ".seedstage"
    }

    /// 主 actor 上的准入判定: 缓存是否开启、作用域是否可读、是否已经预热,
    /// 以及这个路径当前是不是被播放会话持有。
    private func prewarmSeedWork(
        song: Song,
        head: Data,
        tail: Data,
        fileSize: Int64
    ) -> PrewarmSeedWork? {
        guard automaticAudioCachingEnabled,
              audioCacheReadsAreAllowed(for: song.sourceID),
              !head.isEmpty else { return nil }
        let cache = cacheURL(for: song)
        let partial = URL(fileURLWithPath: cache.path + ".partial")
        let marker = URL(fileURLWithPath: partial.path + CloudPlaybackSource.prewarmMarkerSuffix)

        // Already seeded with at least as long a head? Skip. A longer head
        // (the next song's) replaces a shorter seed.
        if isPrewarmed(song: song, minimumHeadBytes: max(Self.prewarmHeadSize, Int64(head.count))) {
            return nil
        }
        // A streaming session records the ranges it wrote in memory and reads
        // them back from this very path; replacing the file underneath it
        // would serve zeros and could promote a corrupt canonical cache.
        let relativePath = audioCacheRelativePath(for: song)
        guard AudioCachePrewarmSeedPolicy.canReplaceSparseFile(
            isActiveSessionPath: CloudPlaybackSource.activeSessionPaths().contains(partial.path),
            activePlaybackUses: activePlaybackAudioCachePaths[relativePath] ?? 0,
            hasPlaybackLease: playbackAudioCacheLeases[song.id] != nil
        ) else {
            plog("⏭ Prewarm seed skipped for '\(song.title)': cache path is owned by an active playback session")
            return nil
        }
        return PrewarmSeedWork(
            partial: partial,
            marker: marker,
            head: head,
            tail: tail,
            fileSize: fileSize
        )
    }

    nonisolated private static func writePrewarmSeed(_ work: PrewarmSeedWork) throws {
        try? FileManager.default.createDirectory(
            at: work.partial.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: work.stagedPartial)
        try? FileManager.default.removeItem(at: work.stagedMarker)

        // 写 sparse partial: head 在 offset 0, tail 在 fileSize-tail.count
        // (中间 byte hole, file system 自动 sparse, 不占实际空间)
        FileManager.default.createFile(atPath: work.stagedPartial.path, contents: nil)
        let handle = try FileHandle(forWritingTo: work.stagedPartial)
        try handle.write(contentsOf: work.head)
        let ranges = AudioCachePrewarmSeedPolicy.seedRanges(
            headCount: Int64(work.head.count),
            tailCount: Int64(work.tail.count),
            fileSize: work.fileSize
        )
        if let tailRange = ranges.dropFirst().first, let tailOffset = tailRange.first {
            try handle.seek(toOffset: UInt64(tailOffset))  // 不覆盖 head
            try handle.write(contentsOf: work.tail)
        }
        try handle.close()
        // marker JSON 必须最后写 —— 如果中间崩溃, 没 marker 就不信任 partial。
        let m = CloudPlaybackSource.PrewarmMarker(
            v: CloudPlaybackSource.PrewarmMarker.currentVersion,
            ranges: ranges
        )
        try m.write(to: work.stagedMarker)
    }

    /// 发布暂存的种子。只有在主 actor 上复核过没有播放会话持有目标路径之后
    /// 才会调用, 并且整段没有挂起点 —— 两次改名之间不会有新会话插进来。
    /// marker 最后发布: 中途失败留下的 partial 没有 marker, 本来就不被信任。
    nonisolated private static func publishPrewarmSeed(_ work: PrewarmSeedWork) throws {
        try? FileManager.default.removeItem(at: work.marker)
        try? FileManager.default.removeItem(at: work.partial)
        try FileManager.default.moveItem(at: work.stagedPartial, to: work.partial)
        try FileManager.default.moveItem(at: work.stagedMarker, to: work.marker)
    }

    /// 只清理暂存文件。活跃会话自己的 `.partial` 与 marker 绝不能在这里删掉。
    nonisolated private static func discardPrewarmSeed(_ work: PrewarmSeedWork) {
        try? FileManager.default.removeItem(at: work.stagedMarker)
        try? FileManager.default.removeItem(at: work.stagedPartial)
    }

    /// Build a streaming `SFBInputSource` for `song`. Used by
    /// AudioPlayerService when `resolveURL` returns a `primuse-stream://`
    /// URL. The returned source reads via HTTP Range and writes fetched
    /// chunks to the same cache file used by `localURL` — once enough
    /// ranges accumulate (or the user replays after a full listen) the
    /// next play hits Priority 1 above and bypasses streaming entirely.
    /// When `cacheEnabled` is false (the user disabled Audio Cache), the
    /// streaming partial is routed to `NSTemporaryDirectory` and is never
    /// promoted to the canonical cache path — the file is still needed
    /// during the session for SFB to read from, then it is deleted when the
    /// playback session ends.
    func makeStreamingInputSource(
        for song: Song,
        cacheEnabled: Bool = true,
        expectedStreamEpoch streamEpoch: UInt64,
        readAheadSuspended: Bool = false
    ) async throws -> InputSource? {
        // Opening ahead of playback is pointless once playback has the song.
        if readAheadSuspended, hasLiveStreamingSession(for: song) { return nil }
        let scopeValidated = await ensureAudioCacheScopeValidated(for: song.sourceID)
        guard CloudPlaybackSource.isStreamEpochTicketCurrent(
            sourceID: song.sourceID,
            ticket: streamEpoch
        ) else { return nil }
        var persistentCacheAllowed = cacheEnabled && scopeValidated
        let sources = try await sourcesProvider()
        guard let source = sources.first(where: {
            $0.id == song.sourceID && $0.isEnabled && !$0.isDeleted
        }) else {
            throw SourceError.fileNotFound("Source not found for song: \(song.title)")
        }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        guard !song.isStreamDescriptor, !song.isDiscImageTrack else { return nil }
        let conn = connector(for: source)
        try await conn.connect()
        guard song.fileSize > 0,
              await sourceScopeIsCurrent(
                sourceID: source.id,
                expectedScope: expectedScope
              ),
              CloudPlaybackSource.isStreamEpochTicketCurrent(
                sourceID: song.sourceID,
                ticket: streamEpoch
              ) else { return nil }
        // Reserve both physical and configured-cache capacity before writing
        // a persistent sparse file. A temporary sparse file still needs a
        // physical-only reservation because it shares the same data volume.
        let cacheRelativePath: String?
        var physicalMode: PlaybackAudioCacheReservationMode = .temporaryPhysical
        if persistentCacheAllowed {
            let retained = await retainAudioCacheLeaseForPlayback(
                song,
                reserveBytes: song.fileSize,
                mode: .persistentCache
            )
            if !retained {
                persistentCacheAllowed = false
            }
        }
        if !persistentCacheAllowed {
            physicalMode = playbackAudioCacheLeases[song.id]?.mode == .canonicalPhysical
                || (playbackAudioCacheLeases[song.id]?.mode.usesCanonicalStorage == true
                    && !cacheEnabled)
                ? .canonicalPhysical
                : .temporaryPhysical
            guard await retainAudioCacheLeaseForPlayback(
                song,
                reserveBytes: song.fileSize,
                mode: physicalMode
            ) else {
                throw OfflineTransferValidationError.insufficientCapacity(
                    required: song.fileSize,
                    available: 0
                )
            }
        }
        let cache: URL
        if persistentCacheAllowed {
            cacheRelativePath = audioCacheRelativePath(for: song)
            cache = cacheURL(for: song)
        } else if physicalMode.usesCanonicalStorage {
            // Keep a cache-off rebuild on the original sparse path. The
            // writer-token replacement below then retires the old canonical
            // writer before the new one starts, so one physical reservation
            // never covers both canonical and NSTemporaryDirectory copies.
            cacheRelativePath = nil
            cache = cacheURL(for: song)
        } else {
            cacheRelativePath = nil
            cache = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("primuse-stream-\(song.id)")
        }

        let prefetchAhead = RangeStreamingPrefetchPolicy.aheadCount(
            for: source.type,
            defaultValue: CloudPlaybackSource.prefetchAhead
        )
        let allowsTrailingFill = RangeStreamingPrefetchPolicy
            .allowsAutomaticTrailingFill(for: source.type)
        if prefetchAhead < CloudPlaybackSource.prefetchAhead {
            plog("☁️ \(source.type.rawValue) streaming: background chunk prefetch limited to \(prefetchAhead) for '\(song.title)'")
        }

        guard await sourceScopeIsCurrent(
            sourceID: source.id,
            expectedScope: expectedScope
        ), CloudPlaybackSource.isStreamEpochTicketCurrent(
            sourceID: song.sourceID,
            ticket: streamEpoch
        ) else {
            releaseAudioCacheLeaseForPlayback(songID: song.id)
            return nil
        }

        // OneDrive answers every range request after a long first-byte wait
        // and a fresh ramp-up (device QA 2026-09-30: 1 MB took 2.4–15 s while
        // one sustained download of the same file ran at 0.6–2 MB/s). Play it
        // through one continuous transfer from the playhead instead.
        var sequentialFetch: CloudPlaybackSource.SequentialFetch?
        if let oneDrive = conn as? OneDriveSource {
            let path = song.filePath
            let userAgent = Self.directDownloadUserAgent
            sequentialFetch = { offset in
                let url = try await oneDrive.publicDownloadURL(path: path)
                do {
                    return try await ProgressiveHTTPByteStream.open(url: url, offset: offset, userAgent: userAgent)
                } catch let error as ProgressiveHTTPByteStream.HTTPStatusError
                    where [401, 403, 410].contains(error.statusCode) {
                    // The pre-authenticated link expired; fetch a fresh one once.
                    await oneDrive.invalidateCachedDownloadURL(path: path)
                    let fresh = try await oneDrive.publicDownloadURL(path: path, forceRefresh: true)
                    return try await ProgressiveHTTPByteStream.open(url: fresh, offset: offset, userAgent: userAgent)
                }
            }
        }

        let inputSource = CloudPlaybackSource.makeInputSource(
            song: song,
            totalLength: song.fileSize,
            connector: conn,
            cacheURL: cache,
            streamEpoch: streamEpoch,
            persistOnComplete: persistentCacheAllowed,
            cacheRelativePath: cacheRelativePath,
            prefetchAhead: prefetchAhead,
            allowsTrailingFill: allowsTrailingFill,
            sequentialFetch: sequentialFetch,
            readAheadSuspended: readAheadSuspended
        )
        // A session opened ahead of playback is refused when playback has
        // meanwhile opened the song itself; the lease is that session's now.
        if inputSource == nil, !(readAheadSuspended && hasLiveStreamingSession(for: song)) {
            releaseAudioCacheLeaseForPlayback(songID: song.id)
        }
        return inputSource
    }

    /// Whether a playback session (rather than one waiting to be played)
    /// may be reading or writing `song`'s sparse file.
    func hasLiveStreamingSession(for song: Song) -> Bool {
        let active = CloudPlaybackSource.activeSessionPaths()
        return streamingSessionPartialPaths(for: song).contains {
            active.contains($0) && !CloudPlaybackSource.isStandbySession(partialPath: $0)
        }
    }

    /// Every sparse path a playback session for `song` can be writing: the
    /// canonical cache and the temporary files used with caching off.
    private func streamingSessionPartialPaths(for song: Song) -> [String] {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
        return [audioCacheTargetURL(for: song).path + ".partial"]
            + ["primuse-stream", "primuse-http"].map {
                tempDir.appendingPathComponent("\($0)-\(song.id)").path + ".partial"
            }
    }

    /// The prepared next song is now the one playing.
    func resumeStandbyStreamingSession(for song: Song) {
        for path in streamingSessionPartialPaths(for: song) {
            CloudPlaybackSource.resumeReadAhead(partialPath: path)
        }
    }

    /// The prepared next song was not played. Its fetched bytes go back to
    /// being a seed and its playback lease is returned.
    func releaseStandbyStreamingSession(for song: Song) {
        for path in streamingSessionPartialPaths(for: song) {
            CloudPlaybackSource.releaseStandbySession(partialPath: path)
        }
        // A session that playback opened for the song meanwhile shares this
        // lease; it stays with that session. A waiting session already closed
        // by a source reconnect has nothing to release but the lease.
        guard !hasLiveStreamingSession(for: song),
              playbackAudioCacheLeaseFinalizations[song.id] == nil else { return }
        releaseAudioCacheLeaseForPlayback(songID: song.id)
    }

    /// 音乐源原生相似歌曲推荐（如 Navidrome / Subsonic `getSimilarSongs2`、Jellyfin / Emby `InstantMix`）。
    /// 源处于主动离线或已知不可达时直接返回空，不发任何网络请求。
    func fetchServerSimilarSongs(
        for seed: Song,
        in library: MusicLibrary,
        limit: Int = 48
    ) async -> [Song] {
        guard limit > 0, !isSourceOfflineOrUnreachable(seed.sourceID) else { return [] }
        guard let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == seed.sourceID && !$0.isDeleted && $0.isEnabled }),
              let similarConnector = connector(for: source) as? any ServerSimilarSongsConnector else {
            return []
        }
        guard let remoteIDs = try? await similarConnector.fetchSimilarSongIDs(for: seed.filePath, limit: limit),
              !remoteIDs.isEmpty, !Task.isCancelled else {
            return []
        }
        let excluded = library.dislikedSongIDs
        // 在曲库目录里按库内顺序看这个源的可见歌曲,只留服务端给的那几首(找齐就停),不取整源的歌。
        // 目录还读不了(首次迁移)时没有相似歌曲可给。
        guard let reader = PlaybackCatalogAccess.reader(for: library) else { return [] }
        let wanted = Set(remoteIDs)
        let seedID = seed.id
        let byServerID: [String: Song]
        do {
            byServerID = try await reader.read { catalog in
                var found: [String: Song] = [:]
                try catalog.forEachSong(.source(seed.sourceID, includesDisabled: false)) { _, song in
                    guard song.isPlayable, song.id != seedID, !excluded.contains(song.id),
                          let key = similarConnector.serverSongID(for: song.filePath),
                          wanted.contains(key), found[key] == nil else { return true }
                    found[key] = song
                    return found.count < wanted.count
                }
                return found
            }
        } catch {
            plog("📻 Similar songs catalog read failed: \(error)")
            return []
        }
        var seenSongIDs: Set<String> = [seed.id]
        var matched: [Song] = []
        matched.reserveCapacity(min(remoteIDs.count, limit))
        for remoteID in remoteIDs {
            if let song = byServerID[remoteID], seenSongIDs.insert(song.id).inserted {
                matched.append(song)
                if matched.count >= limit { break }
            }
        }
        return matched
    }

    func isSourceKnownUnavailableForPlayback(_ sourceID: String) -> Bool {
        if isSourceManuallyOffline(sourceID) { return true }
        return playbackSourceStanding(sourceID).skipsUncachedSongs
    }

    func playbackSourceStanding(
        _ sourceID: String
    ) -> PlaybackSourceAvailabilityPolicy.Standing {
        playbackSourceAvailability.standing(
            sourceID: sourceID,
            networkGeneration: NetworkMonitor.shared.pathGeneration,
            sourceGeneration: connectorScopeValidationGenerationBySourceID[sourceID] ?? 0,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    func playbackSourceIsUnavailable(for song: Song, retryKnownUnavailable: Bool = false) async -> Bool {
        // Cold-start cache trust is established asynchronously. Do not probe a
        // disconnected NAS while a valid offline copy is waiting for that check.
        _ = await ensureAudioCacheScopeValidated(for: song.sourceID)
        guard cachedPlaybackURL(for: song) == nil else { return false }
        if isSourceManuallyOffline(song.sourceID) { return true }
        return await playbackSourceEndpointsAreUnavailable(
            sourceID: song.sourceID,
            refresh: retryKnownUnavailable && isSourceKnownUnavailableForPlayback(song.sourceID)
        )
    }

    func playbackSourceEndpointsAreUnavailable(
        sourceID: String,
        refresh: Bool = false,
        probe: @escaping SourceNetworkFailurePolicy.EndpointProbe = SourceConnectionPreflight.availabilityCheck
    ) async -> Bool {
        if isSourceManuallyOffline(sourceID) { return true }
        guard !Task.isCancelled,
              let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == sourceID && !$0.isDeleted }) else {
            return false
        }
        return await playbackSourceEndpointsAreUnavailable(for: source, refresh: refresh, probe: probe)
    }

    private func playbackSourceEndpointsAreUnavailable(
        for source: MusicSource,
        refresh: Bool = false,
        probe: @escaping SourceNetworkFailurePolicy.EndpointProbe = SourceConnectionPreflight.availabilityCheck
    ) async -> Bool {
        if isSourceManuallyOffline(source) { return true }
        let networkGeneration = NetworkMonitor.shared.pathGeneration
        let sourceGeneration = connectorScopeValidationGenerationBySourceID[source.id] ?? 0
        if !refresh, let cached = playbackSourceAvailability.cachedUnavailability(
            sourceID: source.id,
            networkGeneration: networkGeneration,
            sourceGeneration: sourceGeneration,
            now: ProcessInfo.processInfo.systemUptime
        ) { return cached }

        // An outage makes every uncached song of this source ineligible at
        // once, and right after launch "is it cached" has no answer until the
        // source's cache trust is established. Settle that before an outage
        // can be recorded, so a downloaded song is never stepped over.
        _ = await ensureAudioCacheScopeValidated(for: source.id)

        let preferredKind = activeConnectionRoutes[source.id]
            ?? (NetworkMonitor.shared.prefersLocalConnections ? .localAddress : .publicAddress)
        let candidates = source.connectionCandidates.sorted { lhs, rhs in
            lhs.kind == preferredKind && rhs.kind != preferredKind
        }
        // A private address whose handshake keeps failing on this path does
        // not count as reachable just because something answers its port.
        let localRouteBackedOff = await SourceConnectionRuntime.shared
            .isLocalRouteBackedOff(for: source.id)
        let unavailable = await SourceNetworkFailurePolicy.allEndpointsAreUnreachable(
            SourceNetworkFailurePolicy.availabilityEndpoints(
                candidates,
                localRouteBackedOff: localRouteBackedOff
            ),
            probe: probe
        )
        guard !Task.isCancelled,
              NetworkMonitor.shared.pathGeneration == networkGeneration,
              (connectorScopeValidationGenerationBySourceID[source.id] ?? 0) == sourceGeneration else {
            return false
        }
        playbackSourceAvailability.record(
            isUnreachable: unavailable,
            sourceID: source.id,
            networkGeneration: networkGeneration,
            sourceGeneration: sourceGeneration,
            now: ProcessInfo.processInfo.systemUptime
        )
        if unavailable {
            plog("Playback source unavailable source=\(source.id.prefix(8)) type=\(source.type.rawValue) networkGeneration=\(networkGeneration) endpointProbe=all-unreachable")
        }
        publishPlaybackSourceAvailability()
        schedulePlaybackAvailabilityRecheck()
        return unavailable
    }

    // MARK: Playback source availability monitoring

    /// A source just delivered audio bytes on the current path, which proves
    /// it can be reached: the next song from it starts without a probe.
    func notePlaybackTransferSucceeded(sourceID: String) {
        playbackSourceAvailability.recordTransfer(
            sourceID: sourceID,
            networkGeneration: NetworkMonitor.shared.pathGeneration,
            sourceGeneration: connectorScopeValidationGenerationBySourceID[sourceID] ?? 0,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    /// Learns which sources this network can reach before playback runs into
    /// them, and keeps asking about the ones that cannot be reached. Opt-in so
    /// a manager built for a test never opens connections on its own.
    func startMonitoringPlaybackSourceAvailability() {
        guard !isMonitoringPlaybackSourceAvailability else { return }
        isMonitoringPlaybackSourceAvailability = true
        CloudPlaybackSource.setTransferObserver { sourceID in
            Task { @MainActor [weak self] in
                self?.notePlaybackTransferSucceeded(sourceID: sourceID)
            }
        }
        observePlaybackNetworkPath()
        // Before the first path arrives there is nothing to key a verdict to;
        // that first callback starts the pass instead.
        if NetworkMonitor.shared.hasDeterminedPath {
            schedulePlaybackAvailabilityPathPass()
        }
    }

    /// Asks about sources that have no verdict on this path yet. The queue
    /// calls this with the sources it is about to need.
    func discoverPlaybackSourceAvailability(for sourceIDs: Set<String>) {
        guard isMonitoringPlaybackSourceAvailability else { return }
        let pending = sourceIDs.filter {
            !isSourceManuallyOffline($0)
                && !playbackAvailabilityProbesInFlight.contains($0)
                && !playbackAvailabilityDiscoveryRequests.contains($0)
                && playbackSourceStanding($0).wantsProbe
        }
        guard !pending.isEmpty else { return }
        // Queue edits call this in bursts; remember what is already asked for.
        playbackAvailabilityDiscoveryRequests.formUnion(pending)
        Task { @MainActor [weak self] in
            await self?.runPlaybackAvailabilityPass(sourceIDs: pending)
            self?.playbackAvailabilityDiscoveryRequests.subtract(pending)
        }
    }

    /// The listener just ran into this outage. Ask now instead of waiting for
    /// the schedule, so songs that came back light up again promptly.
    func recheckPlaybackSourceNow(_ sourceID: String) {
        guard isMonitoringPlaybackSourceAvailability,
              !isSourceManuallyOffline(sourceID),
              !playbackAvailabilityProbesInFlight.contains(sourceID) else { return }
        Task { @MainActor [weak self] in
            _ = await self?.playbackSourceEndpointsAreUnavailable(sourceID: sourceID, refresh: true)
        }
    }

    /// "Cannot connect to source" does not say which of several sources, or
    /// that the network is the reason. Name it.
    func playbackSourceUnreachableMessage(sourceID: String, skippedSongs: Bool) async -> String {
        let name = (try? await sourcesProvider())?
            .first { $0.id == sourceID && !$0.isDeleted }?
            .name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isSourceManuallyOffline(sourceID) {
            guard !name.isEmpty else { return String(localized: "offline_mode_song_alert_message") }
            let format = skippedSongs
                ? String(localized: "playback_error_source_offline_skipped_format")
                : String(localized: "playback_error_source_offline_format")
            return String(format: format, name)
        }
        guard !name.isEmpty else { return String(localized: "playback_error_connection") }
        let format = skippedSongs
            ? String(localized: "playback_error_source_unreachable_skipped_format")
            : String(localized: "playback_error_source_unreachable_format")
        return String(format: format, name)
    }

    private func observePlaybackNetworkPath() {
        withObservationTracking {
            _ = NetworkMonitor.shared.pathGeneration
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isMonitoringPlaybackSourceAvailability else { return }
                self.schedulePlaybackAvailabilityPathPass()
                self.observePlaybackNetworkPath()
            }
        }
    }

    /// Path callbacks arrive in bursts and can precede a usable route. A probe
    /// sent into that gap reports an outage that does not exist, so wait for
    /// the burst to end and then ask every source once.
    private func schedulePlaybackAvailabilityPathPass() {
        playbackAvailabilityPathTask?.cancel()
        playbackAvailabilityPathTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.runPlaybackAvailabilityPass(sourceIDs: nil)
        }
    }

    private func runPlaybackAvailabilityPass(sourceIDs requested: Set<String>?) async {
        guard let sources = try? await sourcesProvider(), !Task.isCancelled else {
            postponeUnansweredPlaybackRechecks(requested)
            return
        }
        var targets: [MusicSource] = []
        var liveSourceIDs = Set<String>()
        for source in sources where !source.isDeleted {
            guard requested?.contains(source.id) ?? true else { continue }
            liveSourceIDs.insert(source.id)
            guard !isSourceManuallyOffline(source),
                  !playbackAvailabilityProbesInFlight.contains(source.id),
                  playbackSourceStanding(source.id).wantsProbe else { continue }
            targets.append(source)
        }
        // Apple Music, a cast target or a removed source has no address to
        // probe. There is no evidence of an outage, and saying so stops the
        // queue from asking again on every track.
        let networkGeneration = NetworkMonitor.shared.pathGeneration
        for sourceID in (requested ?? []).subtracting(liveSourceIDs) {
            playbackSourceAvailability.record(
                isUnreachable: false,
                sourceID: sourceID,
                networkGeneration: networkGeneration,
                sourceGeneration: connectorScopeValidationGenerationBySourceID[sourceID] ?? 0,
                now: ProcessInfo.processInfo.systemUptime
            )
        }

        // Publish once per pass. Publishing per probe would show every song of
        // a slow source as playable until its own answer arrived.
        if !targets.isEmpty {
            plog("Playback source availability pass probing=\(targets.count) networkGeneration=\(networkGeneration)")
        }
        playbackAvailabilityPassCount += 1
        playbackAvailabilityProbesInFlight.formUnion(targets.map(\.id))
        await withTaskGroup(of: Void.self) { group in
            for source in targets {
                group.addTask {
                    _ = await self.playbackSourceEndpointsAreUnavailable(for: source)
                }
            }
        }
        playbackAvailabilityProbesInFlight.subtract(targets.map(\.id))
        playbackAvailabilityPassCount -= 1
        // A superseded pass leaves publishing to the pass that replaced it.
        guard !Task.isCancelled else { return }
        postponeUnansweredPlaybackRechecks(Set(targets.map(\.id)))
        publishPlaybackSourceAvailability()
        schedulePlaybackAvailabilityRecheck()
    }

    private func postponeUnansweredPlaybackRechecks(_ sourceIDs: Set<String>?) {
        let now = ProcessInfo.processInfo.systemUptime
        let awaiting = playbackSourceAvailability.sourceIDsAwaitingRecheck(
            networkGeneration: NetworkMonitor.shared.pathGeneration,
            sourceGeneration: { [self] in connectorScopeValidationGenerationBySourceID[$0] ?? 0 },
            now: now
        )
        for sourceID in awaiting where sourceIDs?.contains(sourceID) ?? true {
            playbackSourceAvailability.postponeRecheck(sourceID: sourceID, now: now)
        }
    }

    private func publishPlaybackSourceAvailability() {
        guard playbackAvailabilityPassCount == 0 else { return }
        let unreachable = playbackSourceAvailability.unreachableSourceIDs(
            networkGeneration: NetworkMonitor.shared.pathGeneration,
            sourceGeneration: { [self] in connectorScopeValidationGenerationBySourceID[$0] ?? 0 }
        )
        guard unreachable != unreachablePlaybackSourceIDs else { return }
        unreachablePlaybackSourceIDs = unreachable
        plog("Playback source availability changed unreachable=\(unreachable.count)")
        onPlaybackSourceAvailabilityChange?()
    }

    /// A source edit runs inside a store notification, and views that read the
    /// projection may be evaluating. Publish and ask again on the next turn,
    /// when the edit's new generation is in place.
    private func playbackSourceConfigurationChanged(_ sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.publishPlaybackSourceAvailability()
            self.discoverPlaybackSourceAvailability(for: sourceIDs)
        }
    }

    /// One loop serves every outage: sleep until the earliest recheck is due,
    /// ask, repeat, and end once nothing on this path is unreachable. A
    /// suspended app stops it and resuming continues it, so a device that
    /// comes back to the foreground asks again without its own trigger.
    private func schedulePlaybackAvailabilityRecheck() {
        guard isMonitoringPlaybackSourceAvailability,
              playbackAvailabilityRecheckTask == nil,
              nextPlaybackAvailabilityRecheckDelay() != nil else { return }
        playbackAvailabilityRecheckTask = Task { @MainActor [weak self] in
            while !Task.isCancelled,
                  let delay = self?.nextPlaybackAvailabilityRecheckDelay() {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let due = self?.playbackSourceIDsDueForRecheck() else { break }
                guard !due.isEmpty else { continue }
                await self?.runPlaybackAvailabilityPass(sourceIDs: due)
            }
            self?.playbackAvailabilityRecheckTask = nil
        }
    }

    private func nextPlaybackAvailabilityRecheckDelay() -> Double? {
        playbackSourceAvailability.nextRecheckTime(
            networkGeneration: NetworkMonitor.shared.pathGeneration,
            sourceGeneration: { [self] in connectorScopeValidationGenerationBySourceID[$0] ?? 0 }
        ).map { max(1, $0 - ProcessInfo.processInfo.systemUptime) }
    }

    private func playbackSourceIDsDueForRecheck() -> Set<String> {
        playbackSourceAvailability.sourceIDsAwaitingRecheck(
            networkGeneration: NetworkMonitor.shared.pathGeneration,
            sourceGeneration: { [self] in connectorScopeValidationGenerationBySourceID[$0] ?? 0 },
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    func metadataSourceEndpointsAreUnavailable(sourceID: String) async -> Bool {
        guard !Task.isCancelled,
              let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == sourceID && !$0.isDeleted }) else {
            return false
        }
        // A failed request may use a CDN or an older active route. Test all
        // configured routes before parking the entire source, without changing
        // the route selected by the connector.
        let localRouteBackedOff = await SourceConnectionRuntime.shared
            .isLocalRouteBackedOff(for: source.id)
        return await SourceNetworkFailurePolicy.allEndpointsAreUnreachable(
            SourceNetworkFailurePolicy.availabilityEndpoints(
                source.connectionCandidates,
                localRouteBackedOff: localRouteBackedOff
            ),
            probe: SourceConnectionPreflight.availabilityCheck
        )
    }

    /// Metadata reads use the same runtime STRM resolution as playback. This
    /// prevents the backfill worker from parsing the wrapper text as audio and
    /// keeps signed URLs out of the persisted Song model.
    func fetchMetadataRange(
        for song: Song,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent = .bulkBounded
    ) async throws -> Data {
        try await metadataRangeReader(for: song).fetch(offset: offset, length: length, intent: intent)
    }

    /// 一首歌读标签要连着读好几段。连接器和 STRM 指向在开头解析一次, 之后每一段
    /// 直接交给连接器, 读的过程不用再回主线程。
    struct MetadataRangeReader: Sendable {
        fileprivate enum Target: Sendable {
            case connector(any MusicSourceConnector, path: String)
            case openList(any OpenListSTRMResolvingConnector, path: String)
            case remote(URL)
        }

        fileprivate let target: Target

        func fetch(offset: Int64, length: Int64, intent: MetadataRangeReadIntent) async throws -> Data {
            switch target {
            case .connector(let connector, let path):
                return try await connector.fetchMetadataRange(
                    path: path,
                    offset: offset,
                    length: length,
                    intent: intent
                )
            case .openList(let connector, let path):
                return try await connector.fetchOpenListSTRMMetadataRange(
                    for: path,
                    offset: offset,
                    length: length,
                    intent: intent
                )
            case .remote(let url):
                return try await SourceManager.fetchRemoteMetadataRange(
                    url: url,
                    offset: offset,
                    length: length,
                    intent: intent
                )
            }
        }
    }

    func metadataRangeReader(for song: Song) async throws -> MetadataRangeReader {
        let connector = try await auxiliaryConnector(for: song)
        guard song.isStreamDescriptor else {
            return MetadataRangeReader(target: .connector(connector, path: song.filePath))
        }
        switch try await resolveSTRMTarget(for: song, connector: connector) {
        case .sourcePath(let path):
            return MetadataRangeReader(target: .connector(connector, path: path))
        case .openListSourcePath(let path, _):
            guard let webDAV = connector as? any OpenListSTRMResolvingConnector else {
                throw SourceError.connectionFailed("OpenList STRM transport unavailable")
            }
            return MetadataRangeReader(target: .openList(webDAV, path: path))
        case .remote(let url):
            return MetadataRangeReader(target: .remote(url))
        }
    }

    nonisolated static func fetchRemoteMetadataRange(
        url: URL,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent,
        sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) async throws -> Data {
        guard let range = SafeByteRange.httpHeader(offset: offset, length: length) else {
            return Data()
        }
        var request = URLRequest(url: url)
        request.setValue(range, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 30

        let config = sessionConfiguration
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        let session = TrustedHTTPTransport.makeMediaSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let requestedBodyBytes = Int(clamping: max(length, 0))
        let maximumRangedBodyBytes = requestedBodyBytes > Int.max - 64 * 1024
            ? Int.max
            : requestedBodyBytes + 64 * 1024
        let wholeResponsePrefixLimit = WholeResourceMetadataRangePolicy
            .wholeResponsePrefixLimit(
                requestedOffset: offset,
                requestedLength: length
            )
        let (temporaryURL, response) = try await TrustedHTTPTransport.mediaDownload(
            for: request,
            session: session,
            maximumRangedBodyBytes: maximumRangedBodyBytes,
            wholeResponsePrefixLimit: wholeResponsePrefixLimit
        )
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid STRM metadata response")
        }
        switch http.statusCode {
        case 206:
            let data = try boundedRemoteMetadataSlice(
                temporaryURL,
                offset: 0,
                length: length
            )
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) != nil else {
                throw MetadataRangeReadError.invalidRangeResponse
            }
            return data
        case 200:
            // 离开头太远的读取和尾部读取一样: 前缀限额是 0, 响应体没读, 直接拒绝。
            switch WholeResourceMetadataRangePolicy.responseDisposition(
                requestedOffset: offset,
                requestedLength: length,
                intent: intent
            ) {
            case .consumeBoundedPrefix:
                return try boundedRemoteMetadataSlice(
                    temporaryURL,
                    offset: offset,
                    length: length
                )
            case .rejectSuffixWithoutConsuming:
                throw MetadataRangeReadError.suffixRangeUnsupported
            case .useCompleteFileFallback:
                var wholeRequest = request
                wholeRequest.setValue(nil, forHTTPHeaderField: "Range")
                let (completeURL, completeResponse) = try await TrustedHTTPTransport.mediaDownload(
                    for: wholeRequest,
                    session: session
                )
                defer { try? FileManager.default.removeItem(at: completeURL) }
                guard let completeHTTP = completeResponse as? HTTPURLResponse,
                      completeHTTP.statusCode == 200 else {
                    throw SourceError.connectionFailed("STRM complete metadata fallback failed")
                }
                return try boundedRemoteMetadataSlice(
                    completeURL,
                    offset: offset,
                    length: length
                )
            }
        default:
            throw SourceError.connectionFailed("STRM metadata range failed: HTTP \(http.statusCode)")
        }
    }

    private nonisolated static func boundedRemoteMetadataSlice(
        _ fileURL: URL,
        offset: Int64,
        length: Int64
    ) throws -> Data {
        guard length > 0 else { return Data() }
        guard offset != Int64.min else { return Data() }
        guard length <= 64 * 1024 * 1024 else {
            throw SourceError.connectionFailed("STRM metadata suffix window is too large")
        }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let total = Int64(clamping: try handle.seekToEnd())
        let start = offset >= 0 ? offset : max(0, total + offset)
        guard start < total else {
            throw SourceError.connectionFailed("STRM metadata response was empty")
        }
        try handle.seek(toOffset: UInt64(start))
        let readLength = Int(clamping: min(length, total - start))
        guard let data = try handle.read(upToCount: readLength), !data.isEmpty else {
            throw SourceError.connectionFailed("STRM metadata response was empty")
        }
        return data
    }

    /// 对支持预授权直链的云盘(目前 OneDrive),返回可整文件下载的 HTTPS 直链。
    /// 大文件用它走「整文件渐进下载」绕开逐 chunk Range —— OneDrive 服务端对大文件
    /// 的分段 Range 会挂死,但整文件直接下载很快。
    func resolveDirectDownloadURL(for song: Song) async -> URL? {
        let sources = (try? await sourcesProvider()) ?? []
        guard let source = sources.first(where: {
            $0.id == song.sourceID && $0.isEnabled && !$0.isDeleted
        }) else { return nil }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        let streamEpoch = CloudPlaybackSource.streamEpochTicket(sourceID: source.id)
        guard (try? await ensureCurrentPlaybackResolutionScope(
            sourceID: source.id,
            expectedScope: expectedScope,
            streamEpoch: streamEpoch
        )) != nil else { return nil }
        let conn = connector(for: source)
        if let oneDrive = conn as? OneDriveSource {
            guard (try? await oneDrive.connect()) != nil,
                  (try? await ensureCurrentPlaybackResolutionScope(
                      sourceID: source.id,
                      expectedScope: expectedScope,
                      streamEpoch: streamEpoch
                  )) != nil,
                  let url = try? await oneDrive.publicDownloadURL(
                      path: song.filePath
                  ),
                  (try? await ensureCurrentPlaybackResolutionScope(
                      sourceID: source.id,
                      expectedScope: expectedScope,
                      streamEpoch: streamEpoch
                  )) != nil else { return nil }
            return url
        }
        return nil
    }

    /// 这首歌这次会不会以「服务端转码流」的形式交付。
    ///
    /// 两种来源：格式本地解不了(存量 WMA 路径)，或者本次网络策略选了转码。
    /// 取流路由的每一处都必须问同一个问题 —— 否则会出现「上层按原文件大小
    /// 做 Range，下层却拿到一条长度未知的转码流」。
    private func usesServerTranscodedStream(
        source: MusicSource,
        song: Song,
        plan: SourceTranscodePlan? = nil
    ) -> Bool {
        if source.type.isSubsonicFamily, SubsonicSource.requiresServerTranscode(song.fileFormat) {
            return true
        }
        return (plan ?? transcodePlan(for: song, source: source)).isTranscode
    }

    private func shouldUseRangeStreamingForPlayback(
        source: MusicSource,
        song: Song,
        plan: SourceTranscodePlan? = nil
    ) -> Bool {
        guard source.supportsRangeStreaming, song.fileSize > 0 else { return false }
        // FFmpeg fallback formats need a seekable complete file. Routing them
        // through the generic SFB range InputSource would fail to open or, for
        // a DTS-CD WAV, risk treating the compressed bitstream as PCM noise.
        // Fall through to a direct HTTP URL (full-download decoder) or the
        // connector's localURL download instead.
        if (song.isDiscImageTrack || FileFormatRouter.requiresCompleteLocalFile(song.fileFormat)) { return false }
        // 计划只解一次往下传 —— 每算一遍都是一次 PlaybackSettings 的 JSON 解码。
        let resolvedPlan = plan ?? transcodePlan(for: song, source: source)
        // 服务端转码源: 需要服务端转码的格式(WMA), 以及本次按网络策略选择了
        // 转码的曲目, 都走长度未知的渐进流, 不能按原文件 fileSize 做 Range,
        // 否则会读越界。
        if usesServerTranscodedStream(source: source, song: song, plan: resolvedPlan) {
            return false
        }
        return !shouldPreferPlainStreamingForPlayback(source: source, song: song, plan: resolvedPlan)
    }

    private func shouldPreferPlainStreamingForPlayback(
        source: MusicSource,
        song: Song,
        plan: SourceTranscodePlan? = nil
    ) -> Bool {
        if source.type.isSubsonicFamily {
            return shouldPreferAuthenticatedSubsonicWANStream(source: source, song: song, plan: plan)
        }

        // With more than one enabled endpoint, connector-backed Range reads
        // keep route failover available after playback has started. A plain
        // URL would permanently bind the player to whichever route produced
        // it, so it is used only for single-route configurations (or the
        // transcoded/unknown-size cases filtered by the caller).
        if source.connectionConfiguration != nil,
           source.connectionCandidates.count > 1 {
            return false
        }
        if source.type.isMediaServer {
            return !requiresConnectorBackedHTTPTransport(for: source)
        }
        guard Self.nasAPIPlainStreamingTypes.contains(source.type),
              song.fileFormat == .mp3 else { return false }

        // A user-approved public cleartext host must stay inside its connector:
        // a direct URL would escape to the player's URLSession and be rejected
        // by ATS. Connector-backed Range reads use TrustedHTTPTransport instead.
        if Self.publicHTTPConnectorStreamingTypes.contains(source.type),
           let host = source.host,
           let url = NetworkURLBuilder.baseURL(
               host: host,
               scheme: source.useSsl ? "https" : "http",
               port: source.port
           ),
           TrustedHTTPTransport.requiresPlainSocket(for: url) {
            return false
        }

        // On cellular / Low Data Mode, prefer a plain HTTP URL over the
        // connector fetchRange path. The player still uses Range reads when
        // fileSize is known, but it avoids connector/API work per chunk.
        if NetworkMonitor.shared.isExpensive || NetworkMonitor.shared.isConstrained {
            return true
        }

        // NAS API sources on a public hostname are usually WAN / reverse-proxy
        // paths. Keep connector-backed Range streaming for LAN IPs and .local
        // hosts where latency is low; use direct HTTP Range for WAN hosts.
        guard let host = source.host, !host.isEmpty else { return false }
        return !Self.isProbablyLocalHost(host)
    }

    /// Navidrome's authenticated `stream` URL is self-contained. On a public
    /// route the generic HTTP playback source is the safer owner: it can
    /// follow a read-only media redirect without forwarding Subsonic query
    /// credentials and can validate a proxy's whole-resource response when
    /// the proxy ignores `Range`. The connector path remains authoritative on
    /// LAN routes, for alternate TLS identities, and for formats that need a
    /// complete local file.
    private func shouldPreferAuthenticatedSubsonicWANStream(
        source: MusicSource,
        song: Song,
        plan: SourceTranscodePlan? = nil
    ) -> Bool {
        guard source.type.isSubsonicFamily else { return false }

        let usesServerTranscodedStream = usesServerTranscodedStream(
            source: source,
            song: song,
            plan: plan
        )
        guard !(song.isDiscImageTrack || FileFormatRouter.requiresCompleteLocalFile(song.fileFormat))
                || usesServerTranscodedStream else {
            return false
        }

        let projectedSource: MusicSource
        if source.connectionConfiguration != nil,
           source.connectionCandidates.count > 1 {
            guard let activeKind = activeConnectionRoutes[source.id],
                  activeKind == .publicAddress || activeKind.isAlternative,
                  let activeCandidate = source.connectionCandidates.first(where: {
                      $0.kind == activeKind
                  }) else {
                return false
            }
            projectedSource = source.applyingConnectionCandidate(activeCandidate)
        } else {
            projectedSource = source
        }

        guard projectedSource.alternateTLSValidationHostname == nil,
              let host = projectedSource.host,
              !host.isEmpty else {
            return false
        }
        return !Self.isProbablyLocalHost(host)
    }

    private func permitsConfiguredDirectURL(
        for source: MusicSource,
        song: Song,
        plan: SourceTranscodePlan? = nil
    ) -> Bool {
        let usesServerTranscodedStream = usesServerTranscodedStream(
            source: source,
            song: song,
            plan: plan
        )
        return ConfiguredSourceDirectURLPolicy.permitsDirectURL(
            requiresCompleteLocalFile: (song.isDiscImageTrack || FileFormatRouter.requiresCompleteLocalFile(song.fileFormat)),
            usesServerTranscodedStream: usesServerTranscodedStream,
            hasMultipleConnectionRoutes: source.connectionConfiguration != nil
                && source.connectionCandidates.count > 1,
            usesAlternateTLSIdentity: source.alternateTLSValidationHostname != nil
        )
    }

    /// 多线路的 Subsonic 系源按当前线路决定能不能直接取服务端转码流，规则见
    /// `ConfiguredSourceDirectURLPolicy.permitsRoutedTranscodedStream`。不放行时照旧整首经连接器取。
    private func permitsRoutedTranscodedStream(
        for source: MusicSource,
        song: Song,
        plan: SourceTranscodePlan,
        connector: any MusicSourceConnector
    ) -> Bool {
        guard source.type.isSubsonicFamily,
              connector is any NetworkAdaptiveTranscodingConnector,
              source.connectionConfiguration != nil,
              source.connectionCandidates.count > 1 else { return false }
        let activeRouteUsesAlternateTLSIdentity: Bool? = activeConnectionRoutes[source.id]
            .flatMap { kind in source.connectionCandidates.first { $0.kind == kind } }
            .map { source.applyingConnectionCandidate($0).alternateTLSValidationHostname != nil }
        return ConfiguredSourceDirectURLPolicy.permitsRoutedTranscodedStream(
            usesServerTranscodedStream: usesServerTranscodedStream(source: source, song: song, plan: plan),
            activeRouteUsesAlternateTLSIdentity: activeRouteUsesAlternateTLSIdentity
        )
    }

    private func requiresConnectorBackedHTTPTransport(for source: MusicSource) -> Bool {
        if source.connectionConfiguration != nil,
           source.connectionCandidates.count > 1 {
            return true
        }
        if source.alternateTLSValidationHostname != nil {
            return true
        }
        guard let host = source.host,
              let url = NetworkURLBuilder.baseURL(
                  host: host,
                  scheme: source.useSsl ? "https" : "http",
                  port: source.port
              ) else {
            return false
        }
        if TrustedHTTPTransport.requiresPlainSocket(for: url) {
            return true
        }
        guard source.useSsl, let endpoint = NetworkEndpointIdentity(url: url) else {
            return false
        }
        return SSLTrustStore.isTrustedSync(domain: endpoint.key)
    }

    /// 内网判定只有一份, 在 `InsecureHTTPHostPolicy` 里。这里原先另写过一遍,
    /// IPv6 一侧只认 `::1` 和 `fe80:` 前缀, 漏掉了家用路由 / NAS 最常见的
    /// ULA(`fc00::/7`), 用这类地址添加的 NAS 会被当成外网主机取流。
    private nonisolated static func isProbablyLocalHost(_ rawHost: String) -> Bool {
        InsecureHTTPHostPolicy.isLocalNetworkHost(rawHost)
    }

    /// Get the shared connector for a song's source (for playback and file writing).
    func connectorForSong(_ song: Song) async throws -> any MusicSourceConnector {
        let sources = try await sourcesProvider()
        guard let source = sources.first(where: { $0.id == song.sourceID }) else {
            throw SourceError.fileNotFound("Source not found for song: \(song.title)")
        }
        let conn = connector(for: source)
        try await conn.connect()
        return conn
    }

    func remoteDisplayName(for song: Song) async throws -> String? {
        let conn = try await connectorForSong(song)
        guard let provider = conn as? RemoteFileDisplayNameProviding else { return nil }
        let name = try await provider.displayName(for: song.filePath)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }

    /// Lyrics / cover / scrape 复用 playback connector(cached pool)。SMB 例外:
    /// sidecar 读取会显式走 `.background`, 由 fetchRange 懒连第二条
    /// libsmb2 会话;这里不先调前台 connect(), 否则仅为检查连接也会
    /// 排在正在播放的 foreground gate 后面。其他来源仍复用已登录
    /// connector, 避免重复 SSL/login。
    func auxiliaryConnector(for song: Song) async throws -> any MusicSourceConnector {
        let sources = try await sourcesProvider()
        guard let source = sources.first(where: { $0.id == song.sourceID }) else {
            throw SourceError.fileNotFound("Source not found for song: \(song.title)")
        }
        let conn = connector(for: source)  // cache: true, 复用
        if !(conn is SMBSource) {
            try await conn.connect()  // idempotent on isLoggedIn
        }
        return conn
    }

    /// Sidecar 写回不复用播放/缓存 connector。OneDrive 等云盘 connector
    /// 内部会缓存直链和维护 actor 状态, 上传 sidecar 时复用同一个实例容易把
    /// 正在播放/离线缓存的 range 请求拖慢或卡住。
    func sidecarWriteConnector(for song: Song) async throws -> any MusicSourceConnector {
        let sources = try await sourcesProvider()
        guard let source = sources.first(where: { $0.id == song.sourceID }) else {
            throw SourceError.fileNotFound("Source not found for song: \(song.title)")
        }
        let scopeFingerprint = Self.audioCacheScopeSignature(for: source)
        if let existing = sidecarConnectors[source.id] {
            if SourceConnectorScopePolicy.canReuse(
                cachedFingerprint: sidecarConnectorScopeFingerprints[source.id],
                requestedFingerprint: scopeFingerprint,
                requiredFingerprint: requiredConnectorScopeFingerprints[source.id],
                validationPending: connectorScopeValidationPendingSourceIDs.contains(source.id)
            ) {
                if !(existing is SMBSource) {
                    try await existing.connect()
                }
                return existing
            }
            sidecarConnectors[source.id] = nil
            sidecarConnectorScopeFingerprints[source.id] = nil
            sidecarConnectorConstructionSignatures[source.id] = nil
            retireSidecarConnector(existing)
        }
        let conn = connector(for: source, cache: false)
        guard !(conn is NoAvailableConnectionSourceConnector) else {
            throw SourceError.connectionFailed(String(localized: "offline_download_failed"))
        }
        // Retain before the first await. If connect/write fails, the AMSMB2
        // object must not immediately deinitialize its possibly-invalid C
        // context while the failure is unwinding.
        sidecarConnectors[source.id] = conn
        sidecarConnectorScopeFingerprints[source.id] = scopeFingerprint
        sidecarConnectorConstructionSignatures[source.id] =
            Self.connectorConstructionSignature(for: source)
        if !(conn is SMBSource) {
            try await conn.connect()
        }
        return conn
    }

    func invalidateDownloadCacheAfterSidecarWrite(for song: Song) async {
        guard let conn = try? await connectorForSong(song),
              let oneDrive = conn as? OneDriveSource else {
            return
        }
        await oneDrive.invalidateCachedDownloadURL(path: song.filePath)
    }

    /// The sidecar connector already dropped its own caches for the paths it
    /// wrote, but the cached read connector (playback, lyrics loading, the
    /// lyrics editor) still holds links resolved before the write. Baidu keeps
    /// those links for 30 minutes and they keep serving the replaced file, so
    /// the next lyrics read fails its size check or returns the old text.
    func invalidateReadCachesAfterSidecarWrite(
        for song: Song,
        paths: [String]
    ) async {
        guard !paths.isEmpty,
              let adapter = connectors[song.sourceID] as? any EmbeddedMetadataWritebackAdapter else {
            return
        }
        for path in Set(paths) {
            await adapter.invalidateMetadataWritebackCache(for: path)
        }
    }

    /// 把一次播放回报给"服务端曲库源"(Subsonic/Navidrome、Jellyfin/Emby/Plex 等)。
    /// submission=false → nowPlaying, true → 计入播放次数/历史, `playedAt` 是听满的那一刻。
    /// 非服务端源(NAS/云盘/本地)直接 no-op。不抛错: 没送到的「已播放」留进
    /// `PendingServerPlaybackReportStore` 以后补报, 「正在播放」不补。
    /// 回报一次播放。音乐看「向服务器回传音乐播放记录」开关；有声内容一律回传，Jellyfin / Emby / Plex
    /// 上的有声内容等这个文件放完才报（见 `ServerPlaybackReportPolicy.reports`）。
    func reportServerScrobble(
        for song: Song,
        moment: ServerPlaybackReportMoment,
        isSpokenWord: Bool,
        playedAt: Date = Date()
    ) async {
        guard let source = await source(withID: song.sourceID),
              ServerPlaybackReportPolicy.reports(
                moment,
                sourceType: source.type,
                isSpokenWord: isSpokenWord,
                musicReportingEnabled: ScrobbleSettingsStore.shared.reportPlaybackToServer
              ) else { return }
        let submission = moment != .started
        let outcome = await sendServerPlaybackReport(
            sourceID: song.sourceID,
            songPath: song.filePath,
            submission: submission,
            playedAt: playedAt
        )
        let pending = PendingServerPlaybackReportStore.shared
        switch outcome {
        case .delivered:
            // 这个源连得上: 之前没送到的跟着补。
            pending.scheduleFlush(reason: "report delivered", reachableSourceID: song.sourceID)
        case .waiting, .failed(.retryLater):
            guard submission else { return }
            let report = PendingServerPlaybackReport(
                sourceID: song.sourceID,
                songID: song.id,
                songPath: song.filePath,
                playedAt: playedAt
            )
            pending.record(report)
        case .notReported, .failed(.drop):
            return
        }
    }

    /// 补报队列里的一条。
    func deliverPendingServerPlaybackReport(
        _ report: PendingServerPlaybackReport
    ) async -> ServerPlaybackReportOutcome {
        await sendServerPlaybackReport(
            sourceID: report.sourceID,
            songPath: report.songPath,
            submission: true,
            playedAt: report.playedAt
        )
    }

    /// 送一次回报, 不记队列。
    private func sendServerPlaybackReport(
        sourceID: String,
        songPath: String,
        submission: Bool,
        playedAt: Date
    ) async -> ServerPlaybackReportOutcome {
        let sources: [MusicSource]
        do {
            sources = try await sourcesProvider()
        } catch {
            return .failed(.retryLater)
        }
        // 源删掉了: 不报, 队列里的也丢。
        guard let source = sources.first(where: { $0.id == sourceID }), !source.isDeleted else {
            return .notReported
        }
        let supported = submission
            ? ServerPlaybackReportPolicy.supportsPlayedReport(source.type)
            : ServerPlaybackReportPolicy.supportsNowPlayingReport(source.type)
        guard supported else { return .notReported }
        // 停用的源不去连它, 「已播放」等它重新启用。
        guard source.isEnabled else { return .waiting }
        guard let reporter = connector(for: source) as? any ServerScrobblingConnector else {
            // 能回报的源暂时拿不到连接器(凭据读不出、线路没定、源正在改配置)。
            return .failed(.retryLater)
        }
        do {
            try await reporter.scrobble(songPath: songPath, submission: submission, playedAt: playedAt)
            return .delivered
        } catch {
            let disposition = ServerPlaybackReportFailureClassifier.disposition(of: error)
            plog("Server playback report failed source=\(sourceID.prefix(8)) type=\(source.type.rawValue) played=\(submission) next=\(disposition.rawValue) error=\(String(describing: error).prefix(160))")
            return .failed(disposition)
        }
    }

    /// 拉取服务端曲库源上的用户歌单。源不支持(NAS / 云盘 / 本地)返回 nil,
    /// 与"支持但一个歌单都没有"(返回空快照)区分开 —— 后者要清理本地陈旧镜像,
    /// 前者什么都不该动。
    func fetchServerPlaylists(
        for source: MusicSource,
        progress: @escaping ServerPlaylistProgress = { _ in }
    ) async throws -> ServerPlaylistSnapshot? {
        guard let conn = connector(for: source) as? any ServerPlaylistConnector else { return nil }
        return try await conn.fetchServerPlaylists(progress: progress)
    }

    /// 往服务端歌单里追加这些歌。歌必须都来自 `source`; 源在请求途中被停用、
    /// 删除或换了账户时按取消处理, 回来的明细不再落地。对不上服务端曲目 id 的
    /// 歌只跳过它自己, 其余照加, 跳过的首数随结果带回; 一首都对不上才报错。
    func appendSongs(
        _ songs: [Song],
        toServerPlaylist serverPlaylistID: String,
        source: MusicSource
    ) async throws -> (playlist: ServerPlaylist, skippedCount: Int) {
        guard ServerPlaylistWritebackPolicy.supports(source.type),
              songs.allSatisfy({ $0.sourceID == source.id }) else { throw CancellationError() }
        let itemIDs = songs.compactMap { song in
            ServerPlaylistWritebackPolicy.songID(fromConnectorPath: song.filePath, sourceType: source.type)
        }
        if itemIDs.isEmpty, let first = songs.first { throw SourceError.fileNotFound(first.filePath) }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope),
              let conn = connector(for: source) as? any ServerPlaylistAppendingConnector else {
            throw CancellationError()
        }
        let playlist = try await conn.appendToServerPlaylist(id: serverPlaylistID, itemIDs: itemIDs)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope) else {
            throw CancellationError()
        }
        return (playlist, songs.count - itemIDs.count)
    }

    func removeSongs(_ songs: [Song], fromServerPlaylist id: String, source: MusicSource) async throws -> ServerPlaylistRemovalResult {
        guard source.type.isSubsonicFamily, !songs.isEmpty else { throw CancellationError() }
        let itemIDs = try songs.map { song in
            guard song.sourceID == source.id,
                  let itemID = ServerPlaylistWritebackPolicy.songID(fromConnectorPath: song.filePath, sourceType: source.type)
            else { throw SourceError.fileNotFound(song.filePath) }
            return itemID
        }
        let scope = Self.audioCacheScopeSignature(for: source)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope),
              let provider = connector(for: source) as? any ServerPlaylistRemovingConnector else { throw CancellationError() }
        let result = try await provider.removeFromServerPlaylist(id: id, itemIDs: Set(itemIDs))
        try Task.checkCancellation()
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope) else { throw CancellationError() }
        return result
    }

    /// 重排服务器歌单前读一次明细(#449)。源在请求途中被停用、删除或换了账户时按取消处理。
    func serverPlaylistForReordering(id: String, source: MusicSource) async throws -> ServerPlaylist {
        guard source.type.isSubsonicFamily else { throw CancellationError() }
        let scope = Self.audioCacheScopeSignature(for: source)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope),
              let provider = connector(for: source) as? any ServerPlaylistReorderingConnector else { throw CancellationError() }
        let playlist = try await provider.serverPlaylistForReordering(id: id)
        try Task.checkCancellation()
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope) else { throw CancellationError() }
        return playlist
    }

    func reorderServerPlaylist(
        id: String,
        expectedTrackIDs: [String],
        orderedTrackIDs: [String],
        source: MusicSource
    ) async throws -> ServerPlaylistReorderResult {
        guard source.type.isSubsonicFamily else { throw CancellationError() }
        let scope = Self.audioCacheScopeSignature(for: source)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope),
              let provider = connector(for: source) as? any ServerPlaylistReorderingConnector else { throw CancellationError() }
        let result = try await provider.reorderServerPlaylist(
            id: id, expectedTrackIDs: expectedTrackIDs, orderedTrackIDs: orderedTrackIDs
        )
        try Task.checkCancellation()
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope) else { throw CancellationError() }
        return result
    }

    /// 在服务端新建一个空歌单, 歌随后用 `appendSongs` 加。和加歌一样, 源在请求途中被停用、
    /// 删除或换了账户时按取消处理; 这类服务器不能新建时明确报出来, 不当成取消。
    func createServerPlaylist(named name: String, source: MusicSource) async throws -> ServerPlaylist {
        guard ServerPlaylistWritebackPolicy.supportsCreating(source.type) else {
            throw ServerPlaylistAppendError.creationUnsupported
        }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope) else {
            throw CancellationError()
        }
        guard let conn = connector(for: source) as? any ServerPlaylistCreatingConnector else {
            throw ServerPlaylistAppendError.creationUnsupported
        }
        let playlist = try await conn.createServerPlaylist(named: name)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope) else {
            throw CancellationError()
        }
        return playlist
    }

    func updateServerPlaylistDescription(
        id: String, description: String, source: MusicSource
    ) async throws -> ServerPlaylist {
        guard PlaylistDescriptionPolicy.supportsServerWriteback(source.type) else {
            throw ServerPlaylistAppendError.readOnly
        }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope),
              let provider = connector(for: source) as? any ServerPlaylistDescriptionConnector else {
            throw CancellationError()
        }
        let refreshed = try await provider.updateServerPlaylistDescription(id: id, description: description)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope) else {
            throw CancellationError()
        }
        return refreshed
    }

    func serverMediaSharingAvailability(
        for target: ServerMediaShareTarget
    ) async throws -> ServerMediaSharingAvailability {
        let sources = try await sourcesProvider()
        guard let source = sources.first(where: {
            $0.id == target.sourceID && $0.isEnabled && !$0.isDeleted
        }) else {
            throw SourceError.fileNotFound("Source not found for media share")
        }
        guard ServerMediaShareTargetPolicy.supports(source.type) else {
            return .unsupported
        }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope),
              let provider = connector(for: source) as? any ServerMediaSharingConnector else {
            throw CancellationError()
        }
        let availability = try await provider.serverMediaSharingAvailability()
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope) else {
            throw CancellationError()
        }
        return availability
    }

    func createServerMediaShare(
        for target: ServerMediaShareTarget,
        description: String?,
        expiresAt: Date?
    ) async throws -> ServerMediaShare {
        try Task.checkCancellation()
        let request = try ServerMediaShareRequest(
            itemIDs: target.itemIDs,
            description: description,
            expiresAt: expiresAt
        )
        let sources = try await sourcesProvider()
        guard let source = sources.first(where: {
            $0.id == target.sourceID && $0.isEnabled && !$0.isDeleted
        }) else {
            throw SourceError.fileNotFound("Source not found for media share")
        }
        guard ServerMediaShareTargetPolicy.supports(source.type) else {
            throw ServerMediaSharingError.unsupported
        }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope),
              let provider = connector(for: source) as? any ServerMediaSharingConnector else {
            throw CancellationError()
        }
        // `withMutation` deliberately never replays this call on an alternate
        // route: a lost response cannot prove that the first route did not
        // already create a public link.
        return try await provider.createServerMediaShare(request)
    }

    func fetchServerListeningStats(
        for source: MusicSource
    ) async throws -> ServerListeningStatsPayload? {
        guard source.type.serverListeningStatsCapability != .unavailable else { return nil }
        let connector = connector(for: source)
        if let provider = connector as? any ServerListeningStatsConnector {
            return try await provider.fetchServerListeningStats()
        }

        // If a supported source ever resolves to a connector without this optional
        // capability, preserve any concrete connection error before reporting the
        // implementation mismatch. It must not be presented as an unsupported service.
        try await connector.connect()
        throw SourceError.connectionFailed(
            String(localized: "stats_server_error_connector_unavailable")
        )
    }

    /// 按书收藏的连接器(Ting Reader)；源不支持时为 nil。
    func serverBookFavoriteConnector(for source: MusicSource) -> (any ServerBookFavoriteConnector)? {
        connector(for: source) as? any ServerBookFavoriteConnector
    }

    /// 专辑 / 艺人收藏的连接器；源不支持时为 nil。
    func serverCollectionFavoriteConnector(for source: MusicSource) -> (any ServerCollectionFavoriteConnector)? {
        guard source.type.supportsServerCollectionFavorites else { return nil }
        return connector(for: source) as? any ServerCollectionFavoriteConnector
    }

    func fetchServerFavorites(for source: MusicSource) async throws -> ServerFavoriteSnapshot? {
        guard ServerFavoriteWritebackPolicy.supports(source.type) else { return nil }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope),
              let conn = connector(for: source) as? any ServerFavoriteConnector else {
            throw CancellationError()
        }
        let snapshot = try await conn.fetchServerFavorites()
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope) else {
            throw CancellationError()
        }
        return snapshot
    }

    func fetchServerFavorites(sourceID: String) async throws -> ServerFavoriteSnapshot? {
        let sources = try await sourcesProvider()
        guard let source = sources.first(where: {
            $0.id == sourceID && $0.isEnabled && !$0.isDeleted
        }) else {
            throw SourceError.fileNotFound("Source not found for favorite refresh")
        }
        return try await fetchServerFavorites(for: source)
    }

    func setServerFavorite(
        for song: Song,
        source: MusicSource,
        isFavorite: Bool
    ) async throws -> ServerFavoriteSnapshot? {
        guard source.id == song.sourceID else { throw CancellationError() }
        let expectedScope = Self.audioCacheScopeSignature(for: source)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope) else {
            throw CancellationError()
        }
        guard ServerFavoriteWritebackPolicy.supports(source.type) else { return nil }
        guard let itemID = ServerFavoriteWritebackPolicy.songID(
            fromConnectorPath: song.filePath,
            sourceType: source.type
        ) else {
            throw SourceError.fileNotFound(song.filePath)
        }
        guard let conn = connector(for: source) as? any ServerFavoriteConnector else {
            throw SourceError.connectionFailed("Server favorite connector unavailable")
        }
        let snapshot = try await conn.setServerFavorite(itemID: itemID, isFavorite: isFavorite)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: expectedScope) else {
            throw CancellationError()
        }
        return snapshot
    }

    /// 扫描提交之后取走走查顺带读到的服务端评分(见 `ServerRatingObservingConnector`)。
    func takeObservedServerRatings(for source: MusicSource) async -> [String: Int] {
        guard let observer = connector(for: source) as? any ServerRatingObservingConnector else { return [:] }
        return await observer.takeObservedServerRatings()
    }

    /// 同一次走查里歌曲所属的服务端专辑(歌曲条目 id → 专辑 id)。
    func takeObservedSongAlbumIDs(for source: MusicSource) async -> [String: String] {
        guard let observer = connector(for: source) as? any ServerRatingObservingConnector else { return [:] }
        return await observer.takeObservedSongAlbumIDs()
    }

    /// 服务端打过分的专辑;服务端不报专辑评分时 nil。
    func fetchRatedServerAlbums(for source: MusicSource) async throws -> [String: Int]? {
        guard ServerRatingWritebackPolicy.supportsAlbumRatings(source.type),
              let provider = connector(for: source) as? any ServerAlbumRatingConnector else { return nil }
        let scope = Self.audioCacheScopeSignature(for: source)
        let ratings = try await provider.fetchRatedServerAlbums()
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope) else {
            throw CancellationError()
        }
        return ratings
    }

    /// 本机专辑在这个源上的服务端专辑 id:从这张专辑在该源上的一首歌反查。
    func serverAlbumID(forSongItemID songItemID: String, source: MusicSource) async throws -> String? {
        guard ServerRatingWritebackPolicy.supportsAlbumRatings(source.type),
              let provider = connector(for: source) as? any ServerCollectionFavoriteConnector else { return nil }
        let scope = Self.audioCacheScopeSignature(for: source)
        let albumID = try await provider.serverCollectionMembership(songItemID: songItemID).albumID
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope) else {
            throw CancellationError()
        }
        return albumID.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 扫描提交之后取走走查读过的库(见 `ServerLibraryListingConnector`)。
    func takeObservedServerLibraries(for source: MusicSource) async -> [ServerLibraryDescriptor]? {
        guard let lister = connector(for: source) as? any ServerLibraryListingConnector else { return nil }
        return await lister.takeObservedServerLibraries()
    }

    /// 源设置里按库选「音乐 / 有声 / 不同步」前,先问服务器有哪些库。
    func fetchServerLibraries(for source: MusicSource) async throws -> [ServerLibraryDescriptor] {
        guard let lister = connector(for: source) as? any ServerLibraryListingConnector else { return [] }
        return try await lister.fetchServerLibraries()
    }

    // MARK: - Server-kept listening progress and chapters (Audiobookshelf, Ting Reader)

    func fetchRecentTingReaderProgress(for source: MusicSource) async throws -> [TingReaderListeningProgress] {
        guard let provider = connector(for: source) as? any TingReaderProgressConnector else { return [] }
        return try await provider.fetchRecentListeningProgress()
    }

    func supportsServerListeningProgress(for source: MusicSource) -> Bool {
        connector(for: source) is any ServerListeningProgressConnector
    }

    func supportsServerListeningProgress(for song: Song) async -> Bool {
        guard let source = await source(withID: song.sourceID) else { return false }
        return supportsServerListeningProgress(for: source)
    }

    /// 这首歌在服务端的位置;没有、或源不记进度就是 nil。
    func fetchServerListeningProgress(for song: Song) async -> ServerListeningProgress? {
        guard let source = await source(withID: song.sourceID),
              let provider = connector(for: source) as? any ServerListeningProgressConnector else { return nil }
        do {
            return try await provider.fetchServerListeningProgress(for: [song.filePath]).first
        } catch {
            plog("🎧 Server progress read failed '\(song.title)': \(error.localizedDescription)")
            return nil
        }
    }

    /// 这首歌所在那本书在服务端的各条进度,现取;源不记进度、或读失败是 nil。
    func fetchServerBookListeningProgress(for song: Song) async -> [ServerListeningProgress]? {
        guard let source = await source(withID: song.sourceID),
              let provider = connector(for: source) as? any ServerListeningProgressConnector else { return nil }
        do {
            return try await provider.fetchServerBookListeningProgress(containing: song.filePath)
        } catch {
            plog("🎧 Server book progress read failed '\(song.title)': \(error.localizedDescription)")
            return nil
        }
    }

    /// 服务端给这首歌所在那本书设的片头 / 片尾秒数;源没有这项、或读失败是 nil。
    func fetchServerSpokenWordIntroOutro(for song: Song) async -> SpokenWordIntroOutro? {
        guard let source = await source(withID: song.sourceID),
              let provider = connector(for: source) as? any ServerSpokenWordIntroOutroConnector else { return nil }
        do {
            return try await provider.fetchSpokenWordIntroOutro(songPath: song.filePath)
        } catch {
            plog("🎧 Server intro/outro read failed '\(song.title)': \(error.localizedDescription)")
            return nil
        }
    }

    /// 扫描收尾时整源取一遍,把别的客户端听到的位置带回本机。
    func fetchServerListeningProgress(for source: MusicSource, songPaths: [String]) async -> [ServerListeningProgress] {
        guard !songPaths.isEmpty,
              let provider = connector(for: source) as? any ServerListeningProgressConnector else { return [] }
        do {
            return try await provider.fetchServerListeningProgress(for: songPaths)
        } catch {
            plog("🎧 Server progress read failed source=\(source.id.prefix(8))…: \(error.localizedDescription)")
            return []
        }
    }

    func reportServerListeningProgress(for song: Song, position: TimeInterval, duration: TimeInterval, isFinished: Bool) async {
        guard let source = await source(withID: song.sourceID),
              let provider = connector(for: source) as? any ServerListeningProgressConnector else { return }
        do {
            try await provider.reportListeningProgress(
                songPath: song.filePath,
                position: position,
                duration: duration,
                isFinished: isFinished
            )
        } catch {
            plog("🎧 Server progress push failed '\(song.title)': \(error.localizedDescription)")
        }
    }

    func fetchServerChapters(for song: Song) async -> [MediaChapter] {
        guard let source = await source(withID: song.sourceID),
              let provider = connector(for: source) as? any ServerChapterProvidingConnector else { return [] }
        return (try? await provider.fetchServerChapters(songPath: song.filePath)) ?? []
    }

    func serverPodcastNotes(for song: Song) async -> String? {
        guard let source = await source(withID: song.sourceID),
              let provider = connector(for: source) as? any ServerPodcastNotesConnector else { return nil }
        return try? await provider.podcastNotes(for: song.filePath)
    }

    func source(withID id: String) async -> MusicSource? {
        guard let sources = try? await sourcesProvider() else { return nil }
        return sources.first { $0.id == id }
    }

    func fetchServerRating(target: ServerSongRatingTarget, source: MusicSource) async throws -> Int? {
        let scope = Self.audioCacheScopeSignature(for: source)
        let rating: Int?
        if target.isAlbum {
            let provider = try await albumRatingConnector(target: target, source: source, scope: scope)
            rating = try await provider.fetchServerAlbumRating(albumID: target.itemID)
        } else {
            let provider = try await ratingConnector(target: target, source: source, scope: scope)
            rating = try await provider.fetchServerRating(itemID: target.itemID)
        }
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope) else {
            throw CancellationError()
        }
        return rating
    }

    func setServerRating(
        target: ServerSongRatingTarget, source: MusicSource, rating: Int?
    ) async throws -> Int? {
        let scope = Self.audioCacheScopeSignature(for: source)
        let confirmed: Int?
        if target.isAlbum {
            let provider = try await albumRatingConnector(target: target, source: source, scope: scope)
            confirmed = try await provider.setServerAlbumRating(albumID: target.itemID, rating: rating)
        } else {
            let provider = try await ratingConnector(target: target, source: source, scope: scope)
            confirmed = try await provider.setServerRating(itemID: target.itemID, rating: rating)
        }
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope) else {
            throw CancellationError()
        }
        return confirmed
    }

    private func albumRatingConnector(
        target: ServerSongRatingTarget, source: MusicSource, scope: String
    ) async throws -> any ServerAlbumRatingConnector {
        try Task.checkCancellation()
        guard ServerRatingWritebackPolicy.supportsAlbumRatings(source.type), source.id == target.sourceID,
              MusicSourceScopeFingerprint.make(for: source, includeSourceID: true) == target.accountFingerprint,
              await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope),
              let provider = connector(for: source) as? any ServerAlbumRatingConnector else {
            throw CancellationError()
        }
        return provider
    }

    private func ratingConnector(
        target: ServerSongRatingTarget, source: MusicSource, scope: String
    ) async throws -> any ServerRatingConnector {
        try Task.checkCancellation()
        guard ServerRatingWritebackPolicy.supports(source.type), source.id == target.sourceID,
              MusicSourceScopeFingerprint.make(for: source, includeSourceID: true) == target.accountFingerprint,
              await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope),
              let provider = connector(for: source) as? any ServerRatingConnector else {
            throw CancellationError()
        }
        return provider
    }

    private func sourceScopeIsCurrent(
        sourceID: String,
        expectedScope: String
    ) async -> Bool {
        guard !credentialChangesInProgress.contains(sourceID),
              !MusicSourceSecurityRevision.hasPendingChange(for: sourceID),
              let sources = try? await sourcesProvider(),
              let current = sources.first(where: {
                  $0.id == sourceID && $0.isEnabled && !$0.isDeleted
              }) else { return false }
        return Self.audioCacheScopeSignature(for: current) == expectedScope
    }

    private func ensureCurrentPlaybackResolutionScope(
        sourceID: String,
        expectedScope: String,
        streamEpoch: UInt64
    ) async throws {
        guard CloudPlaybackSource.isStreamEpochTicketCurrent(
            sourceID: sourceID,
            ticket: streamEpoch
        ), await sourceScopeIsCurrent(
            sourceID: sourceID,
            expectedScope: expectedScope
        ) else {
            throw CancellationError()
        }
    }

    func fetchServerRadioStations(for source: MusicSource) async throws -> ServerRadioStationSnapshot? {
        guard let conn = connector(for: source) as? any ServerRadioConnector else { return nil }
        return try await conn.fetchServerRadioStations()
    }

    func resolveServerRadioStream(
        sourceID: String,
        stationID: String,
        forceRefresh: Bool = false
    ) async throws -> URL {
        let sources = try await sourcesProvider()
        guard let source = sources.first(where: {
            $0.id == sourceID && $0.isEnabled && !$0.isDeleted
        }) else {
            throw SourceError.fileNotFound("Source not found for radio station")
        }
        guard let resolver = connector(for: source) as? any ServerRadioStreamResolvingConnector else {
            throw SourceError.connectionFailed("Server radio resolver unavailable")
        }
        return try await resolver.resolveServerRadioStream(
            stationID: stationID,
            forceRefresh: forceRefresh
        )
    }

    /// 该歌是否来自"服务端曲库源"(Subsonic/Navidrome、Jellyfin/Emby/Plex)。
    /// 这类源的 title/artist/album/duration 由服务端权威提供, 刮削不应覆盖,
    /// 也不该为取标签去读(可能转码的)音频流。
    func isServerLibrarySource(for song: Song) async -> Bool {
        guard let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == song.sourceID }) else {
            return false
        }
        return source.type.isServerLibrary
    }

    func supportsSidecarWriting(for song: Song) async -> Bool {
        guard let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == song.sourceID }) else {
            return false
        }
        return Self.supportsSidecarWriting(sourceType: source.type)
    }

    func tagMetadataPersistenceMode(for song: Song) async -> TagMetadataPersistenceMode {
        guard let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == song.sourceID }) else {
            return .localOnly
        }
        return Self.tagMetadataPersistenceMode(for: song, sourceType: source.type)
    }

    /// The same answer for many songs, with the sources read once.
    func tagMetadataPersistenceModes(for songs: [Song]) async -> [String: TagMetadataPersistenceMode] {
        let types = Dictionary(
            ((try? await sourcesProvider()) ?? []).map { ($0.id, $0.type) },
            uniquingKeysWith: { first, _ in first }
        )
        var modes: [String: TagMetadataPersistenceMode] = [:]
        for song in songs {
            modes[song.id] = types[song.sourceID].map { Self.tagMetadataPersistenceMode(for: song, sourceType: $0) }
                ?? .localOnly
        }
        return modes
    }

    nonisolated static func tagMetadataPersistenceMode(
        for song: Song,
        sourceType: MusicSourceType
    ) -> TagMetadataPersistenceMode {
        switch AudioMetadataWritebackPolicy.capability(
            sourceType: sourceType,
            format: song.fileFormat
        ) {
        case .embedded:
            return song.isCueTrack || song.isStreamDescriptor ? .sidecarOnly : .embedded
        case .serverAPI:
            return .serverAPI
        case .sidecarOnly:
            return .sidecarOnly
        case .localOnly:
            return .localOnly
        }
    }

    private func persistReplacementLocation(from original: Song, to updated: Song,
                                            using connector: any MusicSourceConnector) async throws {
        let keys = await (connector as? U115Source)?.replacementIndexKeys(from: original.filePath, to: updated.filePath)
        try await metadataFileReplacementHandler?(original, updated, keys)
    }

    /// The tag editor's only source-write entry point. Capability routing,
    /// per-field outcomes, optimistic replacement, and provider/API error
    /// reporting all stay behind this boundary.
    func writeTagMetadata(
        original: Song,
        updated: Song,
        coverData: Data?
    ) async throws -> TagMetadataWritebackReport {
        let mode = await tagMetadataPersistenceMode(for: original)
        // 只读音乐源(Apple Music 资料库也在内)什么都不写,旁路文件源只改文字时也不写:
        // 不连音乐源,连不上也不耽误修改存进 Primuse。
        guard TagWritebackKeepPolicy.needsSource(
            capability: mode.capability,
            changesCover: coverData?.isEmpty == false
        ) else {
            return await TagMetadataWritebackCoordinator.write(
                mode: mode,
                connector: nil,
                original: original,
                updated: updated,
                coverData: coverData
            )
        }
        let connector: any MusicSourceConnector
        do {
            connector = try await connectorForSong(original)
        } catch {
            // 连不上音乐源:按写入失败报,修改照样留在 Primuse,恢复连接后自动再写。
            plog("Metadata writeback source unavailable songID=\(original.id) "
                + "mode=\(String(describing: mode)): \(error.localizedDescription)")
            return TagMetadataWritebackCoordinator.sourceUnavailable(
                mode: mode,
                original: original,
                updated: updated,
                coverData: coverData,
                error: error
            )
        }
        let report = await TagMetadataWritebackCoordinator.write(
            mode: mode,
            connector: connector,
            original: original,
            updated: updated,
            coverData: coverData
        )
        var writesServerAudio = false
        if mode == .serverAPI {
            let type = (try? await sourcesProvider())?.first(where: { $0.id == original.sourceID })?.type
            writesServerAudio = type == .subsonic || type == .airsonic || type == .fnMusic || type == .synologyAudioStation
        }
        if mode == .embedded || writesServerAudio {
            // The file may already have reached the replace stage even when a
            // mandatory readback later reports an error. Never retain bytes
            // cached under the pre-write revision in either outcome.
            deleteAudioCache(for: original)
        }
        let relocated = report.replacementAfterFailedVerification ?? report.updatedSong
        if relocated.filePath != original.filePath {
            try await persistReplacementLocation(from: original, to: relocated, using: connector)
        }
        if mode == .embedded {
            // The next batch edit on this source says beforehand that the
            // source refused last time; a write that goes through forgets it.
            if report.localSaveNotice != nil {
                SourceWriteRefusalMemory.recordRefusal(sourceID: original.sourceID)
            } else if report.remoteMutationOccurred {
                SourceWriteRefusalMemory.recordWrite(sourceID: original.sourceID)
                // 标签写进了音频文件：歌词编辑器接着保存时，这个新身份算 Primuse 自己写的。
                LyricsWriteback.recordOwnAudioWrite(report.updatedSong)
            }
        }
        if report.remoteMutationOccurred {
            let writtenFields = report.fields.compactMap { result -> String? in
                if case .written = result.disposition { return result.field.rawValue }
                return nil
            }
            plog(
                "Metadata writeback completed for songID=\(original.id) "
                    + "mode=\(String(describing: mode)) fields=\(writtenFields.joined(separator: ","))"
            )
        }
        return report
    }

    /// Where saved lyrics go for this song: the user's choice, narrowed to
    /// `.off` unless the source and format take part in the guarded
    /// whole-file replacement.
    func lyricsEmbeddingMode(for song: Song) async -> LyricsEmbeddingMode {
        let mode = EmbeddedLyricsCopyPolicy.mode(forSongID: song.id)
        guard mode != .off,
              let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == song.sourceID }) else {
            return .off
        }
        let effective = EmbeddedLyricsCopyPolicy.effectiveMode(
            mode,
            sourceType: source.type,
            format: song.fileFormat,
            isCueTrack: song.isCueTrack,
            isStreamDescriptor: song.isStreamDescriptor
        )
        guard effective == .alongside else { return effective }
        // 歌曲旁边写不了文件(单独添加的文件没有所在文件夹授权、文件夹不能写):只剩嵌入那一半。
        return SaveLocationPolicy.effectiveLyricsMode(
            effective,
            folder: await saveLocationAccess(for: song, sourceType: source.type).folder
        )
    }

    /// 音频文件和所在文件夹现在能不能写。只有本机文件探测得出,其他源返回「不知道」,由服务端在写的时候判断。
    func saveLocationAccess(for song: Song) async -> SaveLocationAccess {
        guard let type = (try? await sourcesProvider())?.first(where: { $0.id == song.sourceID })?.type else {
            return .unknown
        }
        return await saveLocationAccess(for: song, sourceType: type)
    }

    private func saveLocationAccess(for song: Song, sourceType: MusicSourceType) async -> SaveLocationAccess {
        guard sourceType == .local, !song.isCueTrack, !song.isStreamDescriptor,
              let probing = try? await connectorForSong(song) as? any SaveLocationProbing else {
            return .unknown
        }
        return await probing.saveLocationAccess(for: song.filePath)
    }

    /// 单独添加的文件补授权所在文件夹(用户在保存歌词时从文件夹选择器选的)。书签在后台建;
    /// 已经在用的连接器原样留着,只让它接着用上新授权 —— 不换连接器,同一个源正在播放的歌不受影响。
    func grantFolderAccess(for song: Song, folderURL: URL) async throws {
        #if os(iOS) || os(macOS)
        let sourceID = song.sourceID
        try await Task.detached(priority: .userInitiated) {
            _ = try LocalBookmarkStore.grantFolderAccess(sourceID: sourceID, folderURL: folderURL)
        }.value
        var reloaded = Set<ObjectIdentifier>()
        for connector in [connectors[sourceID], sidecarConnectors[sourceID]].compactMap({ $0 }) {
            guard let local = connector as? LocalFileSource,
                  reloaded.insert(ObjectIdentifier(local)).inserted else { continue }
            await local.reloadFolderGrants()
        }
        #endif
    }

    /// Where scraped artwork goes for this song: the user's choice, narrowed
    /// to `.off` unless the source and format take part in the guarded
    /// whole-file replacement.
    func coverEmbeddingMode(for song: Song) async -> CoverEmbeddingMode {
        let mode = EmbeddedCoverPolicy.mode()
        guard mode != .off,
              let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == song.sourceID }) else {
            return .off
        }
        let effective = EmbeddedCoverPolicy.effectiveMode(
            mode,
            sourceType: source.type,
            format: song.fileFormat,
            isCueTrack: song.isCueTrack,
            isStreamDescriptor: song.isStreamDescriptor
        )
        guard effective == .alongside else { return effective }
        return SaveLocationPolicy.effectiveCoverMode(
            effective,
            folder: await saveLocationAccess(for: song, sourceType: source.type).folder
        )
    }

    /// Stores or removes the lyrics inside the audio file and leaves every
    /// other tag alone. Returns the song with the replaced file's identity so
    /// the next scan and the next edit still recognise it.
    func writeEmbeddedLyrics(_ lyrics: EmbeddedLyricsEdit, for song: Song) async throws -> Song {
        let updated = try await replaceEmbeddedAssets(of: song, coverData: nil, lyrics: lyrics)
        plog("Embedded lyrics writeback completed for songID=\(song.id) edit=\(lyrics.logName)")
        return updated
    }

    /// Stores this picture as the audio file's front cover and leaves every
    /// other tag, the lyrics included, alone. Returns the song with the
    /// replaced file's identity, like `writeEmbeddedLyrics`.
    func writeEmbeddedCover(_ coverData: Data, for song: Song) async throws -> Song {
        let updated = try await replaceEmbeddedAssets(of: song, coverData: coverData, lyrics: .keep)
        plog("Embedded cover writeback completed for songID=\(song.id) bytes=\(coverData.count)")
        return updated
    }

    /// 刮削的封面和歌词一起写进音频文件：一次下载、改写、替换、回读，远程源不用整首传两遍。
    /// `coverData` 为 nil 时封面不动，`lyrics` 为 `.keep` 时歌词不动；替换前按 `policy` 看文件里
    /// 已有的。返回文件此刻的身份，`unchanged` 为真表示没有替换文件；`lyricsHandling` 说歌词这一项怎么处理的
    /// （`.leftForFieldReplace` 时调用方要接着按字段替换）。
    func writeEmbeddedAssets(
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit,
        policy: EmbeddedAssetWritePolicy,
        for song: Song
    ) async throws -> (song: Song, unchanged: Bool, lyricsHandling: EmbeddedAssetLyricsHandling) {
        let outcome = try await replaceEmbeddedAssetsReporting(
            of: song, coverData: coverData, lyrics: lyrics, policy: policy
        )
        plog("Embedded assets writeback completed for songID=\(song.id) coverBytes=\(coverData?.count ?? 0) lyrics=\(lyrics.logName) unchanged=\(outcome.unchanged) lyricsHandling=\(String(describing: outcome.lyricsHandling))")
        return outcome
    }

    /// Returns the original media locally, or just its complete tags from a file source.
    /// The editor uses these bytes for inspection; replacements always reopen the guarded source.
    func editorEmbeddedFileData(for song: Song) async throws -> Data {
        try await editorEmbeddedFile(for: song, refreshFromSource: false).data
    }

    func editorEmbeddedPictures(
        for song: Song, in library: MusicLibrary, store: MetadataAssetStore = .shared
    ) async throws -> [EmbeddedPictureArchive.Picture] {
        let epoch = CloudPlaybackSource.streamEpochTicket(sourceID: song.sourceID)
        let file = try await editorEmbeddedFile(for: song, refreshFromSource: true)
        try Task.checkCancellation()
        let pictures = try await Task.detached(priority: .utility) {
            try EmbeddedPictureArchive.pictures(in: file.data, format: song.fileFormat)
        }.value
        try Task.checkCancellation()
        guard CloudPlaybackSource.isStreamEpochTicketCurrent(sourceID: song.sourceID, ticket: epoch) else {
            throw CancellationError()
        }
        if let front = pictures.first(where: { $0.role == 3 }) ?? pictures.first {
            await library.installEmbeddedCover(front.data, for: song, refreshingEmbedded: file.fromSource, store: store)
        }
        return pictures
    }

    private func editorEmbeddedFile(for song: Song, refreshFromSource: Bool) async throws -> (data: Data, fromSource: Bool) {
        guard !song.isCueTrack, !song.isStreamDescriptor, [.mp3, .flac, .m4a, .alac].contains(song.fileFormat),
              let source = try await sourcesProvider().first(where: { $0.id == song.sourceID && $0.isEnabled && !$0.isDeleted }),
              source.type == .local || source.type.supportsEmbeddedMetadataBackfill else {
            throw EmbeddedMetadataWritebackSourceError.unsupported
        }
        func mapped(_ url: URL) async throws -> Data {
            try await Task.detached(priority: .utility) { try Data(contentsOf: url, options: .mappedIfSafe) }.value
        }
        if let original = await directLocalFileURL(for: song) { return (try await mapped(original), true) }
        let cached = await cachedURLForBackgroundRead(for: song)
        if let cached, !refreshFromSource || deviceIsOffline { return (try await mapped(cached), false) }
        do {
            return (try await remoteEditorTagData(for: song, source: source, refreshFromSource: refreshFromSource), true)
        } catch {
            try Task.checkCancellation()
            guard let cached else { throw error }
            return (try await mapped(cached), false)
        }
    }

    private func remoteEditorTagData(for song: Song, source: MusicSource, refreshFromSource: Bool) async throws -> Data {
        let key = EditorTagReadKey(songID: song.id, path: song.filePath, scope: MusicSourceSecurityRevision.scopedFingerprint(for: source),
                                   revision: song.revision, modified: song.lastModified, bytes: song.fileSize)
        if let previous = editorTagRead, previous.key == key,
           previous.expires.map({ !refreshFromSource && Date() < $0 }) ?? true {
            return try await previous.task.value
        }
        let task = Task.detached(priority: .utility) { [self] in
            let reader = try await metadataRangeReader(for: song)
            return try await Self.readEditorTags(for: song) { offset, length in
                try await SpeculativeRangeRead.withBoundedResponses(requestedLength: length) {
                    try await reader.fetch(offset: offset, length: length, intent: .bulkBounded)
                }
            }
        }
        let id = UUID()
        editorTagRead = (key, id, task, nil)
        do {
            let data = try await task.value
            if editorTagRead?.id == id {
                editorTagRead?.expires = Date().addingTimeInterval(10)
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(10))
                    if self?.editorTagRead?.id == id { self?.editorTagRead = nil }
                }
            }
            return data
        } catch {
            if editorTagRead?.id == id { editorTagRead = nil }
            throw error
        }
    }

    private nonisolated static func readEditorTags(for song: Song, fetch: @Sendable (Int64, Int64) async throws -> Data) async throws -> Data {
        let headLength: Int64 = 16 * 1024
        let head = Data(try await fetch(0, song.fileSize > 0 ? min(song.fileSize, headLength) : headLength))
        if song.fileFormat == .m4a || song.fileFormat == .alac {
            guard song.fileSize > 0 else { throw EmbeddedMetadataWritebackSourceError.unsupported }
            guard let tags = try await ISOBaseMediaRangeReader.read(head: head, fileSize: song.fileSize, fetch: fetch) else {
                throw EmbeddedMetadataWritebackSourceError.unsupported
            }
            return tags
        }
        var data = head
        // 网盘上的文件可能已换过封面，库里的旧文件大小不能截断新标签。
        let limit = ISOBaseMediaRangeReader.maximumMetadataByteCount
        func extend(to count: Int) async throws {
            guard count <= limit else { throw EmbeddedMetadataWritebackSourceError.unsupported }
            while data.count < count {
                let length = min(count - data.count, ISOBaseMediaRangeReader.chunkByteCount)
                let bytes = try await fetch(Int64(data.count), Int64(length))
                guard bytes.count == length else { throw ISOBaseMediaRangeReader.ReadError.incompleteRange }
                data += bytes
            }
        }
        if song.fileFormat == .mp3 {
            guard let length = EmbeddedTagMetadataParser.id3TagByteCount(in: head) else { return head }
            try await extend(to: length)
            return data
        }
        guard head.starts(with: "fLaC".utf8) else { throw EmbeddedMetadataWritebackSourceError.unsupported }
        var cursor = 4
        while true {
            try await extend(to: cursor + 4)
            let last = data[cursor] & 128 != 0
            let length = data[(cursor + 1)..<(cursor + 4)].reduce(0) { ($0 << 8) | Int($1) }
            cursor += 4 + length
            try await extend(to: cursor)
            if last { return data }
        }
    }

    func writeEmbeddedPictures(_ edits: [String: Data], for song: Song) async throws -> Song {
        guard await tagMetadataPersistenceMode(for: song) == .embedded else {
            throw EmbeddedMetadataWritebackSourceError.unsupported
        }
        return try await replaceEmbeddedAssets(of: song, coverData: nil, lyrics: .keep, pictureEdits: edits)
    }

    /// Stores or removes the comment inside the audio file and leaves every
    /// other tag alone. Returns the song with the replaced file's identity.
    func writeEmbeddedComment(_ comment: EmbeddedLyricsEdit, for song: Song) async throws -> Song {
        let updated = try await replaceEmbeddedAssets(of: song, coverData: nil, lyrics: .keep, comment: comment)
        plog("Embedded comment writeback completed for songID=\(song.id) edit=\(comment.logName)")
        return updated
    }

    /// Whether this song's source and format take part in the guarded
    /// whole-file tag rewrite.
    func supportsEmbeddedTagWrite(for song: Song) async -> Bool {
        guard let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == song.sourceID }) else { return false }
        return EmbeddedLyricsCopyPolicy.canEmbed(
            sourceType: source.type,
            format: song.fileFormat,
            isCueTrack: song.isCueTrack,
            isStreamDescriptor: song.isStreamDescriptor
        )
    }

    private func replaceEmbeddedAssets(
        of song: Song,
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit,
        comment: EmbeddedLyricsEdit = .keep,
        pictureEdits: [String: Data] = [:]
    ) async throws -> Song {
        try await replaceEmbeddedAssetsReporting(
            of: song, coverData: coverData, lyrics: lyrics, comment: comment,
            policy: nil, pictureEdits: pictureEdits
        ).song
    }

    private func replaceEmbeddedAssetsReporting(
        of song: Song,
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit,
        comment: EmbeddedLyricsEdit = .keep,
        policy: EmbeddedAssetWritePolicy?,
        pictureEdits: [String: Data] = [:]
    ) async throws -> (song: Song, unchanged: Bool, lyricsHandling: EmbeddedAssetLyricsHandling) {
        let connector = try await connectorForSong(song)
        // The file may already have reached the replace stage when a later
        // step fails, so cached bytes are dropped in either outcome.
        defer { deleteAudioCache(for: song) }
        do {
            let result: EmbeddedMetadataWritebackResult
            if !pictureEdits.isEmpty {
                result = try await connector.writeEmbeddedPictures(pictureEdits, for: song)
            } else if comment == .keep, let policy {
                result = try await connector.writeEmbeddedAssets(
                    original: song,
                    coverData: coverData,
                    lyrics: lyrics,
                    policy: policy
                )
            } else if comment == .keep {
                result = try await connector.writeEmbeddedMetadata(
                    original: song,
                    updated: song,
                    coverData: coverData,
                    lyrics: lyrics,
                    writesTextTags: false
                )
            } else {
                result = try await connector.writeEmbeddedComment(comment, for: song)
            }
            var updated = song
            updated.filePath = result.filePath ?? song.filePath
            updated.fileSize = result.fileSize
            updated.lastModified = result.modifiedDate
            updated.revision = result.revision
            if updated.filePath != song.filePath {
                deleteAudioCache(for: song)
                try await persistReplacementLocation(from: song, to: updated, using: connector)
            }
            if !result.assetsUnchanged {
                // 歌词编辑器接着保存时，这次换掉的文件身份算 Primuse 自己写的，不当成「编辑期间被改过」。
                LyricsWriteback.recordOwnAudioWrite(updated)
            }
            return (updated, result.assetsUnchanged, result.assetLyrics)
        } catch let error as EmbeddedMetadataReplacementReadbackError {
            var relocated = song
            relocated.filePath = error.filePath
            relocated.fileSize = error.fileSize
            relocated.lastModified = nil
            relocated.revision = nil
            deleteAudioCache(for: song)
            try await persistReplacementLocation(from: song, to: relocated, using: connector)
            throw error
        }
    }

    func supportsMediaServerWriteback(for song: Song) async -> Bool {
        guard let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == song.sourceID }) else {
            return false
        }
        switch source.type {
        case .jellyfin, .emby, .plex, .fnMusic:
            return true
        default:
            // Keep Airsonic's native web editor on the manual tag-save path.
            return false
        }
    }

    func writeScrapedMetadataToMediaServer(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyricsLines: [LyricLine]?,
        lyricsContent: String? = nil
    ) async -> MediaServerWritebackResult {
        do {
            let connector = try await connectorForSong(updated)
            guard let writer = connector as? any MediaServerWritebackConnector else {
                return MediaServerWritebackResult(
                    unsupported: ["This media server connector does not support metadata writeback"]
                )
            }
            let sourceType = (try? await sourcesProvider())?.first(where: { $0.id == updated.sourceID })?.type
            let changedFields = TagMetadataWritebackField.changedFields(
                from: original, to: updated, includesCover: coverData?.isEmpty == false
            )
            let writesFnMusicFile = sourceType == .fnMusic
                && !changedFields.intersection(TagMetadataWritebackField.metadataFields.union([.cover])).isEmpty
            defer {
                // A lost response can follow a successful server-side tag edit.
                if writesFnMusicFile { deleteAudioCache(for: original) }
            }
            return await writer.writeScrapedMetadata(
                original: original,
                updated: updated,
                coverData: coverData,
                lyricsLines: lyricsLines,
                lyricsContent: lyricsContent
            )
        } catch {
            return MediaServerWritebackResult(errors: [error.localizedDescription])
        }
    }

    func removeLyricsFromMediaServer(for song: Song) async -> MediaServerWritebackResult {
        do {
            let connector = try await connectorForSong(song)
            guard let writer = connector as? any MediaServerWritebackConnector else {
                return MediaServerWritebackResult(
                    unsupported: ["This media server connector does not support lyrics removal"]
                )
            }
            return await writer.removeLyrics(for: song)
        } catch {
            return MediaServerWritebackResult(errors: [error.localizedDescription])
        }
    }

    nonisolated static func supportsSidecarWriting(sourceType: MusicSourceType) -> Bool {
        sourceType.supportsSidecarWriting
    }

    func refreshArtworkForPlayingSong(_ song: Song?) {
        playingArtworkRefreshTask?.cancel()
        playingArtworkRefreshTask = nil
        guard let song else { return }
        playingArtworkRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            await self?.refreshArtworkForFocusedSong(song)
        }
    }

    func refreshArtworkForFocusedSong(_ song: Song) async {
        guard let reference = song.coverArtFileName else { return }
        await MetadataAssetStore.shared.refreshFocusedArtwork(songID: song.id, sourceID: song.sourceID, reference: reference) {
            await CachedArtworkView.loadFromSource(ref: reference, songID: song.id, sourceID: song.sourceID,
                filePath: nil, fileFormat: nil, sourceManager: self, purpose: .fullResolution, priority: .foreground)
        }
    }

    func refreshServerFilePath(
        for song: Song,
        in library: MusicLibrary,
        source explicitSource: MusicSource? = nil,
        connectorOverride: (any MusicSourceConnector)? = nil
    ) async -> String? {
        let current = library.storedSong(id: song.id) ?? song
        let resolvedSource: MusicSource?
        if let explicitSource {
            resolvedSource = explicitSource
        } else {
            resolvedSource = (try? await sourcesProvider())?
                .first(where: { $0.id == current.sourceID && !$0.isDeleted })
        }
        guard let source = resolvedSource, source.type.isServerLibrary else {
            return SongPathPresentationPolicy.providerPath(current.serverFilePath)
        }
        let existing = SongPathPresentationPolicy.providerPath(current.serverFilePath)
        guard SongPathPresentationPolicy.needsServerFilePathRefresh(for: current, sourceType: source.type) else {
            return existing
        }
        let targetConnector = connectorOverride ?? connector(for: source)
        guard let provider = targetConnector as? any ServerSongPathProvidingConnector else {
            return existing
        }
        let rawFetched: String?
        do {
            rawFetched = try await provider.fetchServerFilePath(for: current.filePath)
        } catch {
            return existing
        }
        guard !Task.isCancelled else { return existing }
        let resolved = SongPathPresentationPolicy.resolvedServerFilePath(
            existing: current.serverFilePath,
            fetched: rawFetched
        )
        if let resolved,
           var stored = library.storedSong(id: current.id),
           stored.serverFilePath != resolved {
            stored.serverFilePath = resolved
            library.replaceSong(stored)
        }
        return resolved
    }

    private func playbackArtworkCachePaths(for song: Song) -> [String] {
        guard audioCacheReadsAreAllowed(for: song.sourceID),
              !blockedUntrustedAudioCachePaths.contains(audioCacheRelativePath(for: song)) else { return [] }
        return streamingSessionPartialPaths(for: song)
    }

    /// Snapshot committed playback bytes after the initial read-ahead. The
    /// range parser consumes each cached span and asks the connector only for gaps.
    nonisolated func embeddedFLACCoverDuringPlayback(for song: Song, headerOffset: Int?, allowsNetwork: Bool) async throws -> Data? {
        let epoch = CloudPlaybackSource.streamEpochTicket(sourceID: song.sourceID)
        if CloudPlaybackSource.playbackNetworkFetchesInFlight() > 0 {
            await CloudPlaybackSource.waitForPlaybackNetworkQuiet(maximumWait: .seconds(2))
        }
        try Task.checkCancellation()
        if let url = await cachedURLForBackgroundRead(for: song) {
            let image = try await ArtworkFetchService.embeddedAlbumCover(for: song, at: url)
            guard CloudPlaybackSource.isStreamEpochTicketCurrent(sourceID: song.sourceID, ticket: epoch)
            else { throw CancellationError() }
            return image
        }
        try Task.checkCancellation()
        let cache = await CloudPlaybackSource.cachedAudioRanges(
            partialPaths: playbackArtworkCachePaths(for: song), sourceID: song.sourceID, fileSize: song.fileSize
        )
        var reader: MetadataRangeReader?
        func fetchMissing(_ offset: Int64, _ length: Int64) async throws -> Data {
            try Task.checkCancellation()
            guard allowsNetwork else { throw MetadataRangeReadError.suffixRangeUnsupported }
            if reader == nil {
                reader = try await metadataRangeReader(for: song)
            }
            guard let reader else { throw URLError(.resourceUnavailable) }
            return try await SpeculativeRangeRead.withBoundedResponses(requestedLength: length) {
                try await reader.fetch(offset: offset, length: length, intent: .bulkBounded)
            }
        }
        let cover = try await RemoteMetadataReadPolicy.readFLACArtwork(
            head: Data(), fileSize: song.fileSize, frontPictureHeaderOffset: headerOffset,
            maximumFetchedBytes: 32 * 1024 * 1024, fetch: { offset, length in
                try Task.checkCancellation()
                guard CloudPlaybackSource.isStreamEpochTicketCurrent(sourceID: song.sourceID, ticket: epoch)
                else { throw CancellationError() }
                if let cache { return try await cache.read(offset: offset, length: length, fetchMissing: fetchMissing) }
                return try await fetchMissing(offset, length)
            }, decodePicture: FileMetadataReader.completeFLACPicture
        )
        try Task.checkCancellation()
        guard CloudPlaybackSource.isStreamEpochTicketCurrent(sourceID: song.sourceID, ticket: epoch)
        else { throw CancellationError() }
        return cover
    }

    func rereadAlbumCover(albumID: String, in library: MusicLibrary) async throws -> Bool {
        let found = try await ArtworkFetchService.shared.rereadAlbumCover(
            albumID: albumID, songs: library.albumSongs(albumID),
            isCurrent: { song in
                guard let live = library.visibleSong(id: song.id) else { return false }
                return live.albumID == albumID && live.sourceID == song.sourceID
                    && live.filePath == song.filePath && live.revision == song.revision
                    && live.fileSize == song.fileSize && live.coverArtFileName == song.coverArtFileName
            },
            readLocalFile: { [self] song in
                guard MetadataBackfillEligibilityPolicy.embeddedArtworkFormats.contains(song.fileFormat) else {
                    return .unavailable
                }
                let url: URL?
                if let cached = await cachedURLForBackgroundRead(for: song) {
                    url = cached
                } else {
                    url = await directLocalFileURL(for: song)
                }
                guard let url else { return .unavailable }
                return .inspected(try await ArtworkFetchService.embeddedAlbumCover(for: song, at: url))
            },
            readReference: { [self] song, reference in
                guard song.sourceID != AppleMusicLibraryIdentity.sourceID,
                      !MetadataAssetStore.isLocalCoverFileName(reference),
                      !CachedArtworkView.shouldIgnoreGenericFolderCover(ref: reference, filePath: song.filePath)
                else { return nil }
                let connector = try await auxiliaryConnector(for: song)
                return try await connector.fetchArtworkData(for: reference, maximumBytes: 32 * 1024 * 1024,
                                                            purpose: .fullResolution)
            },
            readRemoteFile: { [self] song in
                if song.sourceID == AppleMusicLibraryIdentity.sourceID {
                    if let data = await AppServices.shared.appleMusicLibrary.importedArtworkData(
                        songID: song.id, amID: song.filePath) { return data }
                    return await AppleMusicSongArtwork.image(for: song, pixelSize: 1536,
                                                             mirrorsIntoSongCache: false)?.platformPNGData()
                }
                guard MetadataBackfillEligibilityPolicy.embeddedArtworkFormats.contains(song.fileFormat) else { return nil }
                guard let source = await source(withID: song.sourceID), source.isEnabled, !source.isDeleted,
                      source.type.supportsEmbeddedMetadataBackfill else { return nil }
                let reader = try await metadataRangeReader(for: song)
                return try await ArtworkFetchService.embeddedAlbumCover(for: song) { offset, length in
                    try await SpeculativeRangeRead.withBoundedResponses(requestedLength: length) {
                        try await reader.fetch(offset: offset, length: length, intent: .bulkBounded)
                    }
                }
            },
            installEmbeddedSongCover: { song, data in
                await library.installEmbeddedCover(data, for: song)
            }
        )
        if found { CachedArtworkView.invalidateAlbumCover(albumID) }
        return found
    }

    /// Downloads artwork inside the connector's routed read operation. A local
    /// URL that becomes stale during a Wi-Fi handoff can therefore retire that
    /// route and retry through the configured public endpoint in the same view
    /// load, rather than poisoning the five-minute failed-artwork cache.
    func artworkData(
        for reference: String,
        sourceID: String,
        maximumBytes: Int,
        purpose: ArtworkFetchPurpose = .thumbnail,
        priority: ArtworkRequestCoordinator.Priority = .background
    ) async -> Data? {
        // Apple Music 资料库没有能取封面的连接器(只会落到「未实现」的占位连接器上);
        // 它的封面走 MusicKit 或 `AppleMusicLibraryService.importedArtworkData`(#77)。
        guard maximumBytes > 0,
              sourceID != AppleMusicLibraryIdentity.sourceID,
              let sources = try? await sourcesProvider(),
              let source = sources.first(where: { $0.id == sourceID }) else {
            return nil
        }
        let conn = connector(for: source)
        let identity = MetadataAssetStore.shared.artworkRequestIdentity(
            sourceID: sourceID, reference: reference, maximumBytes: maximumBytes, original: purpose == .originalAnimation
        )
        return await ArtworkRequestCoordinator.shared.request(identity: identity,
            maximumPixels: purpose == .thumbnail ? 480 : 1536, priority: priority) { pixels in
            do {
                let actualPurpose: ArtworkFetchPurpose = purpose == .originalAnimation ? .originalAnimation
                    : (pixels > 480 ? .fullResolution : .thumbnail)
                let data = try await conn.fetchArtworkData(for: reference, maximumBytes: maximumBytes, purpose: actualPurpose)
                SourceArtworkFailureRetention.shared.recordSettledLoad(sourceID: sourceID, reference: reference)
                if data == nil {
                    pdiag("🖼️ artwork fetch empty source=\(source.type.rawValue) ref=\(reference) purpose=\(purpose)")
                }
                return data
            } catch {
                // A dropped connection says nothing about the cover: views
                // ask again soon instead of waiting out the usual miss window.
                if PlainHTTPClient.isInterruptedExchange(error) {
                    SourceArtworkFailureRetention.shared.recordInterruptedTransfer(sourceID: sourceID, reference: reference)
                } else if !OperationCancellationPolicy.isCancellation(error) {
                    SourceArtworkFailureRetention.shared.recordSettledLoad(sourceID: sourceID, reference: reference)
                }
                pdiag(
                    "🖼️ artwork fetch failed source=\(source.type.rawValue) ref=\(reference) purpose=\(purpose) "
                        + "error=\(error.localizedDescription)"
                )
                return nil
            }
        }
    }

    /// A pure display save (name / autoConnect / isEnabled) must not cancel a
    /// live stream. Everything else must reach the transport: the scope
    /// fingerprint decides whether sessions are cancelled and offline bytes
    /// distrusted, while the construction signature decides whether the cached
    /// connector instance still matches the row (加密方式 / 协议版本 / 认证方式 /
    /// 设备信任 / 类型专属配置 都不在作用域指纹里). `force` is for call sites that
    /// already know the account/endpoint/credential identity moved.
    func refreshConnector(for sourceID: String, force: Bool = false) async {
        if force {
            invalidateConnectorCachesForSourceConfigurationChange([sourceID])
            await finishConnectorScopeRefresh(for: sourceID)
            return
        }

        let previousFingerprint = requiredConnectorScopeFingerprints[sourceID]
            ?? connectorScopeFingerprints[sourceID]
            ?? sidecarConnectorScopeFingerprints[sourceID]
            ?? recordedAudioCacheScopeSignatures[sourceID]
        let currentSource = (try? await sourcesProvider())?
            .first(where: { $0.id == sourceID && !$0.isDeleted })
        let currentFingerprint = currentSource.map(Self.audioCacheScopeSignature(for:))
        let currentConstruction = currentSource.map(Self.connectorConstructionSignature(for:))
        let tearsDownTransport = ConnectorRefreshInvalidationPolicy.invalidatesTransport(
            previousScopeFingerprint: previousFingerprint,
            currentScopeFingerprint: currentFingerprint,
            forcedByCaller: false
        )
        // 缓存里的实例 (播放连接器 / 凭据占位 / sidecar) 任何一个对不上当前源行
        // 就必须换掉: 用户改了 FTP 加密、S3 区域、NFS 版本、设备信任之后,
        // 不能继续用启动时那一份实例。
        let rebuildsConnector = ConnectorRefreshInvalidationPolicy.rebuildsConnector(
            hasCachedConnector: connectors[sourceID] != nil || unavailableConnectors[sourceID] != nil,
            cachedConstructionSignature: connectorConstructionSignatures[sourceID],
            currentConstructionSignature: currentConstruction
        ) || ConnectorRefreshInvalidationPolicy.rebuildsConnector(
            hasCachedConnector: sidecarConnectors[sourceID] != nil,
            cachedConstructionSignature: sidecarConnectorConstructionSignatures[sourceID],
            currentConstructionSignature: currentConstruction
        )
        if tearsDownTransport || rebuildsConnector {
            invalidateConnectorCachesForSourceConfigurationChange([sourceID])
        } else {
            plog("🛡️ Source row update kept active transport source=\(sourceID.prefix(8)) scope=unchanged")
        }
        await finishConnectorScopeRefresh(for: sourceID)
    }

    /// Begins a durable two-phase credential transition. The pending revision
    /// fences scans and connectors immediately, but cache reconciliation is
    /// deliberately not scheduled until the credential write commits. A
    /// normal persistence failure can therefore abort without deleting trusted
    /// offline bytes; a crash leaves the durable pending revision fail-closed.
    func credentialsWillChange(for sourceID: String) throws {
        guard !credentialChangesInProgress.contains(sourceID) else {
            throw POSIXError(.EBUSY)
        }
        try MusicSourceSecurityRevision.prepareChange(for: sourceID)
        credentialChangesInProgress.insert(sourceID)
        invalidateConnectorCachesForSourceConfigurationChange(
            [sourceID],
            scheduleValidation: false
        )
        let generation = (audioCacheScopeGenerationBySourceID[sourceID] ?? 0) &+ 1
        audioCacheScopeGenerationBySourceID[sourceID] = generation
        validatedAudioCacheSourceIDs.remove(sourceID)
        blockedAudioCacheSourceIDs.insert(sourceID)
        cancelAudioCacheWorkForScopeChange(sourceID: sourceID)
        NotificationCenter.default.post(
            name: .primuseSourceSecurityScopeWillChange,
            object: nil,
            userInfo: ["sourceID": sourceID]
        )
    }

    /// Completes a prepared transition after the new credential is durable.
    /// The effective fingerprint is unchanged by the promotion from pending to
    /// committed, and only now may reconciliation isolate the previous scope.
    func credentialsDidChange(for sourceID: String) throws {
        guard credentialChangesInProgress.contains(sourceID) else {
            throw POSIXError(.EINVAL)
        }
        try MusicSourceSecurityRevision.commitChange(for: sourceID)
        credentialChangesInProgress.remove(sourceID)
        FnConnectGatewayCredentialStore.invalidateSession(forSourceID: sourceID)
        audioCacheSourceConfigurationsDidChange([sourceID])
    }

    /// The storage API reported failure but cannot prove whether its target
    /// value was already made durable. Keep the pending revision and every
    /// source gate closed, while releasing only the in-process attempt lock so
    /// a later explicit retry can allocate a strictly newer revision.
    func credentialsChangeOutcomeUncertain(for sourceID: String) {
        credentialChangesInProgress.remove(sourceID)
    }

    /// Cancels a prepared transition when credential persistence did not
    /// mutate storage. Revalidation returns to the previous fingerprint and
    /// preserves its cache instead of treating the failed attempt as rotation.
    func credentialsDidNotChange(for sourceID: String) throws {
        guard credentialChangesInProgress.contains(sourceID) else {
            throw POSIXError(.EINVAL)
        }
        try MusicSourceSecurityRevision.abortChange(for: sourceID)
        credentialChangesInProgress.remove(sourceID)
        audioCacheSourceConfigurationsDidChange([sourceID])
    }

    private func finishConnectorScopeRefresh(for sourceID: String) async {
        guard !credentialChangesInProgress.contains(sourceID),
              !MusicSourceSecurityRevision.hasPendingChange(for: sourceID) else {
            return
        }
        let generation = connectorScopeValidationGenerationBySourceID[sourceID]
        await SourceConnectionRuntime.shared.invalidate(sourceID: sourceID)
        guard connectorScopeValidationGenerationBySourceID[sourceID] == generation,
              let sources = try? await sourcesProvider(),
              connectorScopeValidationGenerationBySourceID[sourceID] == generation,
              let source = sources.first(where: { $0.id == sourceID && !$0.isDeleted }) else {
            return
        }
        requiredConnectorScopeFingerprints[sourceID] = Self.audioCacheScopeSignature(for: source)
        knownCredentialScopeFingerprints[sourceID] =
            Self.audioCacheCredentialScopeSignature(for: source)
        connectorSourceModifiedAtByID[sourceID] = source.modifiedAt
        connectorScopeValidationPendingSourceIDs.remove(sourceID)
    }

    func removeConnector(for sourceID: String) async {
        // Cancelling a browsing session retires runtime state but does not
        // assert that credentials changed, so it must not advance the durable
        // security epoch or invalidate otherwise trusted offline bytes.
        invalidateConnectorCachesForSourceConfigurationChange([sourceID])
        await finishConnectorScopeRefresh(for: sourceID)
    }

    func disconnectAll() async {
        for (_, connector) in connectors {
            await connector.disconnect()
        }
        connectors.removeAll()
        connectorScopeFingerprints.removeAll()
        unavailableConnectors.removeAll()

        for (_, connector) in sidecarConnectors {
            if connector is SMBSource {
                // See the retention note above: a rejected libsmb2 request
                // can leave AMSMB2 4.0.3 unsafe to destroy. Remove it from the
                // reusable cache but keep that rare object alive.
                retiredSMBSidecarConnectors.append(connector)
            } else {
                await connector.disconnect()
            }
        }
        sidecarConnectors.removeAll()
        sidecarConnectorScopeFingerprints.removeAll()
        connectorConstructionSignatures.removeAll()
        sidecarConnectorConstructionSignatures.removeAll()
        requiredConnectorScopeFingerprints.removeAll()
        knownCredentialScopeFingerprints.removeAll()
        connectorSourceModifiedAtByID.removeAll()
        connectorScopeValidationPendingSourceIDs.removeAll()
        connectorScopeValidationGenerationBySourceID.removeAll()
        activeConnectionRoutes.removeAll()
        await FnConnectGatewaySessionStore.shared.invalidateAll()
        lastSuccessfulConnectionRoutes.removeAll()
        connectionRouteOwners.removeAll()
        playbackSourceAvailability = PlaybackSourceAvailabilityPolicy()
        playbackSourceConfigurationChanged(Set(unreachablePlaybackSourceIDs))
    }

    private func setActiveConnectionRoute(
        _ kind: SourceConnectionCandidateKind?,
        for sourceID: String,
        owner: UUID? = nil
    ) {
        // 一个已经被换掉的连接器在后台慢慢断开时还会回调一次 nil,
        // 那时这个源的活动路由已经属于新连接器, 不能被抹掉。
        guard ActiveConnectionRouteOwnershipPolicy.acceptsRouteUpdate(
            updateOwner: owner,
            currentOwner: connectionRouteOwners[sourceID]
        ) else { return }
        if let kind {
            // 路由没换就别写。Observation 不比较新旧值, 而音乐源卡片读着这两张
            // 表 —— 一轮扫描里连接器反复报同一条路由, 照写就会让整张来源列表
            // 一次次重建。
            guard activeConnectionRoutes[sourceID] != kind
                || lastSuccessfulConnectionRoutes[sourceID] != kind else { return }
            activeConnectionRoutes[sourceID] = kind
            lastSuccessfulConnectionRoutes[sourceID] = kind
        } else {
            guard activeConnectionRoutes[sourceID] != nil else { return }
            activeConnectionRoutes.removeValue(forKey: sourceID)
        }
    }
}

private extension SourceManager {
    nonisolated static func sidecarPathsToDelete(for song: Song) -> [String] {
        let songDir = (song.filePath as NSString).deletingLastPathComponent
        let songFileName = (song.filePath as NSString).lastPathComponent
        let songBase = (songFileName as NSString).deletingPathExtension

        var paths: [String] = []
        // 这里是按名猜路径、不列目录, 所以带语言后缀的字幕(`<曲名>.en.vtt`)
        // 无从枚举, 源里删歌时会被留下。留个孤儿文件, 好过把语言后缀一个个
        // 猜着删、删错别人的文件。
        for ext in PrimuseConstants.readableLyricsExtensions {
            paths.append((songDir as NSString).appendingPathComponent("\(songBase).\(ext)"))
        }
        paths.append((songDir as NSString).appendingPathComponent("\(songBase)-cover.jpg"))

        if let lyricsRef = song.lyricsFileName, isSafeLyricsSidecar(lyricsRef, for: song) {
            paths.append(lyricsRef)
        }
        if let coverRef = song.coverArtFileName, isSafeCoverSidecar(coverRef, for: song) {
            paths.append(coverRef)
        }

        var seen: Set<String> = [song.filePath]
        return paths.filter { path in
            guard seen.contains(path) == false else { return false }
            seen.insert(path)
            return true
        }
    }

    nonisolated static func isSafeLyricsSidecar(_ path: String, for song: Song) -> Bool {
        isSafeSameDirectorySidecar(
            path,
            for: song,
            allowedExtensions: Set(PrimuseConstants.readableLyricsExtensions),
            allowedBaseSuffixes: [""]
        )
    }

    nonisolated static func isSafeCoverSidecar(_ path: String, for song: Song) -> Bool {
        isSafeSameDirectorySidecar(
            path,
            for: song,
            allowedExtensions: Set(PrimuseConstants.supportedCoverExtensions),
            allowedBaseSuffixes: ["", "-cover"]
        )
    }

    nonisolated static func isSafeSameDirectorySidecar(
        _ path: String,
        for song: Song,
        allowedExtensions: Set<String>,
        allowedBaseSuffixes: [String]
    ) -> Bool {
        guard path.contains("://") == false, path.contains("/") else { return false }

        let songDir = normalizedRemotePath((song.filePath as NSString).deletingLastPathComponent)
        let sidecarDir = normalizedRemotePath((path as NSString).deletingLastPathComponent)
        guard songDir == sidecarDir else { return false }

        let songBase = ((song.filePath as NSString).lastPathComponent as NSString)
            .deletingPathExtension
            .lowercased()
        let sidecarName = (path as NSString).lastPathComponent
        let sidecarBase = (sidecarName as NSString).deletingPathExtension.lowercased()
        let sidecarExt = (sidecarName as NSString).pathExtension.lowercased()
        guard allowedExtensions.contains(sidecarExt) else { return false }

        return allowedBaseSuffixes.contains { suffix in
            sidecarBase == "\(songBase)\(suffix)"
        }
    }

    nonisolated static func normalizedRemotePath(_ path: String) -> String {
        let components = path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard components.isEmpty == false else { return "/" }
        return "/" + components.joined(separator: "/")
    }


}

extension Notification.Name {
    /// A durable credential transition has fenced the previous source scope.
    /// userInfo: ["sourceID": String]
    static let primuseSourceSecurityScopeWillChange = Notification.Name(
        "primuse.sourceSecurityScopeWillChange"
    )

    /// 一个音乐源遇到需要用户更新凭据的认证失败。
    /// userInfo: ["sourceID": String, "message": String]
    static let primuseSourceAuthFailed = Notification.Name("primuse.sourceAuthFailed")
}

/// 节流后台 connect() 的失败上报 — 多个并发预取/解码同时挂时, 不要让用户
/// 收到 N 个相同弹窗。每个 sourceID 默认 60s 内只发一次。
@MainActor
enum SourceAuthAlert {
    private static var lastReport: [String: Date] = [:]
    private static let throttle: TimeInterval = 60

    static func report(sourceID: String, message: String) {
        let now = Date()
        if let last = lastReport[sourceID], now.timeIntervalSince(last) < throttle {
            return
        }
        lastReport[sourceID] = now
        NotificationCenter.default.post(
            name: .primuseSourceAuthFailed,
            object: nil,
            userInfo: ["sourceID": sourceID, "message": message]
        )
    }

    /// 用户成功重连后调用,解除节流让下次失败立刻能弹。
    static func clear(sourceID: String) {
        lastReport[sourceID] = nil
    }
}

// MARK: - 没送到的「已播放」

/// 一次播放回报的结果。
enum ServerPlaybackReportOutcome: Sendable, Equatable {
    /// 服务器收到了。
    case delivered
    /// 这个源不报这种回报, 或者源已经删了。
    case notReported
    /// 源停用着, 先不连它。
    case waiting
    /// 没送到。
    case failed(ServerPlaybackReportFailureDisposition)
}

/// 没送到服务器的「已播放」: 断网、服务器暂时连不上或一时出错时记在这里, 回到前台、网络变了、
/// 同一个源下一次回报送到时按原来的播放时间补报, 每个源从最早听的那首开始。规则(留多久、
/// 留多少、什么时候放弃)在 `PendingServerPlaybackReportQueuePolicy`。「正在播放」从来不留。
/// 回报总开关关着时既不记也不补, 已经记下的留着。
@MainActor
final class PendingServerPlaybackReportStore {
    static let shared = PendingServerPlaybackReportStore()

    private struct Storage: Codable {
        var entries: [PendingServerPlaybackReport]
    }

    private(set) var entries: [PendingServerPlaybackReport] = []

    private let fileURL: URL?
    private weak var sourceManager: SourceManager?
    private var flushTask: Task<Void, Never>?
    private var isFlushing = false
    private var flushFollowUp = false
    /// 刚有回报送到的源。这些源上的条目还送不到, 才算这一条自己的问题(计次)。
    private var reachableSourceIDs: Set<String> = []
    /// 上一轮真正去送的时间。Mac 上切一下窗口就算回到前台, 不能每次都去撞一遍连不上的源。
    private var lastAttemptAt: Date?
    private static let writeQueue = DispatchQueue(
        label: "primuse.pendingServerPlaybackReports.write",
        qos: .utility
    )

    init(fileURL: URL? = PendingServerPlaybackReportStore.defaultFileURL(), now: Date = Date()) {
        self.fileURL = fileURL
        // 最多几百条, 读一次。
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let storage = try? JSONDecoder().decode(Storage.self, from: data) {
            entries = PendingServerPlaybackReportQueuePolicy.retained(storage.entries, now: now)
        }
    }

    nonisolated static func defaultFileURL() -> URL {
        FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("pending-server-playback-reports.json")
    }

    /// 启动时接上; 上次没补完的等启动忙完再送。
    func attach(sourceManager: SourceManager) {
        self.sourceManager = sourceManager
        scheduleFlush(reason: "launch", after: .seconds(20))
    }

    func record(_ report: PendingServerPlaybackReport, now: Date = Date()) {
        guard ScrobbleSettingsStore.shared.reportPlaybackToServer else { return }
        entries = PendingServerPlaybackReportQueuePolicy.adding(report, to: entries, now: now)
        // 马上落盘: 这一条可能是进程被系统收掉前最后一件事。
        writeNow()
        plog("Server playback report kept for retry source=\(report.sourceID.prefix(8)) song=\(report.songID.prefix(8)) pending=\(entries.count)")
    }

    /// 回到前台、网络变了、`reachableSourceID` 刚有一次回报送到时调用。`minimumInterval`:
    /// 上一轮在这么久以内送过就不再来(只给回到前台这种弱信号用)。
    func scheduleFlush(
        reason: String,
        reachableSourceID: String? = nil,
        after delay: Duration = .seconds(2),
        minimumInterval: TimeInterval = 0
    ) {
        if let reachableSourceID { reachableSourceIDs.insert(reachableSourceID) }
        guard !entries.isEmpty else {
            reachableSourceIDs.removeAll()
            return
        }
        if minimumInterval > 0, let lastAttemptAt,
           Date().timeIntervalSince(lastAttemptAt) < minimumInterval {
            return
        }
        guard !isFlushing else {
            flushFollowUp = true
            return
        }
        // 已经排着的那一次照常跑, 不往后推: 连着来的触发不能让它一直等。
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.flush(reason: reason)
        }
    }

    private func flush(reason: String) async {
        flushTask = nil
        guard !isFlushing, let sourceManager else { return }
        // 总开关关着时不补, 条目留着。
        guard ScrobbleSettingsStore.shared.reportPlaybackToServer else { return }
        // 确定没有网时不白跑一趟; 网络一变还会再来。
        guard NetworkMonitor.shared.allowsAutomaticInternetRequests else { return }
        let retained = PendingServerPlaybackReportQueuePolicy.retained(entries, now: Date())
        if retained != entries {
            entries = retained
            writeNow()
        }
        guard !entries.isEmpty else {
            reachableSourceIDs.removeAll()
            return
        }
        isFlushing = true
        lastAttemptAt = Date()
        var reachable = reachableSourceIDs
        reachableSourceIDs.removeAll()
        var delivered = 0
        var dropped = 0
        sourceLoop: for batch in PendingServerPlaybackReportQueuePolicy.deliveryPlan(entries) {
            for report in batch.reports {
                guard ScrobbleSettingsStore.shared.reportPlaybackToServer else { break sourceLoop }
                guard entries.contains(where: { $0.id == report.id }) else { continue }
                let outcome = await sourceManager.deliverPendingServerPlaybackReport(report)
                switch outcome {
                case .delivered:
                    remove(report.id)
                    delivered += 1
                    reachable.insert(batch.sourceID)
                case .notReported, .failed(.drop):
                    // 源删了, 或者服务器明确不收这一条: 丢掉, 接着送这个源的下一条。
                    remove(report.id)
                    dropped += 1
                case .waiting:
                    continue sourceLoop
                case .failed(.retryLater):
                    if let updated = PendingServerPlaybackReportQueuePolicy.afterFailure(
                        report,
                        disposition: .retryLater,
                        sourceReachable: reachable.contains(batch.sourceID)
                    ) {
                        replace(updated)
                    } else {
                        remove(report.id)
                        dropped += 1
                    }
                    // 这个源这会儿送不到: 剩下的等下次, 不一条条去撞。
                    continue sourceLoop
                }
            }
        }
        writeNow()
        isFlushing = false
        plog("Server playback report retry reason=\(reason) delivered=\(delivered) dropped=\(dropped) remaining=\(entries.count)")
        if flushFollowUp {
            flushFollowUp = false
            scheduleFlush(reason: "follow-up", after: .seconds(5))
        }
    }

    private func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
    }

    private func replace(_ report: PendingServerPlaybackReport) {
        guard let index = entries.firstIndex(where: { $0.id == report.id }) else { return }
        entries[index] = report
    }

    private func writeNow() {
        guard let fileURL else { return }
        let storage = Storage(entries: entries)
        Self.writeQueue.async {
            if storage.entries.isEmpty {
                try? FileManager.default.removeItem(at: fileURL)
                return
            }
            guard let data = try? JSONEncoder().encode(storage) else { return }
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// 等排队的写盘做完, 给测试用。
    func flushPendingWrite() {
        Self.writeQueue.sync {}
    }
}
