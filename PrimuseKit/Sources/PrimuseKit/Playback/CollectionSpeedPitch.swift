import Foundation

/// 能整个设一份速度与升降调的:一张歌单(智能歌单、「我喜欢」也算)或一张专辑(#743)。
///
/// 从它那里点播时,里面的歌都按这一份放;换到别处点播就回到通用的那一档。单独设过的歌仍按自己的。
public struct SpeedPitchCollection: Hashable, Sendable {
    public enum Kind: String, Sendable {
        case playlist = "p"
        case album = "a"
    }

    public let kind: Kind
    public let id: String

    public init(kind: Kind, id: String) {
        self.kind = kind
        self.id = id
    }

    public static func playlist(_ id: String) -> Self { Self(kind: .playlist, id: id) }
    public static func album(_ id: String) -> Self { Self(kind: .album, id: id) }

    /// 点播时记下的「从哪里放的」。艺人、单曲不能整个设。
    public init?(_ item: RecentPlaybackItem?) {
        switch item?.kind {
        case .playlist: self.init(kind: .playlist, id: item?.entityID ?? "")
        case .album: self.init(kind: .album, id: item?.entityID ?? "")
        case .artist, .song, nil: return nil
        }
    }

    /// 存档里的键。
    public var key: String { kind.rawValue + ":" + id }

    public init?(key: String) {
        guard let separator = key.firstIndex(of: ":"),
              let kind = Kind(rawValue: String(key[..<separator])) else { return nil }
        let id = String(key[key.index(after: separator)...])
        guard !id.isEmpty else { return nil }
        self.init(kind: kind, id: id)
    }
}

extension SongSpeedPitchSyncPolicy {
    /// 歌单和专辑最多记这么多(含还没过期的关掉记录)。
    public static let collectionCapacity = 150
    /// 名字只给列表看,太长的截掉:这一格要始终只占同步额度的一小块。
    static let nameLimit = 100

    /// 设置里列出来的一张歌单、专辑。
    public struct CollectionListing: Identifiable, Equatable, Sendable {
        public let collection: SpeedPitchCollection
        public let record: SongSpeedPitchRecord
        public var id: String { collection.key }
    }

    /// 现在还开着的,新设的在前。
    public static func listedCollections(_ state: SongSpeedPitchSyncState) -> [CollectionListing] {
        state.collections.compactMap { key, record in
            guard record.value != nil, let collection = SpeedPitchCollection(key: key) else { return nil }
            return CollectionListing(collection: collection, record: record)
        }.sorted { lhs, rhs in
            if wins(lhs.record, over: rhs.record) { return true }
            if wins(rhs.record, over: lhs.record) { return false }
            return lhs.id < rhs.id
        }
    }

    /// 记下一张歌单、专辑的值;`value` 为 nil 是关掉。和原来一样时返回 nil。
    public static func setting(
        _ value: MusicSpeedPitch?, for collection: SpeedPitchCollection, name: String,
        in state: SongSpeedPitchSyncState, now: Date
    ) -> SongSpeedPitchSyncState? {
        let current = state.collections[collection.key]
        guard current?.value != value else { return nil }
        var result = state
        result.collections[collection.key] = SongSpeedPitchRecord(
            value: value, updatedAt: changeDate(now: now, replacing: current),
            title: name.isEmpty ? current?.title ?? "" : String(name.prefix(nameLimit)), artist: "", songDuration: 0
        )
        return capped(result)
    }
}
