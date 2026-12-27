import Foundation
import PrimuseKit
import SFTPKit

enum SourceFileMutationError: Error, LocalizedError, Sendable, Equatable {
    case permissionDenied
    case readOnly
    /// FTP can reject a write without distinguishing missing paths from ACLs.
    case writeRejected(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied: String(localized: "source_mutation_permission_denied", defaultValue: "Permission to modify source files was denied.")
        case .readOnly: String(localized: "source_mutation_read_only", defaultValue: "This source does not allow file changes.")
        case .writeRejected(let message): message
        }
    }
}

/// 音乐服务器拒绝删歌：重试改变不了，要在服务器上改设置、换账号或升级服务端。
/// 说明按服务器写清楚该去哪儿开；失败页据 `deletionFailureReason` 给出「仅从本设备移除」。
enum MusicServerDeletionError: Error, LocalizedError, Sendable, Equatable {
    /// 账号没有删除权限：Jellyfin / Emby 的「允许删除媒体」、Plex 的「允许删除媒体」服务器设置、
    /// Audiobookshelf 的「可删除」、飞牛音乐只许管理员。
    case notPermitted(MusicSourceType)
    /// 服务端这个版本没有删除接口（飞牛音乐 1.1 之前没有「文件夹」页）。
    case unsupportedServer(MusicSourceType)

    var errorDescription: String? {
        switch self {
        case .notPermitted(.jellyfin): String(localized: "server_delete_denied_jellyfin")
        case .notPermitted(.emby): String(localized: "server_delete_denied_emby")
        case .notPermitted(.plex): String(localized: "server_delete_denied_plex")
        case .notPermitted(.audiobookshelf): String(localized: "server_delete_denied_audiobookshelf")
        case .notPermitted(.fnMusic): String(localized: "server_delete_denied_fnmusic")
        case .notPermitted: String(localized: "server_delete_denied_generic")
        case .unsupportedServer: String(localized: "server_delete_unsupported_fnmusic")
        }
    }

    var deletionFailureReason: SourceFileDeletionFailureReason {
        switch self {
        case .notPermitted: .permissionDenied
        case .unsupportedServer: .readOnly
        }
    }
}

/// Protocol support is not account authorization. Classify typed failures only;
/// never infer permissions from localized error strings or a failed read.
enum MetadataWriteFailurePolicy {
    static func denial(_ error: any Error, depth: Int = 0) -> SourceFileMutationError? {
        guard !OperationCancellationPolicy.isCancellation(error) else { return nil }
        switch error {
        case SourceFileMutationError.permissionDenied: return .permissionDenied
        case SourceFileMutationError.readOnly: return .readOnly
        case EmbeddedMetadataCoordinatedWritebackError.accessDenied(_, _, let reason): return reason
        case CloudDriveError.permissionDenied(let permission):
            if case .fileWrite = permission { return .permissionDenied }
            return nil
        case let status as SFTPStatusError where status.code == .permissionDenied:
            return .permissionDenied
        case let unreadable as RemoteLocationUnreadableError where unreadable.reason == .accessDenied:
            return .permissionDenied
        case SynologyError.fileOperationError(let code, _):
            if code == 105 || code == 407 { return .permissionDenied }
            if code == 411 { return .readOnly }
        default: break
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            if ns.code == Int(EACCES) || ns.code == Int(EPERM) { return .permissionDenied }
            if ns.code == Int(EROFS) { return .readOnly }
        }
        if ns.domain == NSCocoaErrorDomain {
            if ns.code == NSFileWriteNoPermissionError { return .permissionDenied }
            if ns.code == NSFileWriteVolumeReadOnlyError { return .readOnly }
        }
        if depth < 8, let underlying = ns.userInfo[NSUnderlyingErrorKey] as? any Error {
            return denial(underlying, depth: depth + 1)
        }
        return nil
    }

    static func stopsSourceWrites(_ error: any Error) -> Bool {
        if denial(error) != nil || needsSignIn(error) { return true }
        switch error {
        case SourceFileMutationError.writeRejected, CloudDriveError.permissionDenied: return true
        default: return false
        }
    }

