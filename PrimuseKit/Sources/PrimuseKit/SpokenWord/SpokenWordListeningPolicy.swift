import Foundation

// MARK: - Bookmarks

/// A position inside a spoken-word item the listener wants to come back to:
/// a passage to quote, the place a chapter really started, where they dozed
/// off. Unlike the single resume position it is explicit and there can be
/// many per item.
public struct SpokenWordBookmark: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var songID: String
    public var position: TimeInterval
    /// What the listener typed, or the chapter title / time it was made at.
    public var title: String
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        songID: String,
        position: TimeInterval,
        title: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.songID = songID
        self.position = position
        self.title = title
        self.createdAt = createdAt
    }
}

public enum SpokenWordBookmarkPolicy {
    /// More than this per item is a table of contents, not bookmarks; the
    /// oldest is dropped so the store cannot grow without bound.
    public static let maximumPerItem = 50

    /// Two bookmarks this close together are the same place pressed twice.
    public static let duplicateTolerance: TimeInterval = 2

    /// Inserts a bookmark keeping the list ordered by position, collapsing a
    /// press within `duplicateTolerance` of an existing mark into that mark.
    public static func inserting(
        _ bookmark: SpokenWordBookmark,
        into bookmarks: [SpokenWordBookmark]
    ) -> [SpokenWordBookmark] {
        guard bookmark.position.isFinite, bookmark.position >= 0 else { return bookmarks }
        if bookmarks.contains(where: { abs($0.position - bookmark.position) <= duplicateTolerance }) {
            return bookmarks
        }
        var result = bookmarks
        result.append(bookmark)
        result.sort { $0.position < $1.position }
        if result.count > maximumPerItem {
            // Drop the oldest, not the first by position: the listener keeps
            // what they marked most recently.
            let oldest = result.min { $0.createdAt < $1.createdAt }
            result.removeAll { $0.id == oldest?.id }
        }
        return result
    }
}

// MARK: - Playback rate

/// Spoken word is listened to faster than music is: 1.25× or 1.5× is the
/// normal setting for a book, and it must not carry over to the next song.
/// The two rates are therefore separate settings, and which one the engine
/// runs at follows the item that is playing.
public enum SpokenWordPlaybackRatePolicy {
    public static let minimumRate: Float = 0.5
    public static let maximumRate: Float = 3.0
    public static let presets: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    public static let sliderStops: [Float] = [
        0.5, 0.6, 0.7, 0.75,
        0.8, 0.85, 0.9, 0.95, 1.0,
        1.05, 1.1, 1.15, 1.2, 1.25, 1.3, 1.35, 1.4, 1.45, 1.5,
        1.6, 1.7, 1.8, 1.9, 2.0,
        2.25, 2.5, 2.75, 3.0,
    ]

    public static func clamped(_ rate: Float) -> Float {
        guard rate.isFinite else { return 1 }
        return min(maximumRate, max(minimumRate, rate))
    }

    public static func clampedEngineRate(_ rate: Float, isSpokenWord: Bool) -> Float {
        isSpokenWord ? clamped(rate) : VarispeedPolicy.clampedRate(rate)
    }

    public static func nearestSliderIndex(for rate: Float) -> Int {
        let clampedRate = clamped(rate)
        var bestIndex = 0
        var bestDistance = Float.greatestFiniteMagnitude
        for (index, stop) in sliderStops.enumerated() {
            let distance = abs(stop - clampedRate)
            if distance < bestDistance {
                bestDistance = distance
                bestIndex = index
            }
        }
        return bestIndex
    }

    public static func rate(forSliderIndex index: Int) -> Float {
        guard !sliderStops.isEmpty else { return 1 }
        return sliderStops[min(max(index, 0), sliderStops.count - 1)]
    }

    public static func adjacentSliderStop(to rate: Float, faster: Bool) -> Float? {
        let current = clamped(rate)
        let tolerance: Float = 0.001
        return faster
            ? sliderStops.first { $0 > current + tolerance }
            : sliderStops.last { $0 < current - tolerance }
    }

    /// The rate the engine should run at right now.
    /// - Parameter rateAllowed: false when the output path cannot time-stretch
    ///   (high-fidelity passthrough), where everything plays at 1×.
    public static func effectiveRate(
        isSpokenWord: Bool,
        musicRate: Float,
        spokenWordRate: Float,
        rateAllowed: Bool
    ) -> Float {
        guard rateAllowed else { return 1 }
        return isSpokenWord ? clamped(spokenWordRate) : VarispeedPolicy.clampedRate(musicRate)
    }

