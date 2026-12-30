import Foundation

/// 专用有声书 / 播客服务器（Audiobookshelf、Ting Reader）按「一本书 / 一档节目」入库的身份引用。
///
/// 扫描阶段只在本地目录写入一条书籍级代表行（不展开全书单集），打开详情页或起播时再按需分页向服务端取单集。
/// 代表行与按需取回的单集共用同一个 `serverBookKey`，确保书架卡片、详情页、播放器倍速、片头片尾跳过、收藏对账始终指向同一本书。
public struct ServerPagedBookReference: Equatable, Hashable, Sendable {
    public enum Provider: String, Equatable, Hashable, Sendable {
        case audiobookshelf
        case tingReader
    }

    public let provider: Provider
    public let sourceID: String
    public let itemID: String
    public let isPodcast: Bool

    public init(provider: Provider, sourceID: String, itemID: String, isPodcast: Bool = false) {
        self.provider = provider
        self.sourceID = sourceID
        self.itemID = itemID
        self.isPodcast = isPodcast
    }

    /// 归书键（`SpokenWordBook.id`）。代表行与单集行产出完全相同的键。
    public var serverBookKey: String {
        "\(provider.rawValue):\(sourceID):\(itemID)"
    }

    /// 该书在本地目录中的代表行 `Song.id`。
    public var catalogEntrySongID: String {
        switch provider {
        case .audiobookshelf:
            return AudiobookshelfAPIProtocol.catalogEntrySongID(
                sourceID: sourceID,
                itemID: itemID,
                kind: isPodcast ? .podcast : .book
            )
        case .tingReader:
            return TingReaderAPIProtocol.catalogEntrySongID(sourceID: sourceID, bookID: itemID)
        }
    }

    /// 仅当 `filePath` 是本地目录中的书籍/节目级代表行（尚未展开单集）时返回引用。
    public static func fromCatalogEntry(sourceID: String, filePath: String) -> Self? {
        if let abs = AudiobookshelfAPIProtocol.catalogEntryReference(from: filePath) {
            return Self(
                provider: .audiobookshelf,
                sourceID: sourceID,
                itemID: abs.itemID,
                isPodcast: abs.kind == .podcast
            )
        }
        if let tr = TingReaderAPIProtocol.catalogEntryReference(from: filePath) {
            return Self(
                provider: .tingReader,
                sourceID: sourceID,
                itemID: tr.bookID,
                isPodcast: tr.isPodcast
            )
        }
        return nil
    }

    /// 同时识别书籍级代表行与单集路径，使按需取回的单集与目录代表行落入同一个 `serverBookKey`。
    public static func fromAnyPath(sourceID: String, filePath: String) -> Self? {
        if let catalog = fromCatalogEntry(sourceID: sourceID, filePath: filePath) {
            return catalog
        }
        if let track = AudiobookshelfAPIProtocol.trackReference(from: filePath) {
            let isPodcast: Bool
            if case .episode = track.kind { isPodcast = true } else { isPodcast = false }
            return Self(provider: .audiobookshelf, sourceID: sourceID, itemID: track.itemID, isPodcast: isPodcast)
        }
        if let track = TingReaderAPIProtocol.trackReference(from: filePath) {
            return Self(provider: .tingReader, sourceID: sourceID, itemID: track.bookID, isPodcast: false)
        }
        return nil
    }

    /// 从 `serverBookKey`（`SpokenWordBook.id`）反解引用。
    public static func fromBookID(_ bookID: String, isPodcast: Bool = false) -> Self? {
        for provider in [Provider.audiobookshelf, .tingReader] {
            let prefix = provider.rawValue + ":"
            guard bookID.hasPrefix(prefix) else { continue }
            let rest = bookID.dropFirst(prefix.count)
            guard let colon = rest.firstIndex(of: ":") else { continue }
            let sourceID = String(rest[..<colon])
            let itemID = String(rest[rest.index(after: colon)...])
            guard !sourceID.isEmpty, !itemID.isEmpty else { continue }
            return Self(provider: provider, sourceID: sourceID, itemID: itemID, isPodcast: isPodcast)
        }
        return nil
    }

    /// `SpokenWordBook` 是否仅包含一条未展开的服务端书籍/节目代表行。
    public static func catalogOnlyReference(for book: SpokenWordBook) -> Self? {
        guard book.items.count == 1, let only = book.items.first else { return nil }
        return fromCatalogEntry(sourceID: only.sourceID, filePath: only.fileName)
    }

