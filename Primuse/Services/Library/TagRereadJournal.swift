import Foundation
import PrimuseKit

/// 没读完的一批「重新读取文件标签」记在盘上的样子,一个音乐源一份。名单长的在旁边的 id 文件里
/// (`ScrapeIDsFile`,和批量刮削同一种),这里只有它的名字、个数和读到第几首。
struct TagRereadRecord: Codable, Equatable, Sendable {
    struct Part: Codable, Equatable, Sendable {
        var id: UUID
        /// 从哪儿点的(整个源、哪个文件夹、哪张专辑),同一处再点一次认得出来。
        var origin: String
        /// 手上这几首里还没读到的:点名的几首是剩下的全部,大名单是眼前这一段剩下的。
        // crash-pattern: allow song-id-collection-property at most TagRereadPolicy.immediateLimit ids; longer lists live in the id file
        var unread: [String]
        /// 大名单在这个文件里。
        var file: ScrapeIDsFileRef?
        /// 大名单里前面这么多首已经拿到手上过:不在 `unread` 里的都有了结果,读好的也写进了曲库。
        var position = 0

        var remaining: Int { unread.count + unloaded }
        /// 还没拿到手上过的。
        var unloaded: Int { max(0, (file?.count ?? 0) - position) }
    }

    var id: UUID
    var sourceID: String
    var parts: [Part]
    var completed = 0
    var failed = 0
    var skipped = 0
    var isPaused = false
    /// 正读着。退到后台、暂停、停下来等的时候都不是;下次打开时还是,就是读着读着 App 没了。
    var isReading = false
    /// 连着几次这样没了、一首都没往前走(见 `TagRereadPolicy.abruptEndsBeforePausing`)。
    var abruptEnds = 0

    var processed: Int { completed + failed + skipped }
    var remaining: Int { parts.reduce(0) { $0 + $1.remaining } }
    /// 不能自动接着读了,等用户点继续。
    var keepsEndingAbruptly: Bool { abruptEnds >= TagRereadPolicy.abruptEndsBeforePausing }
}

/// 把没读完的重读批记在盘上:App 被系统结束了,下次打开接着读。写、删按先后排在同一条队列上,主线程不等。
final class TagRereadJournal: Sendable {
    private let directory: URL
    private let queue = DispatchQueue(label: "primuse.tag-reread-journal", qos: .utility)

    init(directory: URL) {
        self.directory = directory
    }

    /// id 文件写在它旁边。
    var listAnchor: URL { directory.appendingPathComponent("lists", isDirectory: false) }

    /// 写 id 文件之前要先有这个目录。在主线程外调。
    func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func save(_ record: TagRereadRecord) {
        queue.async { [self] in
            do {
                try prepareDirectory()
                try JSONEncoder().encode(record).write(to: url(for: record.sourceID), options: .atomic)
            } catch {
                plog("Tag reread: the unfinished batch was not saved: \(error.localizedDescription)")
            }
        }
    }

    func remove(sourceID: String) {
        queue.async { [self] in try? FileManager.default.removeItem(at: url(for: sourceID)) }
    }

    /// 已经排上的写、删当场做完。只在退出 App 前用:此后没有机会等它们了。
    func finishBeforeExit() {
        queue.sync {}
    }

    func load() async -> [TagRereadRecord] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: loadOnQueue()) }
        }
    }

    /// 已经排上的写、删都做完了再回来(测试用)。
    func waitUntilIdle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }

    private func loadOnQueue() -> [TagRereadRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix(Self.prefix) }.sorted().compactMap { name in
            let file = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: file) else { return nil }
            if let record = try? JSONDecoder().decode(TagRereadRecord.self, from: data) { return record }
            // 认不出来的留着也没用,下次照样认不出来。
            try? FileManager.default.removeItem(at: file)
            return nil
        }
    }

    private static let prefix = "batch-"

    private func url(for sourceID: String) -> URL {
        let name = sourceID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "source"
        return directory.appendingPathComponent(Self.prefix + name + ".json")
    }
}
