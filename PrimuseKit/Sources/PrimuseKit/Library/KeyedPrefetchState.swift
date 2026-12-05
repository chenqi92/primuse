import Foundation

/// 在主线程外预取、留在模型里的一小份数据(资料库入口上的小封面等)什么时候该重读。
///
/// 视图每次求值都把此刻的键交给 `request`:键和已经读到的那份一样就不读;不一样就开一次读(同一时刻至多一次)。
/// 读的期间键又变了,读完由 `finish` 交回最新的键再读一次,中间的变化并成这一次。读不出来的那次不记成读到,
/// 留着上一份;不当场重试,下一次 `request` 再试。
public struct KeyedPrefetchState<Key: Equatable & Sendable>: Sendable {
    /// 最近一次读成功时的键。
    public private(set) var loadedKey: Key?
    /// 正在读的键。
    public private(set) var inFlightKey: Key?
    /// 一共开过几次读(测试与诊断用)。
    public private(set) var startedReads = 0
    private var wantedKey: Key?

    public init() {}

    /// 此刻要的是 `key` 的数据。返回 true 时调用方开一次读,读完调 `finish(key, succeeded:)`。
    public mutating func request(_ key: Key) -> Bool {
        wantedKey = key
        guard inFlightKey == nil, loadedKey != key else { return false }
        inFlightKey = key
        startedReads += 1
        return true
    }

    /// `key` 那次读结束了。返回非 nil 时读的期间又要了别的键,调用方接着读它(读完同样调 `finish`)。
    public mutating func finish(_ key: Key, succeeded: Bool) -> Key? {
        guard inFlightKey == key else { return nil }
        inFlightKey = nil
        if succeeded { loadedKey = key }
        guard let wanted = wantedKey, wanted != key, wanted != loadedKey else { return nil }
        inFlightKey = wanted
        startedReads += 1
        return wanted
    }
}