    /// 路径是否为 Audiobookshelf / Ting Reader 的合成路径（代表行或单集行），不可当作普通文件名猜章节号。
    public static func isSyntheticServerPath(_ path: String) -> Bool {
        AudiobookshelfAPIProtocol.trackReference(from: path) != nil
            || AudiobookshelfAPIProtocol.catalogEntryReference(from: path) != nil
            || TingReaderAPIProtocol.trackReference(from: path) != nil
            || TingReaderAPIProtocol.catalogEntryReference(from: path) != nil
    }
}

/// 按需分页读取单本书或单档节目章节/单集的一页结果。
public struct ServerBookChapterPage: Sendable, Equatable {
    public static let defaultPageSize = 100

    public struct PageRange: Identifiable, Equatable, Sendable {
        public let offset: Int
        public let count: Int
        public var id: Int { offset }
        public var startNumber: Int { offset + 1 }
        public var endNumber: Int { offset + max(1, count) }
        public var label: String { count == 1 ? "\(startNumber)" : "\(startNumber)–\(endNumber)" }
        public var chapterTitle: String {
            count == 1 ? SpokenWordNaming.numbered(startNumber) : PMString("spoken_word_chapter_range_format", label)
        }

        public func contains(index: Int) -> Bool {
            index >= offset && index < offset + count
        }

        public init(offset: Int, count: Int) {
            self.offset = offset
            self.count = count
        }
    }

    public struct ProgressRecord: Sendable, Equatable {
        public let songID: String
        public let position: TimeInterval
        public let duration: TimeInterval
        public let isFinished: Bool
        public let updatedAt: Date
        public let chapterIndex: Int?

        public init(
            songID: String, position: TimeInterval, duration: TimeInterval, isFinished: Bool, updatedAt: Date,
            chapterIndex: Int? = nil
        ) {
            self.songID = songID
            self.position = position
            self.duration = duration
            self.isFinished = isFinished
            self.updatedAt = updatedAt
            self.chapterIndex = chapterIndex
        }
    }

    public let offset: Int
    public let limit: Int
    public let totalCount: Int
    public let totalDuration: TimeInterval
    // crash-pattern: allow library-array-property single bounded page of chapters for one opened audiobook
    public let songs: [Song]
    public let embeddedChapters: [MediaChapter]
    public let progressRecords: [ProgressRecord]
    public let resumeSongID: String?
    public let resumeChapterIndex: Int?

    public init(
        offset: Int,
        limit: Int,
        totalCount: Int,
        totalDuration: TimeInterval = 0,
        songs: [Song],
        embeddedChapters: [MediaChapter] = [],
        progressRecords: [ProgressRecord] = [],
        resumeSongID: String? = nil,
        resumeChapterIndex: Int? = nil
    ) {
        self.offset = max(0, offset)
        self.limit = max(1, limit)
        self.totalCount = max(songs.count, totalCount)
        self.totalDuration = max(0, totalDuration)
        self.songs = songs
        self.embeddedChapters = embeddedChapters
        self.progressRecords = progressRecords
        self.resumeSongID = resumeSongID
        self.resumeChapterIndex = resumeChapterIndex
    }

    public var nextOffset: Int? {
        let end = offset + songs.count
        guard !songs.isEmpty, end < totalCount else { return nil }
        return end
    }

    public var resumeIndex: Int? {
        if let resumeSongID, let local = songs.firstIndex(where: { $0.id == resumeSongID }) {
            return offset + local
        }
        return resumeChapterIndex.flatMap { (0..<totalCount).contains($0) ? $0 : nil }
    }

    public static func pageOffset(containingIndex index: Int, pageSize: Int = defaultPageSize) -> Int {
        let size = max(1, pageSize)
        return (max(0, index) / size) * size
    }

    public static func pageRanges(totalCount: Int, pageSize: Int = defaultPageSize) -> [PageRange] {
        let size = max(1, pageSize)
        guard totalCount > size else { return [] }
        var ranges: [PageRange] = []
        ranges.reserveCapacity((totalCount + size - 1) / size)
        var start = 0
        while start < totalCount {
            let count = min(size, totalCount - start)
            ranges.append(PageRange(offset: start, count: count))
            start += count
        }
        return ranges
    }
}

/// 按书记住最近一次播放或从服务端同步到的单集续播锚点（不入曲库表，只存 `UserDefaults` 有界字典）。
public enum ServerPagedBookResumeStore {
    public struct Anchor: Codable, Equatable, Sendable {
        public var chapterSongID: String
        public var chapterIndex: Int?
        public var updatedAt: TimeInterval