    /// 一档一档地调(全屏文稿菜单里的减、加):往快取比当前快的第一档,往慢取比当前慢的最后一档。
    /// 当前值不在档位上(在别处存下的 1.1×)时就落到相邻的那一档;已经到头是 nil。
    public static func adjacentPreset(to rate: Float, faster: Bool) -> Float? {
        let current = clamped(rate)
        let tolerance: Float = 0.001
        return faster
            ? presets.first { $0 > current + tolerance }
            : presets.last { $0 < current - tolerance }
    }

    /// 车机上那颗速度键(#423):每按一次快一档,最快之后回到最慢一档。
    /// 不在档位上的值照 `adjacentPreset` 落到比它快的那一档。
    public static func cycledPreset(after rate: Float) -> Float {
        adjacentPreset(to: rate, faster: true) ?? presets.first ?? 1
    }

    public static func label(for rate: Float) -> String {
        let rounded = (rate * 100).rounded() / 100
        if rounded == rounded.rounded() {
            return String(format: "%.0f×", rounded)
        }
        var text = String(format: "%.2f", rounded)
        while text.hasSuffix("0") { text.removeLast() }
        return text + "×"
    }
}

// MARK: - Skip intervals

extension SpokenWordSkipPolicy {
    /// The intervals SF Symbols has a `goforward.N` / `gobackward.N` glyph
    /// for, which is what the transport draws.
    public static let allowedIntervals: [Int] = [5, 10, 15, 30, 45, 60, 90]

    /// Snaps a stored value to the nearest allowed interval so a hand-edited
    /// or future value still has a glyph.
    public static func clampedInterval(_ seconds: Int) -> Int {
        allowedIntervals.min {
            abs($0 - seconds) < abs($1 - seconds)
                || (abs($0 - seconds) == abs($1 - seconds) && $0 < $1)
        } ?? Int(forwardInterval)
    }

    public static func symbolName(forward: Bool, interval seconds: Int) -> String {
        let interval = clampedInterval(seconds)
        return (forward ? "goforward." : "gobackward.") + String(interval)
    }
}

// MARK: - Sleep at chapter end

/// "Stop after this chapter": the timer is armed on the chapter the play head
/// is in and fires the moment the head leaves it forwards. Leaving backwards
/// (the listener rewound into the previous chapter) keeps the timer armed on
/// the original chapter so it still stops where they asked.
public enum SpokenWordChapterSleepPolicy {
    public static func shouldStop(
        lockedChapterIndex: Int,
        currentChapterIndex: Int?
    ) -> Bool {
        guard let currentChapterIndex else { return false }
        return currentChapterIndex > lockedChapterIndex
    }
}

// MARK: - Books

/// One spoken-word item as the book grouping sees it. Deliberately not the
/// library's `Song`: the grouping is pure and runs wherever it is handed a
/// list.
public struct SpokenWordBookItem: Hashable, Sendable {
    var serverBookKey: String?
    var catalogChapterCount: Int?
    var hasUserEditedMetadata = false
    public var id: String
    public var title: String
    public var albumTitle: String?
    public var albumArtist: String?
    public var artist: String?
    public var discNumber: Int?
    public var trackNumber: Int?
    public var duration: TimeInterval
    /// The item's path inside its source. Also what orders chapters when
    /// tags do not, and — with `sourceID` — the folder that holds a book
    /// whose files carry no usable album tag.
    public var fileName: String
    public var sourceID: String
    /// Where the listener is in this item, if they are part way through —
    /// also on a finished item being heard again, which stays finished.
    public var position: TimeInterval?
    public var positionUpdatedAt: Date?
    /// When the item was listened to the end, if it was.
    public var finishedAt: Date?
    /// When the file came into the library, as far as can be told. What a
    /// local podcast's episodes are dated and sorted by; books ignore it.
    public var addedAt: Date?

    public init(
        id: String,
        title: String,
        albumTitle: String? = nil,
        albumArtist: String? = nil,
        artist: String? = nil,
        discNumber: Int? = nil,
        trackNumber: Int? = nil,
        duration: TimeInterval,
        fileName: String = "",
        sourceID: String = "",
        position: TimeInterval? = nil,
        positionUpdatedAt: Date? = nil,
        finishedAt: Date? = nil,
        addedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.albumTitle = albumTitle
        self.albumArtist = albumArtist
        self.artist = artist
        self.discNumber = discNumber
        self.trackNumber = trackNumber
        self.duration = duration
        self.fileName = fileName
        self.sourceID = sourceID
        self.position = position
        self.positionUpdatedAt = positionUpdatedAt
        self.finishedAt = finishedAt
        self.addedAt = addedAt
    }

