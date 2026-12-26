import Foundation

// MARK: - Wire format

/// A last-writer-wins register: a value, or its removal, and when that
/// happened. A removal is kept as a tombstone (`value == nil`) so a device that
/// still holds the old value cannot bring it back on the next merge.
public struct SpokenWordSyncRegister<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public var value: Value?
    public var stamp: Date

    public init(value: Value?, stamp: Date) {
        self.value = value
        self.stamp = stamp
    }

    public var isTombstone: Bool { value == nil }

    private enum CodingKeys: String, CodingKey {
        case value = "v"
        case stamp = "t"
    }
}

/// Where an item was left off. `updatedAt` is the register stamp.
public struct SpokenWordSyncPosition: Codable, Equatable, Sendable {
    public var position: TimeInterval
    public var duration: TimeInterval

    public init(position: TimeInterval, duration: TimeInterval) {
        self.position = position
        self.duration = duration
    }

    private enum CodingKeys: String, CodingKey {
        case position = "p"
        case duration = "d"
    }
}

/// Everything about spoken-word listening that follows the listener between
/// devices, as registers keyed by song id (positions, finished marks, kind
/// corrections), book id (playback speed) or bookmark id.
///
/// Short coding keys: the whole document shares the 1 MB key-value store with
/// every other synced setting.
public struct SpokenWordSyncState: Codable, Equatable, Sendable {
    public var positions: [String: SpokenWordSyncRegister<SpokenWordSyncPosition>]
    /// `true` = listened to the end at `stamp`; a tombstone = marked unheard.
    public var finished: [String: SpokenWordSyncRegister<Bool>]
    /// `ListeningContentKind` raw values; a tombstone = back to inference.
    public var overrides: [String: SpokenWordSyncRegister<String>]
    /// Per-book speed; a tombstone = back to the global spoken-word speed.
    public var rates: [String: SpokenWordSyncRegister<Float>]
    /// Keyed by the bookmark's UUID string.
    public var bookmarks: [String: SpokenWordSyncRegister<SpokenWordBookmark>]
    /// Per book: `true` = archived at `stamp`; a tombstone = back on the shelf.
    public var archived: [String: SpokenWordSyncRegister<Bool>]
    /// Per song: `true` = the kind correction in `overrides` (written there as
    /// spoken word, which versions without podcasts understand) is a podcast;
    /// a tombstone = it is not. Only read where `overrides` says spoken word.
    public var podcastMarks: [String: SpokenWordSyncRegister<Bool>]
    /// 同一种做法记环境音:`true` = `overrides` 里那条(按没有环境音的版本认得的「音乐」写)其实是环境音;
    /// 墓碑 = 不是。只在 `overrides` 说音乐的地方读。老版本读到的是音乐,不会把它当成有声书。
    public var ambientMarks: [String: SpokenWordSyncRegister<Bool>]
    /// 同一种做法记「不放进资料库」的文件夹:`true` = `overrides` 里那条写成音乐的文件夹标签其实是它;墓碑 = 不是。
    /// 老版本读到的是音乐,照旧列出里面的歌,也不会丢掉这个标签。
    public var excludedMarks: [String: SpokenWordSyncRegister<Bool>]
    /// 同一种做法记「其他」(只在目录里列出来)的文件夹。
    public var folderOnlyMarks: [String: SpokenWordSyncRegister<Bool>]

    public init(
        positions: [String: SpokenWordSyncRegister<SpokenWordSyncPosition>] = [:],
        finished: [String: SpokenWordSyncRegister<Bool>] = [:],
        overrides: [String: SpokenWordSyncRegister<String>] = [:],
        rates: [String: SpokenWordSyncRegister<Float>] = [:],
        bookmarks: [String: SpokenWordSyncRegister<SpokenWordBookmark>] = [:],
        archived: [String: SpokenWordSyncRegister<Bool>] = [:],
        podcastMarks: [String: SpokenWordSyncRegister<Bool>] = [:],
        ambientMarks: [String: SpokenWordSyncRegister<Bool>] = [:],
        excludedMarks: [String: SpokenWordSyncRegister<Bool>] = [:],
        folderOnlyMarks: [String: SpokenWordSyncRegister<Bool>] = [:]
    ) {
        self.positions = positions
        self.finished = finished
        self.overrides = overrides
        self.rates = rates
        self.bookmarks = bookmarks
        self.archived = archived
        self.podcastMarks = podcastMarks
        self.ambientMarks = ambientMarks
        self.excludedMarks = excludedMarks
        self.folderOnlyMarks = folderOnlyMarks
    }

    public static let empty = SpokenWordSyncState()

    public var isEmpty: Bool {
        positions.isEmpty && finished.isEmpty && overrides.isEmpty
            && rates.isEmpty && bookmarks.isEmpty && archived.isEmpty && podcastMarks.isEmpty
            && ambientMarks.isEmpty && excludedMarks.isEmpty && folderOnlyMarks.isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case positions = "p"
        case finished = "f"
        case overrides = "o"
        case rates = "r"
        case bookmarks = "b"
        /// Positions of finished items being heard again. Kept apart from `p`
        /// because a version that predates replays reads a finished item with a
        /// newer position as reopened and would push that to every device; it
        /// skips a section it does not know.
        case replayPositions = "rp"
        case archived = "a"
        case podcastMarks = "pk"
        case ambientMarks = "am"
        case excludedMarks = "xm"
        case folderOnlyMarks = "fm"
    }