    /// 登录失效:这个源上的每个文件都一样,重新登录之前不必再试。
    static func needsSignIn(_ error: any Error) -> Bool {
        switch error {
        case SourceError.authenticationFailed, SourceError.credentialUnavailable,
             CloudDriveError.notAuthenticated, CloudDriveError.tokenExpired,
             CloudDriveError.tokenRefreshFailed, SynologyError.notLoggedIn:
            return true
        default: return false
        }
    }

    static func allowsLocalSave(_ error: any Error, depth: Int = 0) -> Bool {
        guard !OperationCancellationPolicy.isCancellation(error) else { return false }
        // A denied verification read can follow a committed replacement. It
        // must not turn an uncertain remote outcome into a successful save.
        if case EmbeddedMetadataCoordinatedWritebackError.accessDenied(_, let stage, _) = error {
            return stage == .replace
        }
        if case CloudDriveError.permissionDenied(let permission) = error {
            if case .fileWrite = permission { return true }
            return false
        }
        if depth < 8, let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? any Error {
            return allowsLocalSave(underlying, depth: depth + 1)
        }
        return denial(error) != nil
    }

    static var localSaveNotice: String {
        String(localized: "metadata_writeback_local_only_notice",
               defaultValue: "The source refused write access. Your changes were saved only in Primuse; the source file was not updated.")
    }

    /// A failure that may well not happen again a moment later: a timeout, a
    /// dropped or refused connection, a server error. A refusal, a sign-in
    /// problem, a missing file or a conflict is not one — trying again gives
    /// the same answer.
    static func isTransient(_ error: any Error, depth: Int = 0) -> Bool {
        guard !OperationCancellationPolicy.isCancellation(error) else { return false }
        if denial(error) != nil || stopsSourceWrites(error) { return false }
        if RemoteDirectoryTransportErrorPolicy.isRetryable(error) { return true }
        switch error {
        case let ftp as FTPClientError:
            switch ftp {
            case .timedOut, .connectionClosed, .connectionFailed, .dataConnectionFailed: return true
            case .replyFailure(_, let code, _): return code == 421 || code == 425 || code == 426
            case .activeModeUnavailable, .invalidReply, .cancelled: return false
            }
        case let failure as HTTPResponseFailure:
            return failure.isRateLimitFailure
                || failure.isRetryable == true
                || CloudHTTPRetryPolicy.shouldRetry(statusCode: failure.statusCode)
        case CloudDriveError.apiError(let status, _):
            return CloudHTTPRetryPolicy.shouldRetry(statusCode: status)
        default:
            break
        }
        if depth < 8, let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? any Error {
            return isTransient(underlying, depth: depth + 1)
        }
        return false
    }
}

/// 一次「已播放」回报没送到:断网、连不上、超时、服务器一时出错的留着补报;认证被拒、
/// 这首在服务器上对不上号、服务器不认这个请求的,再送也一样,丢掉。
enum ServerPlaybackReportFailureClassifier {
    static func disposition(of error: any Error, depth: Int = 0) -> ServerPlaybackReportFailureDisposition {
        // 源改了配置、连接器被换下时请求会被取消:服务器没收到,下次再送。
        if error is CancellationError { return .retryLater }
        switch error {
        case let report as ServerPlaybackReportError:
            switch report {
            case .invalidSongReference, .rejected:
                return .drop
            case .connectorUnavailable, .serverFailure:
                return .retryLater
            case .httpStatus(let status):
                return ServerPlaybackReportFailurePolicy.disposition(httpStatus: status)
            }
        case let failure as HTTPResponseFailure:
            return ServerPlaybackReportFailurePolicy.disposition(httpStatus: failure.statusCode)
        case let songloft as SongloftServiceError:
            if case .badServerResponse(let status) = songloft {
                return ServerPlaybackReportFailurePolicy.disposition(httpStatus: status)
            }
            return .drop
        case let daoliyu as DaoLiYuServiceError:
            // 1.0.4 以前的道理鱼没有播放记录接口,回 404,照样丢掉。
            if case .badServerResponse(let status) = daoliyu {
                return ServerPlaybackReportFailurePolicy.disposition(httpStatus: status)
            }
            return .drop
        case is SourceConnectionTerminalError:
            return .drop
        case let source as SourceError:
            switch source {
            case .authenticationFailed, .pathNotFound, .fileNotFound:
                return .drop
            case .credentialUnavailable, .connectionFailed, .timeout:
                // 凭据一时读不出(设备锁着)、连不上、没有可用线路。
                return .retryLater
            }
        default:
            break
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return ServerPlaybackReportFailurePolicy.disposition(urlErrorCode: nsError.code)
        }
        if MetadataWriteFailurePolicy.isTransient(error) { return .retryLater }
        if depth < 8, let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
            return disposition(of: underlying, depth: depth + 1)
        }
        return .drop
    }
}