    public var isFinished: Bool { finishedAt != nil }
    public var isInProgress: Bool { position != nil && !isFinished }

    public var fractionComplete: Double {
        if isFinished { return 1 }
        guard let position, duration > 0 else { return 0 }
        return min(1, max(0, position / duration))
    }
}

/// Shared by a full book and a shelf card that doesn't retain its chapters.
public protocol SpokenWordShelfBook: Identifiable<String> {
    var title: String { get }
    /// The title the files carry, when a card's `title` is the one shown
    /// (`SpokenWordNaming`). The shelf sorts by it and Siri answers to it too.
    var taggedTitle: String { get }
    var author: String? { get }
    var isInProgress: Bool { get }
    var lastListenedAt: Date? { get }
}

extension SpokenWordShelfBook {
    public var taggedTitle: String { title }
}

/// A book, series or lecture course: the items that share an album, in the
/// order they are meant to be heard, with where the listener is in it.
public struct SpokenWordBook: SpokenWordShelfBook, Hashable, Sendable {
    public let id: String
    public let title: String
    public let author: String?
    public let items: [SpokenWordBookItem]
    /// The item "continue" starts from, or nil when every item is finished
    /// and none is being heard again.
    public let resumeItemID: String?
    public let lastListenedAt: Date?

    /// 远程长书的 items 仅供目录和播放队列使用，书上的统计覆盖所有章节。
    public internal(set) var pagedProgress: ServerPagedBookProgress?
    /// 书架的服务端代表行只有整书进度，不能把目录报告的章数当作可逐章操作的条目数。
    public var catalogChapterCount: Int? {
        guard pagedProgress == nil, items.count == 1, let count = items.first?.catalogChapterCount,
              count > 0 else { return nil }
        return count
    }
    public var chapterCount: Int { pagedProgress?.totalCount ?? items.count }
    public var finishedCount: Int { pagedProgress?.finishedCount ?? items.filter(\.isFinished).count }
    public var totalDuration: TimeInterval { pagedProgress?.totalDuration ?? items.reduce(0) { $0 + max(0, $1.duration) } }
    public var isFinished: Bool { chapterCount > 0 && finishedCount == chapterCount }
    public func chapterNumber(at index: Int) -> Int { (pagedProgress?.offset ?? 0) + index + 1 }
    /// Started and not finished: what the "continue listening" shelf shows.
    public var isInProgress: Bool { lastListenedAt != nil && !isFinished }
    /// Whether playing it picks up mid-way: in progress, or finished and
    /// being heard again. Decides "continue" over "start".
    public var canContinue: Bool {
        if pagedProgress != nil, isFinished { return resumeItemID != nil }
        return isInProgress || resumeItem?.position != nil
    }

    public var resumeItem: SpokenWordBookItem? {
        guard let resumeItemID else { return nil }
        return items.first { $0.id == resumeItemID }
    }

    /// Overall progress through the book: finished items count whole, the
    /// item being listened to counts by its own fraction, by duration where
    /// it is known so a two-minute preface does not weigh like a two-hour
    /// chapter.
    public var fractionComplete: Double {
        if let pagedProgress { return pagedProgress.fraction }
        guard !items.isEmpty else { return 0 }
        let total = totalDuration
        if total > 0, items.allSatisfy({ $0.duration > 0 }) {
            let done = items.reduce(0.0) { $0 + $1.duration * $1.fractionComplete }
            return min(1, max(0, done / total))
        }
        let done = items.reduce(0.0) { $0 + $1.fractionComplete }
        return min(1, max(0, done / Double(items.count)))
    }

    /// Time left, for the shelf: nil when a duration is unknown.
    public var remainingDuration: TimeInterval? {
        if let pagedProgress { return pagedProgress.remaining }
        guard items.allSatisfy({ $0.duration > 0 }) else { return nil }
        return items.reduce(0.0) { $0 + $1.duration * (1 - $1.fractionComplete) }
    }
}

