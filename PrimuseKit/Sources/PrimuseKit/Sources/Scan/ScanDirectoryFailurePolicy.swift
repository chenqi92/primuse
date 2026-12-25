import Foundation

public enum ScanDirectoryFailureDisposition: Equatable, Sendable {
    case retainForResume
    case discardMissingChild
    case failMissingRoot
}

/// A selected root disappearing requires user action. A child remembered by
/// an older checkpoint can simply be dropped from that queue, while unknown
/// or transient failures remain resumable.
public enum ScanDirectoryFailurePolicy {
    public static func disposition(
        isMissingPath: Bool,
        isSelectedRoot: Bool
    ) -> ScanDirectoryFailureDisposition {
        guard isMissingPath else { return .retainForResume }
        return isSelectedRoot ? .failMissingRoot : .discardMissingChild
    }
}

/// 扫描遇到列不出来的子文件夹时怎么办：选中的根本身读不了照旧算这次扫描失败（什么都不删、留着下次续扫）；
/// 根下面的某个文件夹读不了就跳过它、记下来，接着往下扫，扫描能扫完（「完成，有跳过」），它下面已经在曲库里的不删。
public enum ScanUnreadableDirectoryPolicy {
    public static func skips(isUnreadable: Bool, isSelectedRoot: Bool) -> Bool {
        isUnreadable && !isSelectedRoot
    }
}

/// 扫描途中隔一会儿再问多半就好的错误：网络一时不通，或者服务器没答上来、由前面那一层（反向代理、CDN、隧道）代答了
/// 408、502、503、504 或 Cloudflare 的 52x。一页超时到 App 这里常常就是 504，和网络超时是同一回事。
/// 服务器自己答的 500 不算，再问也一样；写明了要等多久的按限流办，不在这里。
public enum ScanTemporaryFailurePolicy {
    public static func isTemporary(_ error: any Error) -> Bool {
        SourceNetworkFailurePolicy.isNetworkFailure(error) || unansweredStatus(of: error) != nil
    }

    /// 服务器没答上来时前面那一层代答的状态码；别的错误答 nil。
    public static func unansweredStatus(of error: any Error) -> Int? {
        let status: Int
        switch error {
        case let failure as HTTPResponseFailure:
            guard !failure.isRateLimitFailure else { return nil }
            status = failure.statusCode
        case AudiobookshelfServiceError.badServerResponse(let code): status = code
        case SongloftServiceError.badServerResponse(let code): status = code
        case TingReaderServiceError.badServerResponse(let code): status = code
        case DaoLiYuServiceError.badServerResponse(let code): status = code
        case FnMusicServiceError.badServerResponse(let code): status = code
        case SynologyAudioStationError.badServerResponse(let code): status = code
        case OpenListServiceError.badHTTPStatus(let code): status = code
        default: return nil
        }
        return isUnanswered(statusCode: status) ? status : nil
    }

    public static func isUnanswered(statusCode: Int) -> Bool {
        statusCode == 408 || SourceRouteFailoverPolicy.isGatewayOrOriginFailure(statusCode: statusCode)
    }

    /// 等到时限也没有回答的那几个（408、504、524），其余是当时就连不上它。
    public static func isTimeout(statusCode: Int) -> Bool { [408, 504, 524].contains(statusCode) }
}

/// 扫描途中的一次请求（列一个文件夹、翻服务器目录的一页、问改动、读 CUE）因为网络一时不通没成：隔一会儿再发，
/// 一次比一次隔得久，次数有限。文件夹走查照同一份间隔一趟趟补列（见 `ScanDirectoryRetryLedger`）。
public enum ScanRequestRetryPolicy {
    /// 第 1、2、3 次没成之后各隔多久再发。加起来二十多秒：从 Wi‑Fi 换到蜂窝、信号断一下都等得过去。
    public static let pauses: [TimeInterval] = [2, 6, 15]

    /// 已经没成 `failures` 次，隔多久再发；nil 是不再发了。
    public static func pause(
        afterFailures failures: Int, pauses: [TimeInterval] = ScanRequestRetryPolicy.pauses
    ) -> TimeInterval? {
        failures >= 1 && failures <= pauses.count ? pauses[failures - 1] : nil
    }

    /// 服务器目录一页接一页翻、停下就得从第一页重来的那种走查用的间隔。第一次就没成的不等：多半是这条线路不通，
    /// 让外面换一条去试；已经读到一些了才隔一会儿再要这一页。
    public static func pausesWithinWalk(hasReadSome: Bool) -> [TimeInterval] { hasReadSome ? pauses : [] }