    public init(from decoder: Decoder) throws {
        // Every section optional: a later version may drop one, and an older
        // one must still decode what is there.
        let container = try decoder.container(keyedBy: CodingKeys.self)
        positions = SpokenWordSyncPolicy.mergeRegisters(
            try container.decodeIfPresent([String: SpokenWordSyncRegister<SpokenWordSyncPosition>].self, forKey: .positions) ?? [:],
            try container.decodeIfPresent([String: SpokenWordSyncRegister<SpokenWordSyncPosition>].self, forKey: .replayPositions) ?? [:]
        )
        finished = try container.decodeIfPresent([String: SpokenWordSyncRegister<Bool>].self, forKey: .finished) ?? [:]
        overrides = try container.decodeIfPresent([String: SpokenWordSyncRegister<String>].self, forKey: .overrides) ?? [:]
        rates = try container.decodeIfPresent([String: SpokenWordSyncRegister<Float>].self, forKey: .rates) ?? [:]
        bookmarks = try container.decodeIfPresent([String: SpokenWordSyncRegister<SpokenWordBookmark>].self, forKey: .bookmarks) ?? [:]
        archived = try container.decodeIfPresent([String: SpokenWordSyncRegister<Bool>].self, forKey: .archived) ?? [:]
        podcastMarks = try container.decodeIfPresent([String: SpokenWordSyncRegister<Bool>].self, forKey: .podcastMarks) ?? [:]
        ambientMarks = try container.decodeIfPresent([String: SpokenWordSyncRegister<Bool>].self, forKey: .ambientMarks) ?? [:]
        excludedMarks = try container.decodeIfPresent([String: SpokenWordSyncRegister<Bool>].self, forKey: .excludedMarks) ?? [:]
        folderOnlyMarks = try container.decodeIfPresent([String: SpokenWordSyncRegister<Bool>].self, forKey: .folderOnlyMarks) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let replays = positions.filter { $0.value.value != nil && finished[$0.key]?.value == true }
        let ordinary = positions.filter { replays[$0.key] == nil }
        if !ordinary.isEmpty { try container.encode(ordinary, forKey: .positions) }
        if !replays.isEmpty { try container.encode(replays, forKey: .replayPositions) }
        if !finished.isEmpty { try container.encode(finished, forKey: .finished) }
        if !overrides.isEmpty { try container.encode(overrides, forKey: .overrides) }
        if !rates.isEmpty { try container.encode(rates, forKey: .rates) }
        if !bookmarks.isEmpty { try container.encode(bookmarks, forKey: .bookmarks) }
        if !archived.isEmpty { try container.encode(archived, forKey: .archived) }
        if !podcastMarks.isEmpty { try container.encode(podcastMarks, forKey: .podcastMarks) }
        if !ambientMarks.isEmpty { try container.encode(ambientMarks, forKey: .ambientMarks) }
        if !excludedMarks.isEmpty { try container.encode(excludedMarks, forKey: .excludedMarks) }
        if !folderOnlyMarks.isEmpty { try container.encode(folderOnlyMarks, forKey: .folderOnlyMarks) }
    }
}

// MARK: - Local records

/// When each removal or edit that the local dictionaries cannot express
/// happened. The store keeps it next to its data so a removal made on this
/// device is still a fact when it next merges with another device.
public struct SpokenWordSyncLedger: Codable, Equatable, Sendable {
    public var positionClearedAt: [String: Date]
    public var unfinishedAt: [String: Date]
    /// Set or cleared, by song id.
    public var overrideChangedAt: [String: Date]
    /// Set or cleared, by book id.
    public var rateChangedAt: [String: Date]
    /// Last edit (creation or rename) of a live bookmark, by UUID string.
    public var bookmarkEditedAt: [String: Date]
    public var bookmarkDeletedAt: [String: Date]
    /// Taken out of the archive, by book id.
    public var unarchivedAt: [String: Date]
    /// Marked as a podcast or no longer one, by song id.
    public var podcastMarkChangedAt: [String: Date]
    /// 归到环境音或不再是环境音的时间,按歌曲 ID(含目录标签的键)。
    public var ambientMarkChangedAt: [String: Date]
    /// 标成「不放进资料库」或不再是的时间,按文件夹标签的键。
    public var excludedMarkChangedAt: [String: Date]
    /// 标成「其他」或不再是的时间,按文件夹标签的键。
    public var folderOnlyMarkChangedAt: [String: Date]