public enum SpokenWordBookGrouping {
    /// Groups items into books.
    ///
    /// Tags decide first: items sharing an album title (chapter numbering
    /// stripped from it) and album artist form one book. The folder decides
    /// what tags cannot: items with no usable album join the one book their
    /// folder holds, or form a book named after the folder. See
    /// `SpokenWordBookGroupingRules` for the exact rules.
    ///
    /// Within a book the order is disc, track, then path — the order the
    /// files were numbered in — and never the position, so a rewind does not
    /// reorder chapters. A server catalogue's paths are item ids, so its
    /// chapters go by title after the track instead. When the track tags do
    /// not give every chapter a place of its own (one is missing, two share
    /// one) and every chapter's name carries a number, the names alone decide:
    /// "0-1" goes before "1-5" even when its track tag was 0, read as none.
    /// A book holding files renamed after tagging goes by path alone: its
    /// track tags count two releases (rule 6 of `SpokenWordBookGroupingRules`).
    /// A book the listener gave an order of its own (by title, or dragged;
    /// `chapterOrders`, by book id) takes that order last.
    /// Books come back with the ones being listened to first, most recent
    /// first, then the rest by title.
    public static func books(
        from items: [SpokenWordBookItem],
        catalogSourceIDs: Set<String> = SpokenWordBookSourcePaths.catalogSourceIDs,
        chapterOrders: SpokenWordBookChapterOrders.Table = SpokenWordBookChapterOrders.current
    ) -> [SpokenWordBook] {
        let assignment = SpokenWordBookGroupingRules.assign(items, catalogSourceIDs: catalogSourceIDs)
        var groups: [String: [SpokenWordBookItem]] = [:]
        var order: [String] = []
        for item in items {
            guard let key = assignment.bookIDs[item.id] else { continue }
            if groups[key] == nil { order.append(key) }
            // A file renamed after tagging is listed by its file name (rule 6).
            if !item.hasUserEditedMetadata, let title = assignment.displayTitles[item.id] {
                var renamed = item
                renamed.title = title
                groups[key, default: []].append(renamed)
            } else {
                groups[key, default: []].append(item)
            }
        }

        let books = order.map { key -> SpokenWordBook in
            let group = groups[key] ?? []
            let members: [SpokenWordBookItem]
            if assignment.pathOrderedBookIDs.contains(key) {
                members = group.sorted(by: pathOrder)
            } else if goesByName(group, assignment: assignment, catalogSourceIDs: catalogSourceIDs) {
                members = group.sorted {
                    folderThenNameOrder(
                        $0, $1, discs: assignment.derivedDiscs, ranges: assignment.derivedRanges,
                        catalogSourceIDs: catalogSourceIDs
                    )
                }
            } else {
                members = group.sorted {
                    chapterOrder(
                        $0, $1, discs: assignment.derivedDiscs, ranges: assignment.derivedRanges,
                        catalogSourceIDs: catalogSourceIDs
                    )
                }
            }
            return makeBook(
                id: key,
                items: SpokenWordChapterOrderPolicy.ordered(members, settings: chapterOrders[key]),
                title: assignment.titles[key]
            )
        }
        return books.sorted(by: shelfOrder)
    }

    public struct PreplacedItem: Sendable {
        public var item: SpokenWordBookItem
        public var bookID: String
        public var displayTitle: String?
        public var bookTitle: String?

        public init(
            item: SpokenWordBookItem,
            bookID: String,
            displayTitle: String? = nil,
            bookTitle: String? = nil
        ) {
            self.item = item
            self.bookID = bookID
            self.displayTitle = displayTitle
            self.bookTitle = bookTitle
        }
    }

    /// Builds books directly from precomputed catalog book placement (`songBook` + `book`)
    /// without re-running `SpokenWordBookGroupingRules.assign` across the library.
    public static func books(
        fromPreplaced entries: [PreplacedItem],
        catalogSourceIDs: Set<String> = SpokenWordBookSourcePaths.catalogSourceIDs,
        chapterOrders: SpokenWordBookChapterOrders.Table = SpokenWordBookChapterOrders.current
    ) -> [SpokenWordBook] {
        guard !entries.isEmpty else { return [] }
        var groups: [String: [SpokenWordBookItem]] = [:]
        var order: [String] = []
        var titles: [String: String] = [:]
        var pathOrderedBookIDs: Set<String> = []
        for entry in entries {
            let key = entry.bookID
            if groups[key] == nil { order.append(key) }
            if let bookTitle = entry.bookTitle, titles[key] == nil {
                titles[key] = bookTitle
            }
            if let displayTitle = entry.displayTitle {
                pathOrderedBookIDs.insert(key)
                var renamed = entry.item
                if !renamed.hasUserEditedMetadata { renamed.title = displayTitle }
                groups[key, default: []].append(renamed)
            } else {
                groups[key, default: []].append(entry.item)
            }
        }

        let books = order.map { key -> SpokenWordBook in
            let group = groups[key] ?? []
            let members: [SpokenWordBookItem]
            if pathOrderedBookIDs.contains(key) {
                members = group.sorted(by: pathOrder)
            } else {
                var derivedDiscs: [String: Int] = [:]
                var derivedRanges: [String: Int] = [:]
                for item in group where !catalogSourceIDs.contains(item.sourceID) {
                    if let folder = SpokenWordBookGroupingRules.folder(of: item, catalogSourceIDs: catalogSourceIDs) {
                        if let disc = folder.disc { derivedDiscs[item.id] = disc }
                        if let start = folder.rangeStart { derivedRanges[item.id] = start }
                    }
                }
                var assignment = SpokenWordBookGroupingRules.Assignment()
                assignment.derivedDiscs = derivedDiscs
                assignment.derivedRanges = derivedRanges
                if goesByName(group, assignment: assignment, catalogSourceIDs: catalogSourceIDs) {
                    members = group.sorted {
                        folderThenNameOrder(
                            $0, $1, discs: derivedDiscs, ranges: derivedRanges,
                            catalogSourceIDs: catalogSourceIDs
                        )
                    }
                } else {
                    members = group.sorted {
                        chapterOrder(
                            $0, $1, discs: derivedDiscs, ranges: derivedRanges,
                            catalogSourceIDs: catalogSourceIDs
                        )
                    }
                }
            }
            return makeBook(
                id: key,
                items: SpokenWordChapterOrderPolicy.ordered(members, settings: chapterOrders[key]),
                title: titles[key]
            )
        }
        return books.sorted(by: shelfOrder)
    }