    /// 发一次请求；没成的按 `pauses` 隔一会儿再发。次数用完、取消了、不是一时的错误，都原样抛出。
    /// 只用在重复发也不会改动服务器的请求上。
    /// - Parameters:
    ///   - isTemporary: 隔一会儿再发多半就好的那类错误。
    ///   - willAskAgain: 每次等之前叫一次：已经没成几次、要等多久、这次的错误。
    public static func asking<Value>(
        pauses: [TimeInterval] = ScanRequestRetryPolicy.pauses,
        isTemporary: (any Error) -> Bool = { ScanTemporaryFailurePolicy.isTemporary($0) },
        willAskAgain: (Int, TimeInterval, any Error) -> Void = { _, _, _ in },
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> Value
    ) async throws -> Value {
        var failures = 0
        while true {
            do {
                return try await operation()
            } catch {
                failures += 1
                guard !Task.isCancelled, isTemporary(error),
                      let wait = Self.pause(afterFailures: failures, pauses: pauses) else { throw error }
                willAskAgain(failures, wait, error)
                try await Task.sleep(for: .seconds(wait))
            }
        }
    }
}

/// 走查里因为网络一时不通没列出来的文件夹：先放一边接着列别的，能列的都列过了歇一会儿再列它们，一趟比一趟歇得久。
/// 云盘上并着发的几条列目录请求常常一起超时，别的文件夹照常；一次没成就按没扫完收尾，整轮就停下了。
///
/// 每个文件夹补列的次数有限。整个源都不应答时（同时列的几个都没列出来、中间一个也没成）剩下的文件夹先不列，免得网络断了
/// 还把它们一个个撞一遍；歇过之后先列一个探路，成了再接着列。歇过几次还是一个都列不出来，这一轮停下，没列的留给续扫。
public struct ScanDirectoryRetryLedger: Sendable {
    /// 退到一次列一个以后，每连着列成这么多个加回一个。
    static let listingsBeforeOneMore = 4

    private let pauses: [TimeInterval]
    /// 这一轮列成过文件夹、后来源才不应答的，`pauses` 用完之后再照这个接着等。没有别处会来续扫的走查才给（Apple TV）。
    private let longerPauses: [TimeInterval]
    private let mostAtOnce: Int
    /// 现在同时列几个。有一个没等到回答就退到一次一个：几个大文件夹挤在一条慢线路上，哪一个都收不完，单独列就收得完。
    /// 列得顺了再一个个加回来，网络只是抖了一下的不会一直慢下去。
    public private(set) var listingsAtOnce: Int
    private var listedInARow = 0
    private var failures: [String: Int] = [:]
    /// 这一趟没列出来、等下一趟的。
    private var waiting: Set<String> = []
    private var hasListedAny = false
    private var failuresSinceListing = 0
    private var pausesSinceListing = 0

    /// - Parameter listingsAtOnce: 最多同时列几个文件夹。
    public init(
        listingsAtOnce: Int = 1, pauses: [TimeInterval] = ScanRequestRetryPolicy.pauses, longerPauses: [TimeInterval] = []
    ) {
        self.pauses = pauses
        self.longerPauses = longerPauses
        mostAtOnce = max(1, listingsAtOnce)
        self.listingsAtOnce = mostAtOnce
    }

    private var schedule: [TimeInterval] { hasListedAny ? pauses + longerPauses : pauses }

    /// 源不应答了：同时列的几个都没成。歇过一次以后还没列成过，再有一个没成就够了，不必又等上好几个。
    private var isSilent: Bool {
        failuresSinceListing >= (pausesSinceListing > 0 ? 1 : max(2, mostAtOnce))
    }

    /// 列成了一个文件夹。
    public mutating func noteListed() {
        hasListedAny = true
        failuresSinceListing = 0
        pausesSinceListing = 0
        guard listingsAtOnce < mostAtOnce else { return }
        listedInARow += 1
        if listedInARow >= Self.listingsBeforeOneMore {
            listedInARow = 0
            listingsAtOnce += 1
        }
    }

    /// 这个文件夹没列出来：答 true 就先放一边，下一趟再列，这时还不算失败。`isTemporary`：再试一次多半就好的那类错误。
    public mutating func postpones(_ directory: String, isTemporary: Bool) -> Bool {
        guard isTemporary else { return false }
        listingsAtOnce = 1
        listedInARow = 0
        failuresSinceListing += 1
        let count = failures[directory, default: 0] + 1
        failures[directory] = count
        guard count <= schedule.count else { return false }
        waiting.insert(directory)
        return true
    }

    /// 这个文件夹现在能不能列：刚没列出来的等下一趟，源不应答了就都先不列。
    public func admits(_ directory: String) -> Bool { !isSilent && !waiting.contains(directory) }

    /// 有文件夹在等下一趟，或者源不应答了。
    public var isHolding: Bool { !waiting.isEmpty || isSilent }

    /// 能列的都列过了：歇这么久开始下一趟。答 nil 时歇够了次数、源一直不应答，这一轮停下。
    public mutating func nextRound() -> TimeInterval? {
        let steps = schedule
        guard pausesSinceListing < steps.count else { return nil }
        let pause = steps[pausesSinceListing]
        pausesSinceListing += 1
        failuresSinceListing = 0
        waiting.removeAll()
        return pause
    }
}
