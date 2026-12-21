import Foundation

/// Which sources accept a song rating written back from Primuse, and how the
/// server song id is recovered from `Song.filePath`. Like favorites, a rating
/// mutation must never be sent to an id that is not a catalogue song.
public enum ServerRatingWritebackPolicy {
    public static func supports(_ sourceType: MusicSourceType) -> Bool {
        sourceType == .navidrome || sourceType == .synologyAudioStation
    }

    /// 专辑也有服务端评分的源(`setRating` 收专辑 id)。Audio Station 只有歌曲评分。
    public static func supportsAlbumRatings(_ sourceType: MusicSourceType) -> Bool {
        sourceType == .navidrome
    }

    public static func songID(
        fromConnectorPath filePath: String,
        sourceType: MusicSourceType
    ) -> String? {
        switch sourceType {
        case .navidrome:
            return ServerFavoriteWritebackPolicy.songID(
                fromConnectorPath: filePath,
                sourceType: sourceType
            )
        case .synologyAudioStation:
            // 只认连接器写出的 `/songs/<目录曲目 id>.<扩展名>`。
            return SynologyAudioStationAPI.songID(fromTrackPath: filePath)
        default:
            return nil
        }
    }
}

public protocol ServerRatingOutboxEntry: Codable {
    associatedtype Target: Hashable
    var target: Target { get }
    var version: TimeInterval { get }
}

/// 已确认的评分也要留着，供重启恢复和跨客户端冲突判断。单次改星只写一页变更，
/// 下次批量合并时才替换整份存档。每一步都在发出下一条网络请求前写进本机偏好。
@MainActor
public final class ServerRatingOutbox<Entry: ServerRatingOutboxEntry> {
    private struct Storage: Codable {
        let migratedExistingRatings: Bool
        var entries: [Entry]
        // 旧存档没有代号。换线路等批量更新先切换代号，旧页即使来不及清理也不会再生效。
        let generation: UUID?
    }

    private let defaults: UserDefaults
    private let key: String
    private let pageSize = 16
    private var generation: UUID?
    private var savedMigration: Bool?
    /// 只登记上次整批保存后有过本机改动的评分，重复改同一首始终覆盖原位置。
    private var positions: [Entry.Target: Int] = [:]

    public init(defaults: UserDefaults, key: String) {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> (entries: [Entry.Target: Entry], migratedExistingRatings: Bool) {
        positions.removeAll()
        let data = defaults.data(forKey: key)
        let base = data.flatMap { try? JSONDecoder().decode(Storage.self, from: $0) }
        generation = base?.generation
        savedMigration = base?.migratedExistingRatings
        var entries: [Entry.Target: Entry] = [:]
        for entry in base?.entries ?? [] {
            if let old = entries[entry.target], old.version > entry.version { continue }
            entries[entry.target] = entry
        }
        if base != nil {
            var index = 0
            while let page = readPage(index) {
                for entry in page.entries {
                    positions[entry.target] = positions.count
                    // 读回确认、冲突或待重试只改同步状态，评分时钟不变，等版本时也要取新页。
                    if let old = entries[entry.target], old.version > entry.version { continue }
                    entries[entry.target] = entry
                }
                index += 1
            }
        }
        return (entries, base?.migratedExistingRatings ?? (data != nil))
    }

    public func save(_ entries: [Entry.Target: Entry], migratedExistingRatings: Bool, changed: Entry.Target? = nil) {
        if savedMigration == migratedExistingRatings, entries.count > pageSize, let changed, let entry = entries[changed],
           writeChange(entry, migrated: migratedExistingRatings) { return }
        let replacement = Storage(migratedExistingRatings: migratedExistingRatings,
                                  entries: Array(entries.values), generation: UUID())
        guard let data = try? JSONEncoder().encode(replacement) else { return }
        defaults.set(data, forKey: key)
        generation = replacement.generation
        savedMigration = migratedExistingRatings
        for page in 0..<((positions.count + pageSize - 1) / pageSize) {
            defaults.removeObject(forKey: pageKey(page))
        }
        positions.removeAll()
    }

    private func pageKey(_ index: Int) -> String { "\(key).changes.\(index)" }

    private func readPage(_ index: Int) -> Storage? {
        guard let data = defaults.data(forKey: pageKey(index)),
              let page = try? JSONDecoder().decode(Storage.self, from: data),
              page.generation == generation else { return nil }
        return page
    }

    private func writeChange(_ entry: Entry, migrated: Bool) -> Bool {
        let position = positions[entry.target] ?? positions.count
        let index = position / pageSize
        let slot = position % pageSize
        var page: Storage
        if slot == 0, position == positions.count {
            page = Storage(migratedExistingRatings: migrated, entries: [], generation: generation)
        } else {
            guard let existing = readPage(index) else { return false }
            page = existing
        }
        if position == positions.count {
            guard slot == page.entries.count else { return false }
            page.entries.append(entry)
        } else {
            guard page.entries.indices.contains(slot), page.entries[slot].target == entry.target else { return false }
            page.entries[slot] = entry
        }
        guard let data = try? JSONEncoder().encode(page) else { return false }
        defaults.set(data, forKey: pageKey(index))
        positions[entry.target] = position
        return true
    }
}