    /// `book` with its items' listening progress brought up to date, as
    /// `books(from:)` would build it from the updated items. Grouping and
    /// chapter order never read progress, so the items keep their places and
    /// only what progress decides (where to continue, when it was last heard)
    /// is worked out again. `update` must keep each item's id and the fields
    /// the grouping reads.
    public static func updatingProgress(
        of book: SpokenWordBook,
        _ update: (SpokenWordBookItem) -> SpokenWordBookItem
    ) -> SpokenWordBook {
        guard !book.items.isEmpty else { return book }
        return makeBook(id: book.id, items: book.items.map(update), title: book.title)
    }

    /// Which book each item belongs to, by item id — the ids `books(from:)`
    /// gives. Cheaper than building the books when only membership matters
    /// (the player finding the book of the item it plays, a count).
    public static func bookIDs(for items: [SpokenWordBookItem]) -> [String: String] {
        SpokenWordBookGroupingRules.assign(items).bookIDs
    }

    /// Item id → book id, plus the chapter title the shelf shows for a file
    /// renamed after tagging (rule 6 of `SpokenWordBookGroupingRules`): its
    /// tag still says 第4969集 where its name says 第1集. Every list that shows
    /// such a chapter outside the shelf reads the same title from here, so a
    /// folder and the shelf agree.
    public struct BookPlacement: Sendable, Equatable {
        public var bookIDs: [String: String]
        public var displayTitles: [String: String]
        public var groupTitles: [String: String]

        public init(bookIDs: [String: String] = [:], displayTitles: [String: String] = [:], groupTitles: [String: String] = [:]) {
            self.bookIDs = bookIDs
            self.displayTitles = displayTitles
            self.groupTitles = groupTitles
        }
    }

    public static func bookPlacement(for items: [SpokenWordBookItem]) -> BookPlacement {
        let assignment = SpokenWordBookGroupingRules.assign(items)
        return BookPlacement(bookIDs: assignment.bookIDs, displayTitles: assignment.displayTitles, groupTitles: assignment.titles)
    }

    /// The book id `item` would get on its own, without the rest of the
    /// library: right whenever its tags decide it, which is the common case.
    /// Only a fallback — the library-wide `bookIDs(for:)` is authoritative.
    static func groupingKey(for item: SpokenWordBookItem) -> String {
        SpokenWordBookGroupingRules.standaloneKey(for: item)
    }

    private static func chapterOrder(
        _ lhs: SpokenWordBookItem,
        _ rhs: SpokenWordBookItem,
        discs: [String: Int],
        ranges: [String: Int],
        catalogSourceIDs: Set<String>
    ) -> Bool {
        // A "1-500" folder before a "501-1000" one, whatever the tags count.
        let leftRange = ranges[lhs.id] ?? 0
        let rightRange = ranges[rhs.id] ?? 0
        if leftRange != rightRange { return leftRange < rightRange }
        // A disc read from a "CD 2" folder counts when the tag is missing,
        // so two folders each numbered from track 1 do not interleave.
        let leftDisc = lhs.discNumber ?? discs[lhs.id] ?? 1
        let rightDisc = rhs.discNumber ?? discs[rhs.id] ?? 1
        if leftDisc != rightDisc { return leftDisc < rightDisc }
        switch (lhs.trackNumber, rhs.trackNumber) {
        case let (left?, right?) where left != right:
            return left < right
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            break
        }
        return nameOrder(lhs, rhs, catalogSourceIDs: catalogSourceIDs)
    }

