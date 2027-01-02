import CryptoKit
import Foundation

/// 日志里描述一个远端位置用的脱敏特征：只记层数、最后一段多长、有没有非 ASCII 字符、是否以空格或点结尾，
/// 再加一个稳定的短哈希（同一个位置每次都一样，换一个位置就不一样），不带路径里的任何文字。
public enum RemoteLocationFingerprint {
    public static func describe(_ path: String) -> String {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        let last = components.last.map(String.init) ?? ""
        var parts = ["depth=\(components.count)", "last=\(last.count)ch"]
        if path.unicodeScalars.contains(where: { !$0.isASCII }) { parts.append("nonASCII") }
        if components.contains(where: { $0.last == " " }) { parts.append("trailingSpace") }
        if components.contains(where: { $0.last == "." }) { parts.append("trailingDot") }
        if last.hasPrefix(".") { parts.append("hidden") }
        parts.append("id=\(key(path))")
        return parts.joined(separator: " ")
    }

    /// 稳定的短键：同一个位置（大小写、首尾斜杠不同也算同一个）算出来一样。
    public static func key(_ path: String) -> String {
        let normalized = "/" + path.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
        return SHA256.hash(data: Data(normalized.lowercased().utf8))
            .prefix(4)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

/// SMB 一次请求失败之后怎么办。
///
/// 「Invalid/Empty data.」（ENODATA）是 AMSMB2 收到一个成功回执、却没带要的内容。多数时候是会话本身的毛病
/// （整首预取完以后，同一个会话上的下一个请求必报一次），和位置无关，所以第一次照旧换一个新会话再试一次。
/// 新会话上的回答才是这个位置真正的结果：
/// - 答「没有这个文件」「没权限」这一类：连接是好的，按原来的意思报出去（写回旁挂文件前对还不存在的文件问一句，
///   答「没有」本来就是正常结果），不再为此把刚建好的会话又断掉——以前每一轮白白重连两次；
/// - 换了新会话还是空回执：是这个位置本身读不出来。记下这个（操作，位置），一段时间内它再答 ENODATA 就直接当读不了，
///   不再重连；扫描跳过这个文件夹接着往下走。
public enum SMBLocationFailurePolicy {
    /// 同一个（操作，位置）答过「空回执 → 新会话上读不了」之后，多久内不再为它重连。
    public static let unreadableCooldown: TimeInterval = 10 * 60
    /// 记账最多记这么多个位置，满了先丢最早的。
    public static let ledgerCapacity = 256

    public enum FirstFailureAction: Equatable, Sendable {
        /// 换一个新会话再试一次。
        case reconnectAndRetry
        /// 断开出错的连接，保留第一次失败，不再对同一路径发起操作。
        case invalidateAndFail
        /// 不重连，直接报这个位置读不了（之前已经证实过）。
        case failUnreadable
        /// 不重连，按原来的错误报出去。
        case fail
    }

    public struct RetryFailureOutcome: Equatable, Sendable {
        /// 新会话也坏了：把它断掉，下一次重新握手。
        public var invalidatesConnection: Bool
        /// 连接是好的，是这个位置读不了：调用方按「读不了」处理（扫描跳过它）。
        public var isUnreadableLocation: Bool
        /// 记进冷却账本：一段时间内同一个（操作，位置）不再重连。
        public var recordsCooldown: Bool
    }

    static let transportErrors: Set<Int> = Set([
        POSIXErrorCode.ECONNRESET, .EPIPE, .EBADF, .ENOTCONN, .ETIMEDOUT, .ENETRESET,
        .ECONNABORTED, .EHOSTUNREACH, .ENETDOWN, .ENETUNREACH,
    ].map { Int($0.rawValue) })

    static let locationErrors: Set<Int> = Set([
        POSIXErrorCode.ENOENT, .EACCES, .EPERM, .ENOTDIR, .EISDIR, .EINVAL, .ENODATA, .ENAMETOOLONG,
    ].map { Int($0.rawValue) })

    public static func isTransport(errorDomain: String, errorCode: Int) -> Bool {
        errorDomain == NSPOSIXErrorDomain && transportErrors.contains(errorCode)
    }

    public static func isEmptyReply(errorDomain: String, errorCode: Int) -> Bool {
        errorDomain == NSPOSIXErrorDomain && errorCode == Int(POSIXErrorCode.ENODATA.rawValue)
    }

    /// 第一次失败。`coolingDown`：这个（操作，位置）最近证实过读不了。
    public static func firstFailure(
        errorDomain: String,
        errorCode: Int,
        operation: String? = nil,
        coolingDown: Bool
    ) -> FirstFailureAction {
        let empty = isEmptyReply(errorDomain: errorDomain, errorCode: errorCode)
        guard empty || isTransport(errorDomain: errorDomain, errorCode: errorCode) else { return .fail }
        // 请求超时时服务端可能已经删完了，再请求一次可能删掉后来放到同名位置的文件或目录。
        if operation == "delete" { return .invalidateAndFail }
        return empty && coolingDown ? .failUnreadable : .reconnectAndRetry
    }

    /// 换了新会话之后的那一次又失败了。`firstWasEmptyReply`：第一次是不是 ENODATA。
    public static func retryFailure(
        errorDomain: String,
        errorCode: Int,
        firstWasEmptyReply: Bool
    ) -> RetryFailureOutcome {
        if isTransport(errorDomain: errorDomain, errorCode: errorCode) {
            return RetryFailureOutcome(invalidatesConnection: true, isUnreadableLocation: false, recordsCooldown: false)
        }
        let isPOSIX = errorDomain == NSPOSIXErrorDomain
        // 服务端明确答了一句话（没有、没权限、已存在、又是空回执）：连接是好的。别的不认识的错误照旧断开，和以前一样保守。
        let serverAnswered = isPOSIX && (locationErrors.contains(errorCode) || errorCode == Int(POSIXErrorCode.EEXIST.rawValue))
        let unreadable = firstWasEmptyReply && isEmptyReply(errorDomain: errorDomain, errorCode: errorCode)
        return RetryFailureOutcome(
            invalidatesConnection: !serverAnswered,
            isUnreadableLocation: unreadable,
            recordsCooldown: unreadable
        )
    }
}

/// 每个 SMB 连接器自己的冷却账本（值类型，放在连接器 actor 里）。
public struct SMBLocationCooldownLedger: Sendable {
    private var entries: [String: Date] = [:]
    private var order: [String] = []
    private let capacity: Int
    private let cooldown: TimeInterval

    public init(
        capacity: Int = SMBLocationFailurePolicy.ledgerCapacity,
        cooldown: TimeInterval = SMBLocationFailurePolicy.unreadableCooldown
    ) {
        self.capacity = max(1, capacity)
        self.cooldown = cooldown
    }

    public static func key(operation: String, location: String) -> String {
        operation + "|" + RemoteLocationFingerprint.key(location)
    }

    public var count: Int { entries.count }

    public func isCoolingDown(operation: String, location: String, now: Date = Date()) -> Bool {
        guard let at = entries[Self.key(operation: operation, location: location)] else { return false }
        return now.timeIntervalSince(at) < cooldown
    }

    public mutating func recordUnreadable(operation: String, location: String, now: Date = Date()) {
        let key = Self.key(operation: operation, location: location)
        if entries.updateValue(now, forKey: key) == nil {
            order.append(key)
        }
        while order.count > capacity {
            entries.removeValue(forKey: order.removeFirst())
        }
    }

    /// 这个位置又读成了：不再冷却。
    public mutating func forget(operation: String, location: String) {
        let key = Self.key(operation: operation, location: location)
        guard entries.removeValue(forKey: key) != nil else { return }
        order.removeAll { $0 == key }
    }
}