    public init(
        positionClearedAt: [String: Date] = [:],
        unfinishedAt: [String: Date] = [:],
        overrideChangedAt: [String: Date] = [:],
        rateChangedAt: [String: Date] = [:],
        bookmarkEditedAt: [String: Date] = [:],
        bookmarkDeletedAt: [String: Date] = [:],
        unarchivedAt: [String: Date] = [:],
        podcastMarkChangedAt: [String: Date] = [:],
        ambientMarkChangedAt: [String: Date] = [:],
        excludedMarkChangedAt: [String: Date] = [:],
        folderOnlyMarkChangedAt: [String: Date] = [:]
    ) {
        self.positionClearedAt = positionClearedAt
        self.unfinishedAt = unfinishedAt
        self.overrideChangedAt = overrideChangedAt
        self.rateChangedAt = rateChangedAt
        self.bookmarkEditedAt = bookmarkEditedAt
        self.bookmarkDeletedAt = bookmarkDeletedAt
        self.unarchivedAt = unarchivedAt
        self.podcastMarkChangedAt = podcastMarkChangedAt
        self.ambientMarkChangedAt = ambientMarkChangedAt
        self.excludedMarkChangedAt = excludedMarkChangedAt
        self.folderOnlyMarkChangedAt = folderOnlyMarkChangedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        positionClearedAt = try container.decodeIfPresent([String: Date].self, forKey: .positionClearedAt) ?? [:]
        unfinishedAt = try container.decodeIfPresent([String: Date].self, forKey: .unfinishedAt) ?? [:]
        overrideChangedAt = try container.decodeIfPresent([String: Date].self, forKey: .overrideChangedAt) ?? [:]
        rateChangedAt = try container.decodeIfPresent([String: Date].self, forKey: .rateChangedAt) ?? [:]
        bookmarkEditedAt = try container.decodeIfPresent([String: Date].self, forKey: .bookmarkEditedAt) ?? [:]
        bookmarkDeletedAt = try container.decodeIfPresent([String: Date].self, forKey: .bookmarkDeletedAt) ?? [:]
        unarchivedAt = try container.decodeIfPresent([String: Date].self, forKey: .unarchivedAt) ?? [:]
        podcastMarkChangedAt = try container.decodeIfPresent([String: Date].self, forKey: .podcastMarkChangedAt) ?? [:]
        ambientMarkChangedAt = try container.decodeIfPresent([String: Date].self, forKey: .ambientMarkChangedAt) ?? [:]
        excludedMarkChangedAt = try container.decodeIfPresent([String: Date].self, forKey: .excludedMarkChangedAt) ?? [:]
        folderOnlyMarkChangedAt = try container.decodeIfPresent([String: Date].self, forKey: .folderOnlyMarkChangedAt) ?? [:]
    }

    /// 一条归属(单曲更正、文件夹标签)在 `date` 从 `old` 改成 `new`;nil 是没有这一条。播客、环境音、其他、不放进资料库各
    /// 另带一份清单,进出哪一份就在哪一份上也记一笔,与别的设备合并时才分得出先后。
    public mutating func noteKindChange(
        _ key: String, from old: ListeningContentKind?, to new: ListeningContentKind?, at date: Date
    ) {
        overrideChangedAt[key] = date
        if old == .podcast || new == .podcast { podcastMarkChangedAt[key] = date }
        if old == .ambient || new == .ambient { ambientMarkChangedAt[key] = date }
        if old == .excluded || new == .excluded { excludedMarkChangedAt[key] = date }
        if old == .folderOnly || new == .folderOnly { folderOnlyMarkChangedAt[key] = date }
    }
}

/// The store's own shape, handed to and taken back from the sync policy.
public struct SpokenWordLocalRecords: Equatable, Sendable {
    public struct Position: Equatable, Sendable {
        public var position: TimeInterval
        public var duration: TimeInterval
        public var updatedAt: Date

        public init(position: TimeInterval, duration: TimeInterval, updatedAt: Date) {
            self.position = position
            self.duration = duration
            self.updatedAt = updatedAt
        }
    }

    public var positions: [String: Position]
    public var finishedAt: [String: Date]
    public var bookmarks: [String: [SpokenWordBookmark]]
    /// `ListeningContentKind` raw values.
    public var overrides: [String: String]
    public var bookRates: [String: Float]
    /// When each archived book was archived, by book id.
    public var archivedAt: [String: Date]
    /// Songs whose kind correction (spoken word in `overrides`) is a podcast.
    // crash-pattern: allow song-id-collection-property 用户手动覆盖归类为播客的条目 ID(同步上限 SpokenWordSyncPolicy.maximumOverrides = 5,000)
    public var podcastSongIDs: Set<String>
    /// 修正记录(`overrides` 里写成音乐的)其实是环境音的歌曲与目录标签。
    // crash-pattern: allow song-id-collection-property 用户手动覆盖归类为环境音的条目 ID(同步上限 SpokenWordSyncPolicy.maximumOverrides = 5,000)
    public var ambientSongIDs: Set<String>
    /// 修正记录里写成音乐、其实标成「不放进资料库」的文件夹标签的键。
    public var excludedFolderTags: Set<String>
    /// 修正记录里写成音乐、其实标成「其他」的文件夹标签的键。
    public var folderOnlyTags: Set<String>
    public var ledger: SpokenWordSyncLedger

    public init(
        positions: [String: Position] = [:],
        finishedAt: [String: Date] = [:],
        bookmarks: [String: [SpokenWordBookmark]] = [:],
        overrides: [String: String] = [:],
        bookRates: [String: Float] = [:],
        archivedAt: [String: Date] = [:],
        podcastSongIDs: Set<String> = [],
        ambientSongIDs: Set<String> = [],
        excludedFolderTags: Set<String> = [],
        folderOnlyTags: Set<String> = [],
        ledger: SpokenWordSyncLedger = SpokenWordSyncLedger()
    ) {
        self.positions = positions
        self.finishedAt = finishedAt
        self.bookmarks = bookmarks
        self.overrides = overrides
        self.bookRates = bookRates
        self.archivedAt = archivedAt
        self.podcastSongIDs = podcastSongIDs
        self.ambientSongIDs = ambientSongIDs
        self.excludedFolderTags = excludedFolderTags
        self.folderOnlyTags = folderOnlyTags
        self.ledger = ledger
    }
}