    /// Path, then title, numbers compared as numbers. `/songs/<id>` from a
    /// server catalogue says nothing about order; the title still carries the
    /// "01", "02" the files were named with.
    private static func nameOrder(
        _ lhs: SpokenWordBookItem,
        _ rhs: SpokenWordBookItem,
        catalogSourceIDs: Set<String>
    ) -> Bool {
        if !catalogSourceIDs.contains(lhs.sourceID), !catalogSourceIDs.contains(rhs.sourceID) {
            let byFile = lhs.fileName.localizedStandardCompare(rhs.fileName)
            if byFile != .orderedSame { return byFile == .orderedAscending }
        }
        let byTitle = lhs.title.localizedStandardCompare(rhs.title)
        if byTitle != .orderedSame { return byTitle == .orderedAscending }
        return lhs.id < rhs.id
    }

    /// A "1-500" folder before a "501-1000" one and "CD 1" before "CD 2",
    /// then the names: the order the folders and files were numbered in,
    /// leaving the tags out.
    private static func folderThenNameOrder(
        _ lhs: SpokenWordBookItem,
        _ rhs: SpokenWordBookItem,
        discs: [String: Int],
        ranges: [String: Int],
        catalogSourceIDs: Set<String>
    ) -> Bool {
        let leftRange = ranges[lhs.id] ?? 0
        let rightRange = ranges[rhs.id] ?? 0
        if leftRange != rightRange { return leftRange < rightRange }
        let leftDisc = discs[lhs.id] ?? 1
        let rightDisc = discs[rhs.id] ?? 1
        if leftDisc != rightDisc { return leftDisc < rightDisc }
        return nameOrder(lhs, rhs, catalogSourceIDs: catalogSourceIDs)
    }

    /// Whether a book's chapters go by their names rather than their tags
    /// (`chaptersGoByName`), each placed by range folder, disc and track.
    private static func goesByName(
        _ items: [SpokenWordBookItem],
        assignment: SpokenWordBookGroupingRules.Assignment,
        catalogSourceIDs: Set<String>
    ) -> Bool {
        chaptersGoByName(
            items,
            place: { item in
                item.trackNumber.map { track in
                    [
                        assignment.derivedRanges[item.id] ?? 0,
                        item.discNumber ?? assignment.derivedDiscs[item.id] ?? 1,
                        track,
                    ]
                }
            },
            name: { item in
                catalogSourceIDs.contains(item.sourceID) ? item.title : fileStem(item.fileName)
            }
        )
    }

    /// Whether chapters go by their names rather than their tags: the tags
    /// leave a chapter without a place of its own — no track (a server
    /// reports track 0 as none), or a place another chapter holds — while
    /// every chapter's name carries a number. Names without numbers ("序章",
    /// "The Boy Who Lived") say nothing about order, so tags that cover most
    /// chapters still order those books. A folder page asks the same of the
    /// songs in a folder (`LibraryFolderTrackOrder`), so a book's chapters
    /// read in one order on the shelf and in their folder.
    static func chaptersGoByName<Chapters: Collection, Place: Hashable>(
        _ chapters: Chapters,
        place: (Chapters.Element) -> Place?,
        name: (Chapters.Element) -> String
    ) -> Bool {
        guard chapters.count > 1 else { return false }
        var places = Set<Place>()
        var tagsPlaceEveryChapter = true
        for chapter in chapters {
            guard let place = place(chapter), places.insert(place).inserted else {
                tagsPlaceEveryChapter = false
                break
            }
        }
        guard !tagsPlaceEveryChapter else { return false }
        return chapters.allSatisfy { chapter in
            name(chapter).unicodeScalars.contains { scalar in
                (0x30...0x39).contains(scalar.value) || (0xFF10...0xFF19).contains(scalar.value)
            }
        }
    }

    /// A file's own name, without its folders and extension.
    static func fileStem(_ path: String) -> String {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
        return String(name[..<dot])
    }

    /// Path, then title: the files' own numbering, folders ("1-500",
    /// "501-1000") and names ("第2集", "第10集") compared as numbers.
    private static func pathOrder(_ lhs: SpokenWordBookItem, _ rhs: SpokenWordBookItem) -> Bool {
        let byFile = lhs.fileName.localizedStandardCompare(rhs.fileName)
        if byFile != .orderedSame { return byFile == .orderedAscending }
        let byTitle = lhs.title.localizedStandardCompare(rhs.title)
        if byTitle != .orderedSame { return byTitle == .orderedAscending }
        return lhs.id < rhs.id
    }

