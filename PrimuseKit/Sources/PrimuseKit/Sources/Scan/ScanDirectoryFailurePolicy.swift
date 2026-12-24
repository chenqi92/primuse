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

/// 走查里因为网络一时不通没列出来的文件夹：先挪到这一轮的最后再列一次，第二次还不行才算没列到、留给下次续扫。
/// 云盘上并着发的几条列目录请求偶尔一起超时，别的文件夹照常；不补这一次，整轮就按没扫完收尾，要等几分钟后的续扫。
///
/// 每个文件夹一轮只多列一次。这一轮一个文件夹都还没列出来时不挪（整个源连不上）；上次列成之后已经连着挪了
/// `maximumConsecutivePostponements` 个也不再挪，网络真断了不会把剩下的文件夹全部重撞一遍。
public struct ScanDirectoryRetryLedger: Sendable {
    /// 并行列目录最多 8 路，它们一起超时时都补得上。
    public static let maximumConsecutivePostponements = 8

    private var postponed: Set<String> = []
    private var hasListedAny = false
    private var postponementsSinceListing = 0

    public init() {}

    /// 列成了一个文件夹。
    public mutating func noteListed() {
        hasListedAny = true
        postponementsSinceListing = 0
    }

    /// 这个文件夹没列出来：答 true 就把它放到最后再列一次，这时还不算失败。
    public mutating func postpones(_ directory: String, isNetworkFailure: Bool) -> Bool {
        guard isNetworkFailure, hasListedAny,
              postponementsSinceListing < Self.maximumConsecutivePostponements,
              postponed.insert(directory).inserted else { return false }
        postponementsSinceListing += 1
        return true
    }
}
