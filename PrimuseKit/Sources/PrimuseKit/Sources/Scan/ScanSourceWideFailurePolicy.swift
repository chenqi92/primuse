import Foundation

/// 扫描时遇到的、整个源都一样的问题：换一个文件夹再试，答案也不会变。
/// 各协议的错误由 App 一侧对应过来（`ConnectorScanner.sourceWideFailure`），这里只管遇到之后怎么办。
public enum ScanSourceWideFailure: Equatable, Sendable {
    /// 登录失效：账号密码被拒、令牌过期又换不到新的、没有登录。
    case signInRejected
    /// 这台设备此刻读不出凭据（钥匙串在首次解锁前、凭据项损坏）。
    case credentialUnavailable
    /// 这个账号对整个网盘都没有访问权限（单个文件夹没有读权限不算，那是跳过那个文件夹）。
    case accountAccessDenied
    /// 服务器说请求太频繁，连接器自己等过之后还是被拒。
    case rateLimited
    /// 网盘账号的下载流量用完：只拒绝发下载链接，列目录照常。
    case downloadQuotaExhausted
}

/// 遇到整个源都一样的问题时，这一轮扫描怎么继续。
/// 列目录被拒就停下整次走查：已经在曲库里的歌一首不动，没走到的文件夹留给「继续扫描」，不再逐个文件夹去撞同一个错误；
/// 只是读文件内容被拒（下载流量用完），文件列表照常收录，这一轮剩下的读文件内容的请求都不再发，等下次扫描再补。
public enum ScanSourceWideFailurePolicy {
    public enum Phase: Equatable, Sendable {
        /// 列一个文件夹（包括为它读 CUE、ISO 之类、读失败后整个文件夹算失败的情形）。
        case listing
        /// 为一个文件读内容（CUE、ISO、STRM 的几个字节）。
        case fileRead
    }

    public enum Action: Equatable, Sendable {
        /// 只是这个文件夹或文件的事：记下它，接着扫别的。
        case continueScan
        /// 停下这一轮的走查；没走到的文件夹留到「继续扫描」，已有的歌不删、不标缺失。
        case stopWalk
        /// 文件夹照常列，这一轮剩下的读文件内容的请求不再发。
        case stopRemoteReads
    }

    public static func action(for failure: ScanSourceWideFailure?, during phase: Phase) -> Action {
        guard let failure else { return .continueScan }
        switch (failure, phase) {
        case (.downloadQuotaExhausted, .fileRead):
            return .stopRemoteReads
        case (.downloadQuotaExhausted, .listing),
             (.signInRejected, _), (.credentialUnavailable, _), (.accountAccessDenied, _), (.rateLimited, _):
            return .stopWalk
        }
    }
}