// MARK: - Policy

/// Merges spoken-word listening state between devices.
///
/// Every entry is an independent last-writer-wins register, so the merge is
/// commutative, associative and idempotent: devices converge whatever order
/// their copies meet in, and merging a copy that brings nothing new changes
/// nothing (which is what stops two devices from pushing back and forth).
public enum SpokenWordSyncPolicy {
    /// Tombstones older than this are forgotten. A device that stays offline
    /// longer can bring a deleted bookmark back; the alternative is a
    /// document that only ever grows.
    public static let tombstoneLifetime: TimeInterval = 120 * 24 * 60 * 60

    /// Upper bound for the uploaded document. The key-value store allows 1 MB
    /// for everything the app syncs there; this leaves the settings their room.
    public static let uploadByteBudget = 168 * 1024

    public static let maximumPositions = SpokenWordProgressPolicy.maximumRememberedItems
    public static let maximumFinished = SpokenWordProgressPolicy.maximumRememberedItems * 4
    public static let maximumBookmarks = 2000
    public static let maximumRates = 500
    public static let maximumOverrides = 5000
    public static let maximumArchived = 2000

    // MARK: Merge

    public static func merge(_ lhs: SpokenWordSyncState, _ rhs: SpokenWordSyncState) -> SpokenWordSyncState {
        normalized(SpokenWordSyncState(
            positions: mergeRegisters(lhs.positions, rhs.positions),
            finished: mergeRegisters(lhs.finished, rhs.finished),
            overrides: mergeOverrideRegisters(lhs.overrides, rhs.overrides),
            rates: mergeRegisters(lhs.rates, rhs.rates),
            bookmarks: mergeRegisters(lhs.bookmarks, rhs.bookmarks),
            archived: mergeRegisters(lhs.archived, rhs.archived),
            podcastMarks: mergeRegisters(lhs.podcastMarks, rhs.podcastMarks),
            ambientMarks: mergeRegisters(lhs.ambientMarks, rhs.ambientMarks),
            excludedMarks: mergeRegisters(lhs.excludedMarks, rhs.excludedMarks),
            folderOnlyMarks: mergeRegisters(lhs.folderOnlyMarks, rhs.folderOnlyMarks)
        ))
    }

    static func mergeRegisters<Value>(
        _ lhs: [String: SpokenWordSyncRegister<Value>],
        _ rhs: [String: SpokenWordSyncRegister<Value>]
    ) -> [String: SpokenWordSyncRegister<Value>] {
        var result = lhs
        for (key, incoming) in rhs {
            if let existing = result[key] {
                result[key] = winner(existing, incoming)
            } else {
                result[key] = incoming
            }
        }
        return result
    }

    /// Newer stamp wins. A tie is broken the same way on every device —
    /// a removal beats a value, then the smaller encoding — so the merge
    /// stays commutative.
    static func winner<Value>(
        _ lhs: SpokenWordSyncRegister<Value>,
        _ rhs: SpokenWordSyncRegister<Value>
    ) -> SpokenWordSyncRegister<Value> {
        if lhs.stamp != rhs.stamp { return lhs.stamp > rhs.stamp ? lhs : rhs }
        switch (lhs.value, rhs.value) {
        case (nil, _): return lhs
        case (_, nil): return rhs
        case let (left?, right?):
            if left == right { return lhs }
            return tieKey(left) <= tieKey(right) ? lhs : rhs
        }
    }

    /// How much later a kind correction that meets its own removal at the
    /// same instant stands (see `overrideWinner`).
    static let overrideTieRestoreDelay: TimeInterval = 0.001

    static func mergeOverrideRegisters(
        _ lhs: [String: SpokenWordSyncRegister<String>],
        _ rhs: [String: SpokenWordSyncRegister<String>]
    ) -> [String: SpokenWordSyncRegister<String>] {
        var result = lhs
        for (key, incoming) in rhs {
            result[key] = result[key].map { overrideWinner($0, incoming) } ?? incoming
        }
        return result
    }

    /// Kind corrections settle one tie the other way: a correction and a
    /// removal stamped at the very same instant keep the correction. No one
    /// sets and clears a correction in the same instant; that pair came from
    /// a device that forgot corrections for songs it had not scanned yet but
    /// kept their stamps, which read as removals and wiped the corrections
    /// on every device. The correction stands a moment later than both, so a
    /// device that still breaks the tie the old way takes it as newer and
    /// keeps it too, instead of the two pushing back and forth.
    static func overrideWinner(
        _ lhs: SpokenWordSyncRegister<String>,
        _ rhs: SpokenWordSyncRegister<String>
    ) -> SpokenWordSyncRegister<String> {
        guard lhs.stamp == rhs.stamp,
              let value = lhs.value ?? rhs.value,
              lhs.value == nil || rhs.value == nil else {
            return winner(lhs, rhs)
        }
        return SpokenWordSyncRegister(value: value, stamp: lhs.stamp.addingTimeInterval(overrideTieRestoreDelay))
    }

