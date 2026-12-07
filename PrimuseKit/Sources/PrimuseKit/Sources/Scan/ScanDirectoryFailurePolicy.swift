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
