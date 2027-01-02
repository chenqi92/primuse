import Foundation

/// 离线下载分段取文件时，每段取多大(REQ-563)。
///
/// 一段取完才写进文件，中途被打断(切到后台、开始播放要缓冲)这一段就白下了。段大小固定 2 MB 时，
/// 每秒几十 KB 的网络一段要一分多钟，前台停留没这么久就永远停在原处。所以从小段开始，
/// 下得快再放大，慢了就缩回去：慢网随时中断也留得下进度，快网很快回到大段，不多发请求。
public struct OfflineRangeChunkPolicy: Equatable, Sendable {
    public static let minimumLength: Int64 = 256 * 1024
    public static let maximumLength: Int64 = 2 * 1024 * 1024
    /// 一段在这么久以内取完，下一段放大一倍。
    static let fastSeconds: TimeInterval = 2
    /// 一段超过这么久，下一段缩小一半。
    static let slowSeconds: TimeInterval = 6

    private var preferredLength = Self.minimumLength
    private var startedAt: TimeInterval = 0

    public init() {}

    /// 下一段取多长；`now` 用不受改时间影响的开机时长。
    public mutating func begin(remaining: Int64, now: TimeInterval) -> Int64 {
        startedAt = now
        return min(preferredLength, max(0, remaining))
    }

    /// 这一段已经写进文件。
    public mutating func finish(now: TimeInterval) {
        let elapsed = now - startedAt
        if elapsed <= Self.fastSeconds {
            preferredLength = min(Self.maximumLength, preferredLength * 2)
        } else if elapsed > Self.slowSeconds {
            preferredLength = max(Self.minimumLength, preferredLength / 2)
        }
    }
}