    private static func tieKey<Value: Encodable>(_ value: Value) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Resolves the one cross-register rule: finishing an item ends the
    /// position it was heard to, so a position from before the finish becomes
    /// a tombstone at that moment. A position from after it is the item being
    /// heard again; it stays, and so does the finished mark — only marking the
    /// item unheard reopens it.
    public static func normalized(_ state: SpokenWordSyncState) -> SpokenWordSyncState {
        var result = state
        for (songID, finished) in state.finished where finished.value == true {
            guard let position = state.positions[songID], position.value != nil,
                  finished.stamp.timeIntervalSinceReferenceDate >= position.stamp.timeIntervalSinceReferenceDate else { continue }
            result.positions[songID] = SpokenWordSyncRegister(value: nil, stamp: finished.stamp)
        }
        return result
    }

    /// A finished item heard again has both a finished mark and a position.
    /// When a cap drops the mark, the position goes too: on its own it would
    /// read as the item being half heard.
    static func droppingOrphanedReplays(
        _ positions: [String: SpokenWordSyncRegister<SpokenWordSyncPosition>],
        finishedBefore: [String: SpokenWordSyncRegister<Bool>],
        finishedAfter: [String: SpokenWordSyncRegister<Bool>]
    ) -> [String: SpokenWordSyncRegister<SpokenWordSyncPosition>] {
        positions.filter { key, _ in
            !(finishedBefore[key]?.value == true && finishedAfter[key] == nil)
        }
    }

    // MARK: Pruning

    /// 完成标记是收听历史。上传上限不能裁掉本地章节，否则大书永远无法听完。
    public static func retained(_ state: SpokenWordSyncState, now: Date) -> SpokenWordSyncState {
        let cutoff = now.addingTimeInterval(-tombstoneLifetime)
        return SpokenWordSyncState(
            positions: capped(dropExpiredTombstones(state.positions, cutoff: cutoff), limit: maximumPositions),
            finished: dropExpiredTombstones(state.finished, cutoff: cutoff),
            overrides: dropExpiredTombstones(state.overrides, cutoff: cutoff, keeping: isLibraryKey),
            rates: dropExpiredTombstones(state.rates, cutoff: cutoff),
            bookmarks: dropExpiredTombstones(state.bookmarks, cutoff: cutoff),
            archived: dropExpiredTombstones(state.archived, cutoff: cutoff),
            podcastMarks: retainedPodcastMarks(state, cutoff: cutoff),
            ambientMarks: dropExpiredTombstones(state.ambientMarks, cutoff: cutoff),
            excludedMarks: dropExpiredTombstones(state.excludedMarks, cutoff: cutoff),
            folderOnlyMarks: dropExpiredTombstones(state.folderOnlyMarks, cutoff: cutoff)
        )
    }

    /// Forgets old tombstones and caps each section by recency: the state as
    /// it goes up to the key-value store.
    public static func pruned(_ state: SpokenWordSyncState, now: Date) -> SpokenWordSyncState {
        let cutoff = now.addingTimeInterval(-tombstoneLifetime)
        let finished = capped(dropExpiredTombstones(state.finished, cutoff: cutoff), limit: maximumFinished)
        return SpokenWordSyncState(
            positions: droppingOrphanedReplays(
                capped(dropExpiredTombstones(state.positions, cutoff: cutoff), limit: maximumPositions),
                finishedBefore: state.finished,
                finishedAfter: finished
            ),
            finished: finished,
            overrides: capped(dropExpiredTombstones(state.overrides, cutoff: cutoff, keeping: isLibraryKey), limit: maximumOverrides),
            rates: capped(dropExpiredTombstones(state.rates, cutoff: cutoff), limit: maximumRates),
            bookmarks: capped(dropExpiredTombstones(state.bookmarks, cutoff: cutoff), limit: maximumBookmarks),
            archived: capped(dropExpiredTombstones(state.archived, cutoff: cutoff), limit: maximumArchived),
            podcastMarks: capped(retainedPodcastMarks(state, cutoff: cutoff), limit: maximumOverrides),
            ambientMarks: capped(dropExpiredTombstones(state.ambientMarks, cutoff: cutoff), limit: maximumOverrides),
            excludedMarks: capped(dropExpiredTombstones(state.excludedMarks, cutoff: cutoff), limit: maximumOverrides),
            folderOnlyMarks: capped(dropExpiredTombstones(state.folderOnlyMarks, cutoff: cutoff), limit: maximumOverrides)
        )
    }

    // 分库标签为空表示「跟随来源」。库仍标成有声书时，取消播客的时间戳区分手动选择和旧版默认。
    private static func isLibraryKey(_ key: String) -> Bool {
        guard let tag = SpokenWordFolderTag.parse(overrideKey: key) else { return false }
        return SpokenWordFolderTag.libraryID(fromTagPath: tag.path) != nil
    }

    private static func retainedPodcastMarks(
        _ state: SpokenWordSyncState, cutoff: Date
    ) -> [String: SpokenWordSyncRegister<Bool>] {
        dropExpiredTombstones(state.podcastMarks, cutoff: cutoff) { key in
            isLibraryKey(key) && state.overrides[key]?.value == ListeningContentKind.spokenWord.rawValue
        }
    }

    static func dropExpiredTombstones<Value>(
        _ registers: [String: SpokenWordSyncRegister<Value>],
        cutoff: Date,
        keeping: (String) -> Bool = { _ in false }
    ) -> [String: SpokenWordSyncRegister<Value>] {
        registers.filter { key, register in
            !register.isTombstone
                || register.stamp.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate
                || keeping(key)
        }
    }