    public static func shelfOrder<Book: SpokenWordShelfBook>(_ lhs: Book, _ rhs: Book) -> Bool {
        switch (lhs.isInProgress, rhs.isInProgress) {
        case (true, false): return true
        case (false, true): return false
        case (true, true):
            let left = lhs.lastListenedAt ?? .distantPast
            let right = rhs.lastListenedAt ?? .distantPast
            if left != right { return left > right }
        default:
            break
        }
        let byTitle = lhs.taggedTitle.localizedStandardCompare(rhs.taggedTitle)
        if byTitle != .orderedSame { return byTitle == .orderedAscending }
        return lhs.id < rhs.id
    }

    private static func makeBook(id: String, items: [SpokenWordBookItem], title: String?) -> SpokenWordBook {
        let first = items[0]
        let title = title ?? first.title
        let author = SpokenWordBookGroupingRules.mostCommon(items.map(\.albumArtist))
            ?? SpokenWordBookGroupingRules.mostCommon(items.map(\.artist))

        let lastListenedAt = items
            .flatMap { [$0.positionUpdatedAt, $0.finishedAt] }
            .compactMap { $0 }
            .max()

        // Continue from what was heard most recently, finished or not — a
        // finished chapter heard again keeps its place too; otherwise the
        // first chapter not yet heard, in reading order.
        let resumeItemID: String?
        if let recent = items
            .filter({ $0.position != nil })
            .max(by: { ($0.positionUpdatedAt ?? .distantPast) < ($1.positionUpdatedAt ?? .distantPast) }) {
            resumeItemID = recent.id
        } else {
            resumeItemID = items.first { !$0.isFinished }?.id
        }

        return SpokenWordBook(
            id: id,
            title: title,
            author: author,
            items: items,
            resumeItemID: resumeItemID,
            lastListenedAt: lastListenedAt
        )
    }
}

/// Keeps chapter membership and ordering across listening-progress updates.
/// Rebuild this index when the library's content or classification changes.
public struct SpokenWordBookProgressIndex: Sendable {
    public struct Progress: Equatable, Sendable {
        public let position: TimeInterval?
        public let duration: TimeInterval?
        public let updatedAt: Date?
        public let finishedAt: Date?

        public init(position: TimeInterval? = nil, duration: TimeInterval? = nil,
                    updatedAt: Date? = nil, finishedAt: Date? = nil) {
            self.position = position
            self.duration = duration
            self.updatedAt = updatedAt
            self.finishedAt = finishedAt
        }
    }

    private var grouped: [SpokenWordBook]
    private let bookIndexByItemID: [String: Int]
    private let durations: [String: TimeInterval]
    private var progress: [String: Progress]
    public private(set) var books: [SpokenWordBook]

    public init(items: [SpokenWordBookItem]) {
        let grouped = SpokenWordBookGrouping.books(from: items)
        self.grouped = grouped
        self.books = grouped
        self.bookIndexByItemID = Dictionary(grouped.enumerated().flatMap { index, book in
            book.items.map { ($0.id, index) }
        }, uniquingKeysWith: { first, _ in first })
        self.durations = Dictionary(items.map { ($0.id, $0.duration) }, uniquingKeysWith: { first, _ in first })
        self.progress = Dictionary(items.compactMap { item in
            guard item.position != nil || item.finishedAt != nil || item.positionUpdatedAt != nil else { return nil }
            return (item.id, Progress(position: item.position, updatedAt: item.positionUpdatedAt, finishedAt: item.finishedAt))
        }, uniquingKeysWith: { first, _ in first })
    }