/// Sources that refused to have a file rewritten, and when. A batch edit says
/// before it starts that these changes may stay in Primuse again; the next
/// write that goes through forgets the refusal.
@MainActor
enum SourceWriteRefusalMemory {
    private static let defaultsKey = "metadataWriteback.refusedSources.v1"
    /// Older refusals say little about the source today.
    static let relevance: TimeInterval = 30 * 24 * 60 * 60

    static func recordRefusal(sourceID: String, at date: Date = Date(), defaults: UserDefaults = .standard) {
        var stored = load(defaults: defaults)
        stored[sourceID] = date.timeIntervalSince1970
        defaults.set(stored, forKey: defaultsKey)
    }

    static func recordWrite(sourceID: String, defaults: UserDefaults = .standard) {
        var stored = load(defaults: defaults)
        guard stored.removeValue(forKey: sourceID) != nil else { return }
        defaults.set(stored, forKey: defaultsKey)
    }

    /// The sources among these that refused a write recently.
    static func recentlyRefused(
        among sourceIDs: Set<String>,
        now: Date = Date(),
        defaults: UserDefaults = .standard
    ) -> Set<String> {
        let stored = load(defaults: defaults)
        return sourceIDs.filter { id in
            guard let seconds = stored[id] else { return false }
            return now.timeIntervalSince1970 - seconds < relevance
        }
    }

    private static func load(defaults: UserDefaults) -> [String: Double] {
        defaults.dictionary(forKey: defaultsKey) as? [String: Double] ?? [:]
    }
}

enum SourceError: Error, LocalizedError, Sendable {
    case pathNotFound(String)
    case fileNotFound(String)
    case connectionFailed(String)
    case credentialUnavailable(String)
    case authenticationFailed
    case timeout

    var errorDescription: String? {
        switch self {
        case .pathNotFound(let path):
            return String(format: String(localized: "error_path_not_found %@"), path)
        case .fileNotFound(let path):
            return String(format: String(localized: "error_file_not_found %@"), path)
        case .connectionFailed(let message):
            return String(format: String(localized: "error_connection_failed %@"), message)
        case .credentialUnavailable(let msg): return msg
        case .authenticationFailed:
            return String(localized: "error_authentication_failed")
        case .timeout:
            return String(localized: "error_connection_timeout")
        }
    }
}

/// A route reached the service but cannot proceed without user action (for
/// example a rejected password, account lock or required password change).
/// Adaptive routing must not repeat that login against every saved endpoint.
struct SourceConnectionTerminalError: Error, LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

/// 连接是好的，是这个位置读不了。扫描遇到它跳过这个文件夹接着往下走，不当成连接断了、也不当成文件夹没了去删东西；
/// 选中的根本身读不了照旧算这次扫描失败（见 `ScanUnreadableDirectoryPolicy`）。
struct RemoteLocationUnreadableError: Error, LocalizedError, Sendable {
    enum Reason: Sendable, Equatable {
        /// SMB 答了一个空回执、换一个新会话再问还是空回执（见 `SMBLocationFailurePolicy`）。
        case emptyReply
        /// 账号登录是好的，就是没有这个文件夹的读权限（Windows 的 System Volume Information、别人的私人文件夹……）。
        case accessDenied
        /// OpenList 的文件夹（或它的上级）设了密码，没存密码或存的不对。选目录页据此弹密码框。
        case passwordRequired
    }