    /// Keeps the `limit` newest registers; ties by key so every device keeps
    /// the same ones.
    static func capped<Value>(
        _ registers: [String: SpokenWordSyncRegister<Value>],
        limit: Int
    ) -> [String: SpokenWordSyncRegister<Value>] {
        guard registers.count > limit else { return registers }
        let kept = registers.sorted { lhs, rhs in
            if lhs.value.stamp != rhs.value.stamp { return lhs.value.stamp > rhs.value.stamp }
            return lhs.key < rhs.key
        }.prefix(max(0, limit))
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    // MARK: Upload

    /// The document to upload: the state with its oldest entries dropped until
    /// the encoding fits `byteBudget`. Tombstones go first, then the oldest
    /// live entries. Deterministic, so the same state always produces the
    /// same document and a device can tell whether the cloud already has it.
    public static func uploadState(
        _ state: SpokenWordSyncState,
        byteBudget: Int = uploadByteBudget
    ) -> SpokenWordSyncState {
        guard let size = encodedSize(state), size > byteBudget else { return state }

        enum Section {
            case positions, finished, overrides, rates, bookmarks, archived, podcastMarks, ambientMarks, excludedMarks, folderOnlyMarks
        }
        struct Candidate {
            let section: Section
            let key: String
            let stamp: Date
            let isTombstone: Bool
        }
        func candidates<Value>(_ registers: [String: SpokenWordSyncRegister<Value>], _ section: Section) -> [Candidate] {
            registers.map { Candidate(section: section, key: $0.key, stamp: $0.value.stamp, isTombstone: $0.value.isTombstone) }
        }
        let ordered = (
            candidates(state.positions, .positions)
                + candidates(state.finished, .finished)
                + candidates(state.overrides, .overrides)
                + candidates(state.rates, .rates)
                + candidates(state.bookmarks, .bookmarks)
                + candidates(state.archived, .archived)
                + candidates(state.podcastMarks, .podcastMarks)
                + candidates(state.ambientMarks, .ambientMarks)
                + candidates(state.excludedMarks, .excludedMarks)
                + candidates(state.folderOnlyMarks, .folderOnlyMarks)
        ).sorted { lhs, rhs in
            if lhs.isTombstone != rhs.isTombstone { return lhs.isTombstone }
            if lhs.stamp != rhs.stamp { return lhs.stamp < rhs.stamp }
            if lhs.key != rhs.key { return lhs.key < rhs.key }
            return "\(lhs.section)" < "\(rhs.section)"
        }

        var result = state
        var index = 0
        // Remove in chunks proportional to the overshoot, re-measuring after
        // each: encoding a few hundred kilobytes a handful of times is cheap,
        // encoding after every single removal is not.
        while index < ordered.count, let current = encodedSize(result), current > byteBudget {
            let total = max(1, ordered.count - index)
            let overshoot = Double(current - byteBudget) / Double(max(1, current))
            let chunk = max(1, min(total, Int((Double(total) * overshoot).rounded(.up)) + 1))
            for candidate in ordered[index..<(index + chunk)] {
                switch candidate.section {
                case .positions: result.positions.removeValue(forKey: candidate.key)
                case .finished:
                    // A replay position without its finished mark would read
                    // as the item being half heard.
                    if result.finished.removeValue(forKey: candidate.key)?.value == true {
                        result.positions.removeValue(forKey: candidate.key)
                    }
                case .overrides: result.overrides.removeValue(forKey: candidate.key)
                case .rates: result.rates.removeValue(forKey: candidate.key)
                case .bookmarks: result.bookmarks.removeValue(forKey: candidate.key)
                case .archived: result.archived.removeValue(forKey: candidate.key)
                case .podcastMarks: result.podcastMarks.removeValue(forKey: candidate.key)
                case .ambientMarks: result.ambientMarks.removeValue(forKey: candidate.key)
                case .excludedMarks: result.excludedMarks.removeValue(forKey: candidate.key)
                case .folderOnlyMarks: result.folderOnlyMarks.removeValue(forKey: candidate.key)
                }
            }
            index += chunk
        }
        return result
    }

    /// Whether `upload` brings the cloud copy anything it lacks. Past the budget two
    /// devices drop slightly different old entries; pushing on every difference would
    /// have them undo each other's copy forever.
    public static func brings(_ upload: SpokenWordSyncState, to remote: SpokenWordSyncState) -> Bool {
        merge(remote, upload) != merge(remote, remote)
    }

    public static func encode(_ state: SpokenWordSyncState) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(state)
    }

    public static func decode(_ data: Data?) -> SpokenWordSyncState? {
        guard let data, !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(SpokenWordSyncState.self, from: data)
    }

    static func encodedSize(_ state: SpokenWordSyncState) -> Int? {
        encode(state)?.count
    }

    // MARK: Local records <-> registers