    public init(
        preplaced entries: [SpokenWordBookGrouping.PreplacedItem],
        rawDurations: [String: TimeInterval]? = nil,
        catalogSourceIDs: Set<String> = SpokenWordBookSourcePaths.catalogSourceIDs
    ) {
        let grouped = SpokenWordBookGrouping.books(fromPreplaced: entries, catalogSourceIDs: catalogSourceIDs)
        self.grouped = grouped
        self.books = grouped
        self.bookIndexByItemID = Dictionary(grouped.enumerated().flatMap { index, book in
            book.items.map { ($0.id, index) }
        }, uniquingKeysWith: { first, _ in first })
        if let rawDurations {
            self.durations = rawDurations
        } else {
            self.durations = Dictionary(entries.map { ($0.item.id, $0.item.duration) }, uniquingKeysWith: { first, _ in first })
        }
        self.progress = Dictionary(entries.compactMap { entry in
            let item = entry.item
            guard item.position != nil || item.finishedAt != nil || item.positionUpdatedAt != nil else { return nil }
            return (item.id, Progress(position: item.position, updatedAt: item.positionUpdatedAt, finishedAt: item.finishedAt))
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Returns how many books changed; unaffected books retain their chapter arrays.
    @discardableResult
    public mutating func update(_ current: [String: Progress]) -> Int {
        let current = current.filter { bookIndexByItemID[$0.key] != nil }
        var changed = Set<Int>()
        for (id, value) in current where progress[id] != value {
            if let index = bookIndexByItemID[id] { changed.insert(index) }
        }
        for id in progress.keys where current[id] == nil {
            if let index = bookIndexByItemID[id] { changed.insert(index) }
        }
        guard !changed.isEmpty else { return 0 }
        progress = current
        for index in changed {
            grouped[index] = SpokenWordBookGrouping.updatingProgress(of: grouped[index]) { item in
                var updated = item
                let state = current[item.id]
                updated.position = state?.position
                updated.positionUpdatedAt = state?.updatedAt
                updated.finishedAt = state?.finishedAt
                let duration = durations[item.id] ?? 0
                updated.duration = duration > 0 ? duration : (state?.duration ?? 0)
                return updated
            }
        }
        books = grouped.sorted(by: SpokenWordBookGrouping.shelfOrder)
        return changed.count
    }
}

/// The spoken-word list on CarPlay: what a driver wants within reach is the
/// book they are in the middle of, so it comes first, then the rest of the
/// shelf, then what they have finished — recent listening first, which is
/// also the listening history.
public enum SpokenWordCarPlayShelfPolicy {
    public enum Section: Equatable, Sendable {
        case continueListening
        case shelf
        case finished
    }

    /// - Parameters:
    ///   - books: as `SpokenWordBookGrouping.books` returns them.
    ///   - archivedBookIDs: books the listener archived; the car leaves them out.
    ///   - limit: how many rows the car's list takes in total.
    public static func sections(
        from books: [SpokenWordBook],
        archivedBookIDs: Set<String> = [],
        limit: Int
    ) -> [(section: Section, books: [SpokenWordBook])] {
        let books = books.filter { !archivedBookIDs.contains($0.id) }
        let inProgress = books.filter(\.isInProgress)
            .sorted { ($0.lastListenedAt ?? .distantPast) > ($1.lastListenedAt ?? .distantPast) }
        let shelf = books.filter { !$0.isInProgress && !$0.isFinished }
        let finished = books.filter(\.isFinished)
            .sorted { ($0.lastListenedAt ?? .distantPast) > ($1.lastListenedAt ?? .distantPast) }
        var remaining = max(0, limit)
        var result: [(section: Section, books: [SpokenWordBook])] = []
        for (section, group) in [(Section.continueListening, inProgress), (.shelf, shelf), (.finished, finished)] {
            guard remaining > 0, !group.isEmpty else { continue }
            let taken = Array(group.prefix(remaining))
            remaining -= taken.count
            result.append((section, taken))
        }
        return result
    }

    /// Where playing a book starts: the item asked for, else where the
    /// listener left off, else the first.
    public static func startItemID(for book: SpokenWordBook, requested: String? = nil) -> String? {
        if let requested, book.items.contains(where: { $0.id == requested }) { return requested }
        return book.resumeItemID ?? book.items.first?.id
    }
}

/// What "now listening" follows. A position is only remembered after the
/// first stretch of an item (`SpokenWordContentPolicy.minimumRememberedPosition`)
/// while the item being left is saved the moment playback moves on, so going
/// by stored progress alone keeps showing the previous book and chapter for a
/// while after another one starts. The book that is playing (or paused) comes
/// first instead, even before it has progress or while a finished one is
/// heard again.
public enum SpokenWordNowListeningPolicy {
    /// The listening row (tvOS): books in progress in their given order, with
    /// the one playing at the front.
    /// - Parameter playingBookID: the book of the spoken-word item the player
    ///   holds; nil when it holds music, radio or nothing.
    public static func row<Book: SpokenWordShelfBook>(_ books: [Book], playingBookID: String?) -> [Book] {
        let listening = books.filter(\.isInProgress)
        guard let playingBookID,
              let playing = books.first(where: { $0.id == playingBookID }) else { return listening }
        return [playing] + listening.filter { $0.id != playingBookID }
    }

    /// The chapter a book's card names: the one playing when the book is
    /// playing, else the one Continue starts from.
    public static func chapterItemID(of book: SpokenWordBook, playingItemID: String?) -> String? {
        if let playingItemID, book.items.contains(where: { $0.id == playingItemID }) { return playingItemID }
        return book.resumeItemID
    }
}