        public init(chapterSongID: String, chapterIndex: Int? = nil, updatedAt: TimeInterval) {
            self.chapterSongID = chapterSongID
            self.chapterIndex = chapterIndex
            self.updatedAt = updatedAt
        }
    }

    private static let defaultsKey = "primuse.spokenWord.pagedBookResumeAnchors.v1"
    private static let maxEntries = 512
    @MainActor private static var cached: (data: Data, anchors: [String: Anchor])?

    @MainActor
    public static func anchor(forBookKey bookKey: String, defaults: UserDefaults = .standard) -> Anchor? {
        loadAll(from: defaults)[bookKey]
    }

    @MainActor
    public static func record(
        bookKey: String,
        chapterSongID: String,
        chapterIndex: Int? = nil,
        updatedAt: Date = Date(),
        defaults: UserDefaults = .standard
    ) {
        var all = loadAll(from: defaults)
        let incomingTime = updatedAt.timeIntervalSinceReferenceDate
        if let existing = all[bookKey], existing.updatedAt > incomingTime {
            return
        }
        let previous = all[bookKey]
        let index = chapterIndex ?? (previous?.chapterSongID == chapterSongID ? previous?.chapterIndex : nil)
        let anchor = Anchor(chapterSongID: chapterSongID, chapterIndex: index, updatedAt: incomingTime)
        guard anchor != previous else { return }
        all[bookKey] = anchor
        if all.count > maxEntries {
            let trimmed = all.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(maxEntries)
            all = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: defaultsKey)
            cached = (data, all)
        }
    }

    @MainActor
    private static func loadAll(from defaults: UserDefaults) -> [String: Anchor] {
        // 「继续收听」同时绘制多本书，只在保存内容改变时解码一次。
        guard let data = defaults.data(forKey: defaultsKey) else { return [:] }
        if let cached, cached.data == data { return cached.anchors }
        guard let decoded = try? JSONDecoder().decode([String: Anchor].self, from: data) else { return [:] }
        cached = (data, decoded)
        return decoded
    }
}

/// 一次展示所需的全书统计。更新播放头只替换当前章的贡献，不重复扫描听过的章节。
public struct ServerPagedBookProgress: Hashable, Sendable {
    public let offset: Int
    public let totalCount: Int
    public let totalDuration: TimeInterval
    public let finishedCount: Int
    public let resumeIndex: Int?
    fileprivate let fractionByTime: Bool
    public let fraction: Double

    public var remaining: TimeInterval? {
        fractionByTime ? max(0, totalDuration * (1 - fraction)) : nil
    }

    /// 续听可能在别的页，未开始或整本听完时从第一章开始。
    public func needsPlaybackPage(targetID: String?, songs: [Song]) -> Bool {
        if let targetID { return !songs.contains { $0.id == targetID } }
        return !songs.indices.contains((resumeIndex ?? 0) - offset)
    }

    func summary(for item: SpokenWordBookItem, index: Int, position: TimeInterval, duration: TimeInterval) -> SpokenWordNowPlayingSummary {
        let length = duration > 0 ? duration : item.duration
        var live = fraction
        if !item.isFinished, length > 0, finishedCount < totalCount {
            let delta = min(1, position / length) - item.fractionComplete
            live += delta * (fractionByTime ? length / totalDuration : 1 / Double(totalCount))
        }
        live = min(1, max(0, live))
        return SpokenWordNowPlayingSummary(
            partIndex: offset + index + 1, partCount: totalCount,
            bookFraction: live, bookRemaining: fractionByTime ? totalDuration * (1 - live) : nil
        )
    }
}

/// 只索引这一本书有收听记录的章节。翻页不保留旧页的 Song，也不把跳过的章节算作已听完。
public struct ServerPagedBookProgressIndex {
    private struct Chapter {
        var duration: TimeInterval
        var index: Int?
    }
    private var heard: [String: Chapter] = [:]

    public init() {}

    public mutating func include(_ page: ServerBookChapterPage, progress: (String) -> SpokenWordItemProgress) {
        let resumeIndex = page.resumeIndex
        for record in page.progressRecords {
            let ordinal = record.chapterIndex ?? (record.songID == page.resumeSongID ? resumeIndex : nil)
            remember(record.songID, duration: record.duration, index: ordinal, state: progress(record.songID))
        }
        for (local, song) in page.songs.enumerated() {
            remember(song.id, duration: song.duration, index: page.offset + local, state: progress(song.id))
        }
    }