    let path: String
    let operation: String
    var reason: Reason = .emptyReply

    var errorDescription: String? {
        switch reason {
        case .emptyReply:
            String(
                format: String(localized: "error_connection_failed %@"),
                "SMB: \(String(localized: "source_diag_advice_invalid_response"))"
            )
        case .accessDenied:
            String(localized: "auth_permission_denied")
        case .passwordRequired:
            String(localized: "openlist_folder_password_required")
        }
    }
}

extension RemoteLocationUnreadableError {
    /// 列这个文件夹时服务器答「没有权限」。
    static func accessDenied(_ path: String) -> Self {
        Self(path: path, operation: "list", reason: .accessDenied)
    }

    /// 列一个文件夹时底层给的 POSIX / Cocoa 错误（SMB、NFS 的库，本地文件夹）换成扫描认得的说法：没有读权限是这个文件夹
    /// 读不了（扫描跳过它、留着它下面已有的歌），没有这个文件夹是 `SourceError.pathNotFound`（扫描中途被删的子文件夹照常丢掉）。
    /// 别的错误答 nil，由调用方照原来的办法处理。
    static func listingFailure(_ error: Error, path: String) -> Error? {
        let ns = error as NSError
        switch (ns.domain, ns.code) {
        case (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)),
             (NSCocoaErrorDomain, NSFileReadNoPermissionError):
            return accessDenied(path)
        case (NSPOSIXErrorDomain, Int(ENOENT)),
             (NSCocoaErrorDomain, NSFileReadNoSuchFileError), (NSCocoaErrorDomain, NSFileNoSuchFileError):
            return SourceError.pathNotFound(path)
        default:
            return nil
        }
    }
}

/// 扫描列一个文件夹失败了，是哪一类。iPhone、Mac 的 `ConnectorScanner` 和电视的扫描共用这一份判断。
enum ScanDirectoryFailureKind {
    /// 文件夹没了：扫描中途被删、断点里记着的已经挪走。选中的根以外的照常丢掉。
    static func isMissingPath(_ error: Error) -> Bool {
        switch error {
        case CloudDriveError.fileNotFound,
             SourceError.pathNotFound,
             SourceError.fileNotFound:
            return true
        default:
            return false
        }
    }

    /// 文件夹读不了（没有读权限、SMB 空回执）：选中的根以外的跳过，它下面已有的歌留着。
    static func isUnreadable(_ error: Error) -> Bool {
        error is RemoteLocationUnreadableError
    }

    /// 网络一时不通：超时、断线、连不上。服务器明确答复的错误不算。
    static func isNetworkFailure(_ error: Error) -> Bool {
        if case SourceError.timeout = error { return true }
        // 内网的明文连接由 App 自己收发，对方半路断开时抛的不是 `URLError`。
        return SourceNetworkFailurePolicy.isNetworkFailure(error) || PlainHTTPClient.isInterruptedExchange(error)
    }

    /// 隔一会儿再试多半就好的（见 `ScanRequestRetryPolicy`、`ScanDirectoryRetryLedger`）：网络一时不通；服务器没答上来，由前面的
    /// 反向代理代答了 504 这类；云盘接口临时出错（5xx、自己写明可以重试的业务码）；请求太多、这一次没排上。
    /// 服务器自己答的 500 不算；被限流也不算，要等服务器说的那么久。
    static func isWorthAnotherTry(_ error: Error) -> Bool {
        if isNetworkFailure(error) || error is RequestExecutor.AdmissionError || unansweredStatus(of: error) != nil { return true }
        guard let failure = error as? HTTPResponseFailure else { return false }
        return failure.isRetryable == true && !failure.isRateLimitFailure
    }

