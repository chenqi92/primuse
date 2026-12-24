import Foundation

/// 百度直链的落盘副本。只为重开 App 后第一首歌省一次解析(300–800 ms),不是完整缓存:
/// 直链半小时就作废,读标签时每首都会解析出一条,把它们整份反复写盘没有用处。
struct BaiduLinkCacheFile {
    struct Entry: Codable, Equatable {
        let path: String
        let dlink: String?
        let cdnURL: String?
        let expiresAt: Date
    }

    /// 什么时候写:安静下来写一次,一直有新链接也隔够 `maximumDelay` 才写。
    struct Schedule: Sendable {
        /// 这么久没有新链接就写。
        var restDelay: TimeInterval = 60
        /// 从第一条没落盘的链接算起,最晚这么久写一次。
        var maximumDelay: TimeInterval = 5 * 60

        /// 离该写还有多少秒;不大于 0 就是现在。
        func remaining(now: TimeInterval, firstUnsaved: TimeInterval, lastAdded: TimeInterval) -> TimeInterval {
            min(lastAdded + restDelay, firstUnsaved + maximumDelay) - now
        }
    }

    /// 一条约 2 KB,整份不超过 0.5 MB。
    static let maximumEntries = 200

    /// 取一次就会建好目录,所以用到时才取。
    var url: URL { locate() }
    private let locate: @Sendable () -> URL
    private(set) var writeCount = 0
    private(set) var bytesWritten = 0
    /// 磁盘上那份里有哪些路径,上界 `maximumEntries`。
    private var storedPaths: Set<String> = []

    init(url: @escaping @autoclosure @Sendable () -> URL) { locate = url }

    /// 读回没过期的条目。没有文件时给空表,读不懂时给 nil。
    mutating func load(now: Date) -> [Entry]? {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let entries = try? decoder.decode([Entry].self, from: data) else { return nil }
        storedPaths = Set(entries.map(\.path))
        return entries.filter { $0.expiresAt.timeIntervalSince(now) > 0 }
    }

    /// 过期的不写,超过上限时留真正打开过的(有 CDN 地址)和最晚解析的。
    mutating func write(_ entries: [Entry], now: Date) throws -> Int {
        let kept = entries.filter { $0.expiresAt.timeIntervalSince(now) > 0 }.sorted {
            if ($0.cdnURL == nil) != ($1.cdnURL == nil) { return $0.cdnURL != nil }
            if $0.expiresAt != $1.expiresAt { return $0.expiresAt > $1.expiresAt }
            return $0.path < $1.path
        }.prefix(Self.maximumEntries)
        try replace(with: Array(kept))
        return kept.count
    }

    /// 一条链接作废:磁盘上那份里有它就整份清空,免得别的连接器(写回标签用的是另一个实例)又读到旧链接。
    /// 清空只写两个字节;其余链接还在内存里,下一次照常写回。磁盘上本来没有它时什么都不做。
    /// 真的清空了才返回 true。
    mutating func forget(_ path: String) throws -> Bool {
        guard storedPaths.contains(path) else { return false }
        try replace(with: [])
        return true
    }

    private mutating func replace(with entries: [Entry]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(entries)
        try data.write(to: url, options: .atomic)
        storedPaths = Set(entries.map(\.path))
        writeCount += 1
        bytesWritten += data.count
    }
}