    /// 仅在起播页已全部听完时查找下一章，不为查找进度逐页取目录。
    public func firstUnfinishedIndex(totalCount: Int, progress: (String) -> SpokenWordItemProgress) -> Int? {
        var finished = IndexSet()
        for (id, chapter) in heard {
            if let i = chapter.index, (0..<totalCount).contains(i), progress(id).finishedAt != nil { finished.insert(i) }
        }
        let first = Self.firstGap(in: finished)
        return first < totalCount ? first : nil
    }

    private static func firstGap(in indices: IndexSet) -> Int {
        indices.first == 0 ? (indices.rangeView.first?.upperBound ?? 0) : 0
    }

    private mutating func remember(_ id: String, duration: TimeInterval, index: Int?, state: SpokenWordItemProgress) {
        guard state.finishedAt != nil || state.position != nil else {
            heard[id] = nil
            return
        }
        let previous = heard[id]
        let length = duration > 0 ? duration : (previous?.duration ?? state.knownDuration ?? 0)
        heard[id] = Chapter(duration: length, index: index ?? previous?.index)
    }

    public mutating func project(
        _ window: SpokenWordBook, offset: Int, totalCount: Int, totalDuration: TimeInterval,
        catalog: SpokenWordItemProgress, anchor: ServerPagedBookResumeStore.Anchor?,
        progress: (String) -> SpokenWordItemProgress
    ) -> SpokenWordBook {
        guard totalCount > 1 else { return window }
        for (local, item) in window.items.enumerated() {
            remember(item.id, duration: item.duration, index: offset + local, state: progress(item.id))
        }
        var finished = 0
        var finishedIndices = IndexSet()
        var seconds = 0.0
        var units = 0.0
        var timed = totalDuration.isFinite && totalDuration > 0
        var latest = catalog.positionUpdatedAt ?? catalog.finishedAt
        var resumeID: String?
        var resumeIndex: Int?
        var resumeTime = -Double.infinity
        if let anchor, anchor.chapterIndex.map({ (0..<totalCount).contains($0) }) ?? true {
            let state = progress(anchor.chapterSongID)
            // 翻页后才落盘的播放位置也要计入总进度。
            remember(anchor.chapterSongID, duration: 0, index: anchor.chapterIndex, state: state)
            if state.finishedAt == nil || state.position != nil {
                resumeID = anchor.chapterSongID
                resumeIndex = anchor.chapterIndex ?? heard[anchor.chapterSongID]?.index
                resumeTime = anchor.updatedAt
                latest = max(latest ?? .distantPast, Date(timeIntervalSinceReferenceDate: resumeTime))
            }
        }
        for (id, chapter) in heard {
            if let index = chapter.index, index >= totalCount { continue }
            let state = progress(id)
            guard state.finishedAt != nil || state.position != nil else { continue }
            if let stamp = state.positionUpdatedAt, stamp.timeIntervalSinceReferenceDate > resumeTime {
                resumeTime = stamp.timeIntervalSinceReferenceDate
                resumeID = id
                resumeIndex = chapter.index
            }
            latest = max(latest ?? .distantPast, state.finishedAt ?? .distantPast, state.positionUpdatedAt ?? .distantPast)
            let length = chapter.duration > 0 ? chapter.duration : (state.knownDuration ?? 0)
            if length <= 0 || !length.isFinite { timed = false }
            if state.finishedAt != nil {
                finished += 1
                if let index = chapter.index { finishedIndices.insert(index) }
                units += 1
                seconds += length
            } else if let position = state.position, position.isFinite, length > 0 {
                let time = min(length, max(0, position))
                seconds += time
                units += time / length
            }
        }
        if catalog.finishedAt != nil { finished = totalCount }
        let complete = finished >= totalCount
        var fraction = timed ? seconds / totalDuration : units / Double(totalCount)
        if units == 0, resumeID == nil, let position = catalog.position, let length = catalog.knownDuration, length > 0 {
            fraction = position / length
        }
        if complete {
            fraction = 1
            if let id = resumeID, progress(id).position == nil {
                resumeID = nil
                resumeIndex = nil
            }
        } else if resumeID == nil {
            let first = Self.firstGap(in: finishedIndices)
            if window.items.indices.contains(first - offset) { resumeID = window.items[first - offset].id }
            if first > 0 { resumeIndex = first }
        }
        return SpokenWordBook(
            id: window.id, title: window.title, author: window.author, items: window.items,
            resumeItemID: resumeID, lastListenedAt: latest,
            pagedProgress: ServerPagedBookProgress(
                offset: offset, totalCount: totalCount, totalDuration: max(0, totalDuration),
                finishedCount: min(totalCount, finished), resumeIndex: resumeIndex,
                fractionByTime: timed, fraction: min(1, max(0, fraction))
            )
        )
    }
}
