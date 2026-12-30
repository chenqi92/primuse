import Foundation
import Observation
import PrimuseKit

/// 切离播客空间去听音乐、电台或有声书时记住当时的播客队列（当前集 + 接下来列表），
/// 回到播客空间时一键恢复整个 Up Next 队列并从上次进度继续。
@MainActor
@Observable
final class PodcastQueueMemoryStore {
    private(set) var memory: Memory?
    @ObservationIgnored private let url: URL

    init(url: URL? = nil) {
        if let url {
            self.url = url
        } else {
            #if os(tvOS)
            let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            #else
            let base = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
            #endif
            self.url = base.appendingPathComponent("Primuse/Podcasts/remembered-queue.json")
        }
        self.memory = Self.load(from: self.url)
    }
}

extension PodcastQueueMemoryStore {
    struct Item: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var title: String
        var subtitle: String?
        var coverRef: String?
    }

    struct Memory: Codable, Equatable, Sendable {
        var items: [Item]
        var currentIndex: Int
        var savedAt: Date
    }

    static let shared = PodcastQueueMemoryStore()
    static let maximumItems = PodcastQueueMemoryPolicy.maxStoredItems

    func save(items: [Item], currentIndex: Int, now: Date = Date()) {
        guard !items.isEmpty else {
            clear()
            return
        }
        guard let next = Self.normalized(items: items, currentIndex: currentIndex, savedAt: now),
              memory != next else { return }
        memory = next
        persist(next)
    }

    func clear() {
        guard memory != nil else { return }
        memory = nil
        try? FileManager.default.removeItem(at: url)
    }

    private func persist(_ memory: Memory) {
        let targetURL = url
        guard let data = try? JSONEncoder().encode(memory) else { return }
        try? FileManager.default.createDirectory(
            at: targetURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: targetURL, options: .atomic)
    }

    private static func load(from url: URL) -> Memory? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Memory.self, from: data) else { return nil }
        return normalized(items: decoded.items, currentIndex: decoded.currentIndex, savedAt: decoded.savedAt)
    }

    private static func normalized(items: [Item], currentIndex: Int, savedAt: Date) -> Memory? {
        guard !items.isEmpty, savedAt.timeIntervalSinceReferenceDate.isFinite else { return nil }
        let start = min(max(0, currentIndex), items.count - 1)
        let playable = items[start...].lazy.filter { item in
            !item.id.unicodeScalars.allSatisfy(\.properties.isWhitespace)
        }
        let bounded = Array(playable.prefix(maximumItems))
        guard !bounded.isEmpty else { return nil }
        return Memory(items: bounded, currentIndex: 0, savedAt: savedAt)
    }
}