    /// 服务器没答上来时前面那一层代答的状态码（见 `ScanTemporaryFailurePolicy`）；别的错误答 nil。
    static func unansweredStatus(of error: Error) -> Int? {
        guard let failure = error as? RemoteDirectoryHTTPStatusError else { return ScanTemporaryFailurePolicy.unansweredStatus(of: error) }
        return !failure.isRateLimited && ScanTemporaryFailurePolicy.isUnanswered(statusCode: failure.statusCode) ? failure.statusCode : nil
    }
}

/// 扫描停在过一会儿多半自己会好的错误上时的原因：日志里写 `rawValue`，界面上写几个字。
enum ScanPauseReason: String, Sendable {
    case rateLimited
    case timeout
    case network
    /// 服务器答了，但出了错（5xx），或者前面的反向代理连不上它（502 这类）。
    case server
    /// 排不上队：前面的请求都还没回来。
    case queue
    case other

    init(_ error: any Error) {
        if let status = ScanDirectoryFailureKind.unansweredStatus(of: error) {
            self = ScanTemporaryFailurePolicy.isTimeout(statusCode: status) ? .timeout : .server
        } else if let failure = error as? HTTPResponseFailure {
            self = failure.isRateLimitFailure ? .rateLimited : .server
        } else if case CloudDriveError.rateLimited = error {
            self = .rateLimited
        } else if (error as? RemoteDirectoryHTTPStatusError)?.isRateLimited == true {
            self = .rateLimited
        } else if error is RequestExecutor.AdmissionError {
            self = .queue
        } else if case SourceError.timeout = error {
            self = .timeout
        } else if (error as NSError).domain == NSURLErrorDomain, (error as NSError).code == URLError.timedOut.rawValue {
            self = .timeout
        } else if error is FnConnectError || ScanDirectoryFailureKind.isNetworkFailure(error) {
            self = .network
        } else {
            self = .other
        }
    }

    var text: String {
        switch self {
        case .rateLimited: String(localized: "source_diag_advice_rate_title")
        case .timeout, .queue: String(localized: "source_diag_advice_timeout_title")
        case .network: String(localized: "source_diag_advice_network_title")
        case .server, .other: String(localized: "source_diag_advice_server_title")
        }
    }
}

/// Text for a source failure shown to the listener. A `URLError` built in code
/// (a timeout race, for example) carries no localized description, and
/// Foundation then renders it as "NSURLErrorDomain error -1001".
enum SourceErrorPresentation {
    static func userFacingDescription(_ error: any Error) -> String {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return error.localizedDescription }
        if let described = nsError.userInfo[NSLocalizedDescriptionKey] as? String,
           !described.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return described
        }
        switch URLError.Code(rawValue: nsError.code) {
        case .timedOut:
            return String(localized: "error_connection_timeout")
        default:
            return String(localized: "playback_error_connection")
        }
    }
}

/// 请服务器替一首歌找相似歌曲时，它到底答了没有。没等到答复不能说成「没有相似歌曲」：隔一会儿再问多半就有。
enum SimilarSongsReply {
    /// 没有等到服务器的答复。只有真收到了它的答复（拒绝登录、没有这个接口、一份读不懂的正文）才不算。
    /// 各连接器把「没有能走的线路」「握手没成」和别的连接问题报成 `SourceError.connectionFailed`、`.timeout`；
    /// 服务器自己在正文里说「不行」的，连接器当场就认了（`SubsonicSource.fetchSimilarSongIDs`），不会走到这里。
    static func gotNoAnswer(_ error: any Error) -> Bool {
        switch error {
        case SourceError.authenticationFailed, SourceError.pathNotFound, SourceError.fileNotFound:
            return false
        case is SourceConnectionTerminalError, is SubsonicHTTPStatusError:
            return false
        default:
            return SlowAnswerPolicy.gotNoAnswer(error)
        }
    }

    /// 连上了、没等到答复就断了：马上再问一次多半就有。公网明文地址走的是裸连接，断开时报的不是 `URLError`。
    static func deservesAnotherTry(_ error: any Error) -> Bool {
        SlowAnswerPolicy.deservesAnotherTry(error) || PlainHTTPClient.isInterruptedExchange(error)
    }
}