    /// The store's dictionaries and ledger as registers.
    public static func state(from records: SpokenWordLocalRecords) -> SpokenWordSyncState {
        var state = SpokenWordSyncState()
        let ledger = records.ledger

        for (songID, date) in ledger.positionClearedAt {
            state.positions[songID] = SpokenWordSyncRegister(value: nil, stamp: date)
        }
        for (songID, stored) in records.positions {
            let register = SpokenWordSyncRegister(
                value: SpokenWordSyncPosition(position: stored.position, duration: stored.duration),
                stamp: stored.updatedAt
            )
            state.positions[songID] = state.positions[songID].map { winner($0, register) } ?? register
        }

        for (songID, date) in ledger.unfinishedAt {
            state.finished[songID] = SpokenWordSyncRegister(value: nil, stamp: date)
        }
        for (songID, date) in records.finishedAt {
            let register = SpokenWordSyncRegister(value: true, stamp: date)
            state.finished[songID] = state.finished[songID].map { winner($0, register) } ?? register
        }

        for (songID, date) in ledger.overrideChangedAt where records.overrides[songID] == nil {
            state.overrides[songID] = SpokenWordSyncRegister(value: nil, stamp: date)
        }
        for (songID, kind) in records.overrides {
            // An override written before stamps existed counts as ancient, so
            // any explicit change elsewhere wins over it.
            let stamp = ledger.overrideChangedAt[songID] ?? .distantPast
            state.overrides[songID] = SpokenWordSyncRegister(value: kind, stamp: stamp)
        }

        for (bookID, date) in ledger.rateChangedAt where records.bookRates[bookID] == nil {
            state.rates[bookID] = SpokenWordSyncRegister(value: nil, stamp: date)
        }
        for (bookID, rate) in records.bookRates {
            let stamp = ledger.rateChangedAt[bookID] ?? .distantPast
            state.rates[bookID] = SpokenWordSyncRegister(value: rate, stamp: stamp)
        }

        for (bookID, date) in ledger.unarchivedAt {
            state.archived[bookID] = SpokenWordSyncRegister(value: nil, stamp: date)
        }
        for (songID, date) in ledger.podcastMarkChangedAt where !records.podcastSongIDs.contains(songID) {
            state.podcastMarks[songID] = SpokenWordSyncRegister(value: nil, stamp: date)
        }
        for songID in records.podcastSongIDs {
            let stamp = ledger.podcastMarkChangedAt[songID] ?? .distantPast
            state.podcastMarks[songID] = SpokenWordSyncRegister(value: true, stamp: stamp)
        }
        for (songID, date) in ledger.ambientMarkChangedAt where !records.ambientSongIDs.contains(songID) {
            state.ambientMarks[songID] = SpokenWordSyncRegister(value: nil, stamp: date)
        }
        for songID in records.ambientSongIDs {
            let stamp = ledger.ambientMarkChangedAt[songID] ?? .distantPast
            state.ambientMarks[songID] = SpokenWordSyncRegister(value: true, stamp: stamp)
        }
        for (key, date) in ledger.excludedMarkChangedAt where !records.excludedFolderTags.contains(key) {
            state.excludedMarks[key] = SpokenWordSyncRegister(value: nil, stamp: date)
        }
        for key in records.excludedFolderTags {
            let stamp = ledger.excludedMarkChangedAt[key] ?? .distantPast
            state.excludedMarks[key] = SpokenWordSyncRegister(value: true, stamp: stamp)
        }
        for (key, date) in ledger.folderOnlyMarkChangedAt where !records.folderOnlyTags.contains(key) {
            state.folderOnlyMarks[key] = SpokenWordSyncRegister(value: nil, stamp: date)
        }
        for key in records.folderOnlyTags {
            let stamp = ledger.folderOnlyMarkChangedAt[key] ?? .distantPast
            state.folderOnlyMarks[key] = SpokenWordSyncRegister(value: true, stamp: stamp)
        }
        for (bookID, date) in records.archivedAt {
            let register = SpokenWordSyncRegister(value: true, stamp: date)
            state.archived[bookID] = state.archived[bookID].map { winner($0, register) } ?? register
        }

        for (bookmarkID, date) in ledger.bookmarkDeletedAt {
            state.bookmarks[bookmarkID] = SpokenWordSyncRegister(value: nil, stamp: date)
        }
        for bookmark in records.bookmarks.values.joined() {
            let key = bookmark.id.uuidString
            let register = SpokenWordSyncRegister(
                value: bookmark,
                stamp: ledger.bookmarkEditedAt[key] ?? bookmark.createdAt
            )
            state.bookmarks[key] = state.bookmarks[key].map { winner($0, register) } ?? register
        }
        return normalized(state)
    }

