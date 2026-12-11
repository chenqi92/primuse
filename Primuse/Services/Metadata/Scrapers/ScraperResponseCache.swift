import Foundation

/// 内置刮削源同一个地址的成功应答，短时间里只取一次：iTunes 取详情和取封面查的是同一条
/// `lookup`，MusicBrainz 取详情和取封面查的是同一条录音，结果页的手动歌词候选和自动取词
/// 又会向 AMLL、LRCLIB 发同样的搜索。每个刮削器实例各有一份，刮削器按 Cookie 和配置重建时
/// 这份也跟着换掉；只留一分钟，总量有上限，失败的应答不留。
final class ScraperResponseCache: @unchecked Sendable {
    private struct Entry {
        let data: Data
        let expires: TimeInterval
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var bytes = 0
    private let lifetime: TimeInterval
    private let byteLimit: Int
    private let now: @Sendable () -> TimeInterval

    init(lifetime: TimeInterval = 60, byteLimit: Int = 512 * 1024,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.lifetime = lifetime
        self.byteLimit = byteLimit
        self.now = now
    }

    func data(for url: URL) -> Data? {
        let key = url.absoluteString
        return lock.withLock {
            guard let entry = entries[key] else { return nil }
            guard entry.expires > now() else {
                remove(key)
                return nil
            }
            return entry.data
        }
    }

    func store(_ data: Data, for url: URL) {
        // 单条太大的应答不留，免得一条就把别的都挤掉。
        guard data.count <= byteLimit / 2 else { return }
        let key = url.absoluteString
        lock.withLock {
            remove(key)
            let current = now()
            entries[key] = Entry(data: data, expires: current + lifetime)
            order.append(key)
            bytes += data.count
            while bytes > byteLimit || entries.count > 64, let oldest = order.first {
                remove(oldest)
            }
        }
    }

    /// 交给请求排队器的发送：排到时这个地址刚被别的调用取回来，就直接用那份，不再发请求。
    static func send(_ url: URL, session: URLSession, cache: ScraperResponseCache?) async throws -> (Data, URLResponse) {
        if let cache, let data = cache.data(for: url),
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
            return (data, response)
        }
        let (data, response) = try await session.data(from: url)
        if let cache, let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
            cache.store(data, for: url)
        }
        return (data, response)
    }

    private func remove(_ key: String) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        bytes -= entry.data.count
        if let index = order.firstIndex(of: key) { order.remove(at: index) }
    }
}
