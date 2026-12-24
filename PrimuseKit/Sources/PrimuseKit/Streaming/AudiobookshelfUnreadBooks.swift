import Foundation

/// 服务端连得上、却给不出内容的书。扫描跳过它们、保留原有的行,在本机记下是哪几本:扫描完告诉用户,
/// 隔一天单独问一次,能读了才触发一次增量,不为一本书重新比对整个库。
public struct AudiobookshelfUnreadBooks: Sendable {
    public struct Book: Codable, Equatable, Sendable {
        public let id: String
        public let title: String
        /// 一问它,服务端就整个退出。记下当时的书单签名:签名没变之前不再去问。
        public let avoidedSignature: String?

        public init(id: String, title: String, avoidedSignature: String? = nil) {
            self.id = id
            self.title = title
            self.avoidedSignature = avoidedSignature
        }
    }

    public static let retryInterval: TimeInterval = 24 * 60 * 60
    public static let maximumCount = 64

    private struct Record: Codable {
        var books: [Book]
        var checkedAt: Date
    }

    private static let key = "audiobookshelf.unreadBooks"
    /// 删掉的源不会再来更新自己的记录,放久了的在下一次写入时顺手清掉。
    private static let expiry: TimeInterval = 60 * 24 * 60 * 60
    private static let lock = NSLock()
    /// 和其它反复写的维护记录放在一起,不放 standard:写它不会让界面跟着重画。
    nonisolated(unsafe) private static let sharedDefaults =
        UserDefaults(suiteName: "com.welape.yuanyin.library-maintenance") ?? .standard

    private let sourceID: String
    nonisolated(unsafe) private let defaults: UserDefaults

    public init(sourceID: String, defaults: UserDefaults? = nil) {
        self.sourceID = sourceID
        self.defaults = defaults ?? Self.sharedDefaults
    }

    public var books: [Book] {
        Self.lock.withLock { storedRecords()[sourceID]?.books ?? [] }
    }

    /// 该再单独问一次的那几本;离上一次还不到一天就不问,会让服务端退出的也不问。
    public func dueForRetry(at now: Date = Date()) -> [Book] {
        Self.lock.withLock {
            guard let record = storedRecords()[sourceID],
                  now.timeIntervalSince(record.checkedAt) >= Self.retryInterval else { return [] }
            return record.books.filter { $0.avoidedSignature == nil }
        }
    }

    /// 增量刷新逐本比对过整份清单:这一次没读出来的就是全部。
    public func replace(with books: [Book], at now: Date = Date()) {
        update(at: now) { $0 = books }
    }

    /// 整库走查一页一页来,边走边加。
    public func add(_ books: [Book], at now: Date = Date()) {
        guard !books.isEmpty else { return }
        update(at: now) { known in
            let ids = Set(known.map(\.id))
            known += books.filter { !ids.contains($0.id) }
        }
    }

    /// 单独问过了,还是读不出来:隔一天再问。
    public func noteRetry(at now: Date = Date()) {
        update(at: now) { _ in }
    }

    private func update(at now: Date, _ change: (inout [Book]) -> Void) {
        Self.lock.withLock {
            var records = storedRecords()
            var books = records[sourceID]?.books ?? []
            let hadBooks = !books.isEmpty
            change(&books)
            // 绝大多数源从来没有读不出来的书,走查每一页都不该为此写一次盘。
            guard hadBooks || !books.isEmpty else { return }
            records[sourceID] = books.isEmpty ? nil : Record(books: Array(books.prefix(Self.maximumCount)), checkedAt: now)
            records = records.filter { now.timeIntervalSince($0.value.checkedAt) < Self.expiry }
            guard !records.isEmpty, let data = try? JSONEncoder().encode(records) else {
                defaults.removeObject(forKey: Self.key)
                return
            }
            defaults.set(data, forKey: Self.key)
        }
    }

    private func storedRecords() -> [String: Record] {
        guard let data = defaults.data(forKey: Self.key) else { return [:] }
        return (try? JSONDecoder().decode([String: Record].self, from: data)) ?? [:]
    }
}