    /// Registers back into the store's dictionaries and ledger.
    public static func records(from state: SpokenWordSyncState) -> SpokenWordLocalRecords {
        var records = SpokenWordLocalRecords()
        for (songID, register) in state.positions {
            if let value = register.value {
                records.positions[songID] = .init(
                    position: value.position,
                    duration: value.duration,
                    updatedAt: register.stamp
                )
            } else {
                records.ledger.positionClearedAt[songID] = register.stamp
            }
        }
        for (songID, register) in state.finished {
            if register.value == true {
                records.finishedAt[songID] = register.stamp
            } else {
                records.ledger.unfinishedAt[songID] = register.stamp
            }
        }
        for (songID, register) in state.overrides {
            if let value = register.value { records.overrides[songID] = value }
            if register.stamp != .distantPast {
                records.ledger.overrideChangedAt[songID] = register.stamp
            }
        }
        for (bookID, register) in state.rates {
            if let value = register.value { records.bookRates[bookID] = value }
            if register.stamp != .distantPast {
                records.ledger.rateChangedAt[bookID] = register.stamp
            }
        }
        for (bookID, register) in state.archived {
            if register.value == true {
                records.archivedAt[bookID] = register.stamp
            } else {
                records.ledger.unarchivedAt[bookID] = register.stamp
            }
        }
        for (songID, register) in state.podcastMarks {
            if register.value == true { records.podcastSongIDs.insert(songID) }
            if register.stamp != .distantPast {
                records.ledger.podcastMarkChangedAt[songID] = register.stamp
            }
        }
        for (songID, register) in state.ambientMarks {
            if register.value == true { records.ambientSongIDs.insert(songID) }
            if register.stamp != .distantPast {
                records.ledger.ambientMarkChangedAt[songID] = register.stamp
            }
        }
        // 两台设备各自离线把同一个文件夹改成了环境音、其他、不放进资料库里的两样:后改的作数。落选的那份只留时刻,下次合并时
        // 就是一块墓碑。
        func isLater(_ other: [String: SpokenWordSyncRegister<Bool>], _ key: String, than stamp: Date) -> Bool {
            guard let mark = other[key], mark.value == true else { return false }
            return mark.stamp > stamp
        }
        for (key, register) in state.folderOnlyMarks {
            if register.stamp != .distantPast { records.ledger.folderOnlyMarkChangedAt[key] = register.stamp }
            guard register.value == true, !isLater(state.ambientMarks, key, than: register.stamp) else { continue }
            records.ambientSongIDs.remove(key)
            records.folderOnlyTags.insert(key)
        }
        for (key, register) in state.excludedMarks {
            if register.stamp != .distantPast { records.ledger.excludedMarkChangedAt[key] = register.stamp }
            guard register.value == true, !isLater(state.ambientMarks, key, than: register.stamp),
                  !isLater(state.folderOnlyMarks, key, than: register.stamp) else { continue }
            records.ambientSongIDs.remove(key)
            records.folderOnlyTags.remove(key)
            records.excludedFolderTags.insert(key)
        }
        for (key, register) in state.bookmarks {
            if let bookmark = register.value {
                records.bookmarks[bookmark.songID, default: []].append(bookmark)
                if register.stamp != bookmark.createdAt {
                    records.ledger.bookmarkEditedAt[key] = register.stamp
                }
            } else {
                records.ledger.bookmarkDeletedAt[key] = register.stamp
            }
        }
        for songID in records.bookmarks.keys {
            records.bookmarks[songID]?.sort {
                $0.position != $1.position ? $0.position < $1.position : $0.id.uuidString < $1.id.uuidString
            }
        }
        return records
    }
}

// MARK: - Kind corrections on disk and in iCloud

/// 修正记录写盘、上 iCloud 时的样子:每一条都写成没有播客、没有环境音的老版本也认得的值。
/// 播客写成有声书(老版本仍把它挡在音乐外),环境音与「其他」「不放进资料库」的文件夹写成音乐(老版本当普通音乐放,不会当成
/// 有声书),各另带一份清单(`podcastSongIDs` / `ambientSongIDs` / `folderOnlyTags` / `excludedFolderTags`),读回来时按清单还原。
public enum SpokenWordOverrideStorage {
    public static func storedValues(_ overrides: [String: ListeningContentKind]) -> [String: String] {
        overrides.mapValues(storedValue)
    }

    public static func storedValue(_ kind: ListeningContentKind) -> String {
        switch kind {
        case .podcast: ListeningContentKind.spokenWord.rawValue
        case .ambient, .folderOnly, .excluded: ListeningContentKind.music.rawValue
        case .music, .spokenWord: kind.rawValue
        }
    }

    public static func podcastIDs(_ overrides: [String: ListeningContentKind]) -> Set<String> {
        Set(overrides.lazy.filter { $0.value == .podcast }.map(\.key))
    }

    public static func ambientIDs(_ overrides: [String: ListeningContentKind]) -> Set<String> {
        Set(overrides.lazy.filter { $0.value == .ambient }.map(\.key))
    }

    /// 标成「不放进资料库」的文件夹标签的键。它只用在文件夹上,单曲没有这一项。
    public static func excludedFolderTags(_ overrides: [String: ListeningContentKind]) -> Set<String> {
        folderTags(.excluded, in: overrides)
    }

    /// 标成「其他」的文件夹标签的键。它也只用在文件夹上。
    public static func folderOnlyTags(_ overrides: [String: ListeningContentKind]) -> Set<String> {
        folderTags(.folderOnly, in: overrides)
    }

    private static func folderTags(_ kind: ListeningContentKind, in overrides: [String: ListeningContentKind]) -> Set<String> {
        Set(overrides.lazy.filter { $0.value == kind && SpokenWordFolderTag.isFolderKey($0.key) }.map(\.key))
    }

    /// 读回来:认不出的值丢掉(回到推断);清单只在写成有声书 / 音乐的那几条上生效。
    public static func overrides(
        from stored: [String: String],
        podcastSongIDs: Set<String>,
        ambientSongIDs: Set<String> = [],
        excludedFolderTags: Set<String> = [],
        folderOnlyTags: Set<String> = []
    ) -> [String: ListeningContentKind] {
        var result = stored.compactMapValues(ListeningContentKind.init(rawValue:))
        for songID in podcastSongIDs where result[songID] == .spokenWord {
            result[songID] = .podcast
        }
        for songID in ambientSongIDs where result[songID] == .music {
            result[songID] = .ambient
        }
        for key in folderOnlyTags where result[key] == .music && SpokenWordFolderTag.isFolderKey(key) {
            result[key] = .folderOnly
        }
        for key in excludedFolderTags where result[key] == .music && SpokenWordFolderTag.isFolderKey(key) {
            result[key] = .excluded
        }
        return result
    }
}
