import Foundation
import os

private enum SongListSnapshotPerformance {
    static let signposter = OSSignposter(
        subsystem: "com.primuse.performance",
        category: "SongList"
    )
}

public enum LibrarySongSortOrder: String, CaseIterable, Hashable, Sendable {
    case title
    case titleDescending
    case fileName
    case fileNameDescending
    case artist
    case artistDescending
    case album
    case albumDescending
    case dateAdded
    case dateAddedOldest
    case sourceDate
    case sourceDateOldest
    case format
    case formatDescending
    case duration
    case durationDescending
    case playCount
    case playCountDescending
    case serverPlayCount
    case serverPlayCountDescending
    case source
    case sourceDescending
    case year
    case yearDescending
    case bitRate
    case bitRateDescending
    case bitDepth
    case bitDepthDescending
    case downloaded
    case downloadedFirst
}

public enum LibrarySongSortCriterion: String, CaseIterable, Hashable, Sendable {
    case title
    case fileName
    case artist
    case album
    case dateAdded
    case sourceDate
    case format
    case duration
    case playCount
    case serverPlayCount
    case source
    case year
    case bitRate
    case bitDepth
    case downloaded
}

public extension LibrarySongSortOrder {
    var criterion: LibrarySongSortCriterion {
        switch self {
        case .title, .titleDescending: return .title
        case .fileName, .fileNameDescending: return .fileName
        case .artist, .artistDescending: return .artist
        case .album, .albumDescending: return .album
        case .dateAdded, .dateAddedOldest: return .dateAdded
        case .sourceDate, .sourceDateOldest: return .sourceDate
        case .format, .formatDescending: return .format
        case .duration, .durationDescending: return .duration
        case .playCount, .playCountDescending: return .playCount
        case .serverPlayCount, .serverPlayCountDescending: return .serverPlayCount
        case .source, .sourceDescending: return .source
        case .year, .yearDescending: return .year
        case .bitRate, .bitRateDescending: return .bitRate
        case .bitDepth, .bitDepthDescending: return .bitDepth
        case .downloaded, .downloadedFirst: return .downloaded
        }
    }

    var isAscending: Bool {
        switch self {
        case .title, .fileName, .artist, .album, .dateAddedOldest, .sourceDateOldest, .format,
                .duration, .playCount, .serverPlayCount, .source, .year, .bitRate,
                .bitDepth, .downloaded:
            return true
        case .titleDescending, .fileNameDescending, .artistDescending, .albumDescending, .dateAdded,
                .sourceDate, .formatDescending, .durationDescending,
                .playCountDescending, .serverPlayCountDescending, .sourceDescending,
                .yearDescending, .bitRateDescending, .bitDepthDescending,
                .downloadedFirst:
            return false
        }
    }

    var reversed: LibrarySongSortOrder {
        switch self {
        case .title: return .titleDescending
        case .titleDescending: return .title
        case .fileName: return .fileNameDescending
        case .fileNameDescending: return .fileName
        case .artist: return .artistDescending
        case .artistDescending: return .artist
        case .album: return .albumDescending
        case .albumDescending: return .album
        case .dateAdded: return .dateAddedOldest
        case .dateAddedOldest: return .dateAdded
        case .sourceDate: return .sourceDateOldest
        case .sourceDateOldest: return .sourceDate
        case .format: return .formatDescending
        case .formatDescending: return .format
        case .duration: return .durationDescending
        case .durationDescending: return .duration
        case .playCount: return .playCountDescending
        case .playCountDescending: return .playCount
        case .serverPlayCount: return .serverPlayCountDescending
        case .serverPlayCountDescending: return .serverPlayCount
        case .source: return .sourceDescending
        case .sourceDescending: return .source
        case .year: return .yearDescending
        case .yearDescending: return .year
        case .bitRate: return .bitRateDescending
        case .bitRateDescending: return .bitRate
        case .bitDepth: return .bitDepthDescending
        case .bitDepthDescending: return .bitDepth
        case .downloaded: return .downloadedFirst
        case .downloadedFirst: return .downloaded
        }
    }

    static func defaultOrder(for criterion: LibrarySongSortCriterion) -> LibrarySongSortOrder {
        switch criterion {
        case .title: return .title
        case .fileName: return .fileName
        case .artist: return .artist
        case .album: return .album
        case .dateAdded: return .dateAdded
        case .sourceDate: return .sourceDate
        case .format: return .format
        case .duration: return .durationDescending
        case .playCount: return .playCountDescending
        case .serverPlayCount: return .serverPlayCountDescending
        case .source: return .source
        case .year: return .yearDescending
        case .bitRate: return .bitRateDescending
        case .bitDepth: return .bitDepthDescending
        case .downloaded: return .downloadedFirst
        }
    }

    func selecting(_ criterion: LibrarySongSortCriterion) -> LibrarySongSortOrder {
        self.criterion == criterion ? reversed : Self.defaultOrder(for: criterion)
    }
}

/// Device-local presentation sort inputs passed alongside a snapshot request.
public struct SongListSortValues: Sendable {
    public static let empty = SongListSortValues()

    public let playCountsBySongID: [String: Int]
    // crash-pattern: allow song-id-collection-property locally downloaded song IDs on this device for offline sort/filter
    public let downloadedSongIDs: Set<String>
    public let sourceNamesByID: [String: String]
    /// Sources whose playback paths do not carry filenames (empty index selects title fallback).
    public let fileNameIndexesBySourceID: [String: SourceSyncIndex]

    public init(
        playCountsBySongID: [String: Int] = [:],
        downloadedSongIDs: Set<String> = [],
        sourceNamesByID: [String: String] = [:],
        fileNameIndexesBySourceID: [String: SourceSyncIndex] = [:]
    ) {
        self.playCountsBySongID = playCountsBySongID
        self.downloadedSongIDs = downloadedSongIDs
        self.sourceNamesByID = sourceNamesByID
        self.fileNameIndexesBySourceID = fileNameIndexesBySourceID
    }
}

public struct SongListSortValuesVersion: Sendable {
    private var revisions: [LibrarySongSortCriterion: UUID] = [
        .fileName: UUID(),
        .playCount: UUID(),
        .downloaded: UUID(),
        .source: UUID(),
    ]

    public init() {}

    public func revision(for order: LibrarySongSortOrder) -> UUID? {
        revisions[order.criterion]
    }

    public mutating func invalidate(_ criterion: LibrarySongSortCriterion) {
        guard revisions[criterion] != nil else { return }
        revisions[criterion] = UUID()
    }
}

/// Persists the complete song-list order so both the selected field and its
/// direction survive view recreation and application relaunches.
public enum LibrarySongSortOrderPreference {
    public static let storageKey = "library.songSortOrder.v1"

    @discardableResult
    public static func load(
        from defaults: UserDefaults = .standard
    ) -> LibrarySongSortOrder {
        if let rawValue = defaults.string(forKey: storageKey),
           let order = LibrarySongSortOrder(rawValue: rawValue) {
            return order
        }

        defaults.set(LibrarySongSortOrder.title.rawValue, forKey: storageKey)
        return .title
    }

    public static func save(
        _ order: LibrarySongSortOrder,
        to defaults: UserDefaults = .standard
    ) {
        defaults.set(order.rawValue, forKey: storageKey)
    }
}

public enum PlaylistSongSortOrderPreference {
    public static let storageKey = "playlistDetailSortOrder"

    public static func storageKey(for playlistID: String, isLikedSongs: Bool) -> String {
        // 旧的全局选择只留给「我喜欢」，普通歌单各自记忆，首次打开保留导入顺序。
        isLikedSongs ? storageKey : "\(storageKey).playlist.\(playlistID)"
    }

    public static func resolve(_ rawValue: String?, isLikedSongs: Bool) -> LibrarySongSortOrder? {
        guard let rawValue else { return isLikedSongs ? .dateAdded : nil }
        return LibrarySongSortOrder(rawValue: rawValue)
    }
}

public struct SongListSectionIndexEntry: Identifiable, Equatable, Hashable, Sendable {
    public let label: String
    public let rowOffset: Int
    /// 这个字母下有歌。没有歌的字母也占一格（跳到相邻一段），字母条上画暗。
    public let isAvailable: Bool

    public var id: String { label }

    public init(label: String, rowOffset: Int, isAvailable: Bool = true) {
        self.label = label
        self.rowOffset = rowOffset
        self.isAvailable = isAvailable
    }
}

public enum SongListScrollWindow {
    public static let rowStride = 16

    /// Cover the viewport throughout a quantized scroll step, including a
    /// partially visible row and a small buffer on either side.
    public static func range(
        totalCount: Int,
        firstVisibleRow: Int,
        viewportHeight: Double,
        rowHeight: Double
    ) -> Range<Int> {
        guard totalCount > 0 else { return 0..<0 }
        let height = viewportHeight.isFinite && viewportHeight > 0 ? viewportHeight : 720
        let rowHeight = rowHeight.isFinite && rowHeight > 0 ? rowHeight : 1
        let visibleCount = Int(min(Double(totalCount), ceil(height / rowHeight)))
        let overscan = 8
        let windowCount = min(totalCount, visibleCount + overscan * 2 + rowStride + 1)
        let firstRow = min(max(0, firstVisibleRow), totalCount - 1)
        let quantizedRow = firstRow / rowStride * rowStride
        let lowerBound = min(max(0, quantizedRow - overscan), totalCount - windowCount)
        return lowerBound..<(lowerBound + windowCount)
    }
}

/// Mac 表格最左边的序号列(第几首、第几张)。序号用等宽字体画, 列宽按格式化后的
/// 字符直接算, 不排版量字: macOS 15.7 上用 `NSString.size(withAttributes:)` 量这串
/// 数字时在 CoreText 里崩过(往字典里插 nil, 主线程 SIGABRT), 而列表每次重画都要量。
public enum SongListOrdinalColumn {
    /// 字宽, 按字号的倍数, 取自 macOS 上同一字体对各种数字体系的实测:
    /// 拉丁数字、常见分隔符、阿拉伯-印度数字(含波斯数字)不超过 0.618; 汉字、全角和常见
    /// 文字的十进制数字(天城文、孟加拉、泰米尔、泰、老挝、缅、高棉、蒙古等)不超过 0.994;
    /// 其余靠后备字体画的冷门数字最宽到 1.383(爪哇)。
    static let narrowAdvance = 0.62
    static let wideAdvance = 1.0
    static let unknownAdvance = 1.4
    /// 字形两侧的余量, 与原先量字时一样。
    static let padding = 4.0

    public static func width(label: String, minimum: Double, fontSize: Double) -> Double {
        let size = fontSize.isFinite && fontSize > 0 ? fontSize : 11
        let advance = label.unicodeScalars.reduce(0) { $0 + Self.advance(of: $1) }
        return max(minimum, (max(advance, narrowAdvance) * size).rounded(.up) + padding)
    }

    static func advance(of scalar: Unicode.Scalar) -> Double {
        switch scalar.value {
        case 0x200E, 0x200F, 0x061C, 0x2066...0x2069:
            // 方向标记, 不占宽度。
            0
        case 0x20...0x7E, 0xA0, 0x2009, 0x202F, 0x0660...0x066C, 0x06F0...0x06F9:
            narrowAdvance
        case 0x0966...0x096F, 0x09E6...0x09EF, 0x0A66...0x0A6F, 0x0AE6...0x0AEF,
             0x0B66...0x0B6F, 0x0BE6...0x0BEF, 0x0C66...0x0C6F, 0x0CE6...0x0CEF,
             0x0E50...0x0E59, 0x0ED0...0x0ED9, 0x0F20...0x0F29, 0x1040...0x1049,
             0x1090...0x1099, 0x17E0...0x17E9, 0x1810...0x1819,
             0x3000...0x303F, 0x3400...0x9FFF, 0xFF00...0xFFEF:
            wideAdvance
        default:
            unknownAdvance
        }
    }
}

/// Row tops for a manually windowed list whose rows are not all one height
/// (a playlist table mixes song rows with taller greyed-out placeholders).
/// Find the first visible row here, then size the window with the shortest
/// row so it still covers the viewport.
public struct SongListScrollRowOffsets: Sendable {
    /// `tops[i]` is where row `i` starts; the extra last element is the total height.
    public let tops: [Double]

    public init(rowHeights: some Sequence<Double>) {
        var tops = [0.0]
        tops.reserveCapacity(rowHeights.underestimatedCount + 1)
        var y = 0.0
        for height in rowHeights {
            y += height.isFinite ? max(0, height) : 0
            tops.append(y)
        }
        self.tops = tops
    }

    public var rowCount: Int { tops.count - 1 }
    public var totalHeight: Double { tops[rowCount] }

    /// Where `row` starts; rows past the end start at the total height.
    public func top(of row: Int) -> Double {
        tops[min(max(0, row), rowCount)]
    }

    /// The row under `y`, clamped to the rows that exist.
    public func row(at y: Double) -> Int {
        guard rowCount > 0, y.isFinite, y > 0 else { return 0 }
        var low = 0
        var high = rowCount - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if tops[mid] <= y { low = mid } else { high = mid - 1 }
        }
        return low
    }
}

public enum SongListSectionIndexHitTesting {
    public static func index(
        at locationY: Double,
        railOriginY: Double,
        railHeight: Double,
        entryCount: Int
    ) -> Int? {
        guard entryCount > 0,
              locationY.isFinite,
              railOriginY.isFinite,
              railHeight.isFinite,
              railHeight > 0 else {
            return nil
        }

        let normalized = min(max((locationY - railOriginY) / railHeight, 0), 1)
        guard normalized < 1 else { return entryCount - 1 }

        let scaledIndex = normalized * Double(entryCount)
        guard scaledIndex.isFinite,
              scaledIndex >= 0,
              scaledIndex < Double(Int.max) else {
            return entryCount - 1
        }
        return min(Int(scaledIndex), entryCount - 1)
    }
}

/// Generation-bound UI state for an explicit song-list sort. The state stays
/// active after the worker finishes when publication is deferred by scrolling,
/// and ignores stale callbacks from superseded requests.
public struct SongListSortProgressState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case requested
        case waitingForPublication
        case published
    }

    public private(set) var phase: Phase = .idle
    public private(set) var generation: Int?
    public private(set) var order: LibrarySongSortOrder?
    public private(set) var isVisible = false

    public init() {}

    public static func acceptsChange(
        from current: LibrarySongSortOrder,
        to requested: LibrarySongSortOrder
    ) -> Bool {
        current != requested
    }

    /// Large lists have a measurable SwiftUI publication cost even when the
    /// background sort itself finishes before the feedback deadline.
    public static func shouldAwaitFeedbackDeadline(songCount: Int) -> Bool {
        songCount >= 5_000
    }

    /// Returns true when an already-visible indicator should update in place
    /// for a latest-wins request instead of restarting its reveal delay.
    @discardableResult
    public mutating func begin(
        generation: Int,
        order: LibrarySongSortOrder
    ) -> Bool {
        let keepsVisibleIndicator = isVisible
        self.generation = generation
        self.order = order
        phase = .requested
        isVisible = keepsVisibleIndicator
        return keepsVisibleIndicator
    }

    /// Returns true exactly once when the delayed indicator becomes visible.
    @discardableResult
    public mutating func reveal(generation: Int) -> Bool {
        guard self.generation == generation,
              phase == .requested || phase == .waitingForPublication,
              !isVisible else {
            return false
        }
        isVisible = true
        return true
    }

    @discardableResult
    public mutating func markWaitingForPublication(generation: Int) -> Bool {
        guard self.generation == generation,
              phase == .requested || phase == .waitingForPublication else {
            return false
        }
        phase = .waitingForPublication
        return true
    }

    /// Returns whether a visible status should receive a completion announcement.
    @discardableResult
    public mutating func markPublished(generation: Int) -> Bool {
        guard self.generation == generation,
              phase == .requested || phase == .waitingForPublication else {
            return false
        }
        phase = .published
        return isVisible
    }

    @discardableResult
    public mutating func finish(generation: Int) -> Bool {
        guard self.generation == generation, phase == .published else { return false }
        self = SongListSortProgressState()
        return true
    }

    @discardableResult
    public mutating func cancel(generation: Int) -> Bool {
        guard self.generation == generation else { return false }
        self = SongListSortProgressState()
        return true
    }
}

public struct SongListSnapshotVersion: Hashable, Sendable {
    public let collectionRevision: Int
    public let replacementToken: UUID

    public init(collectionRevision: Int, replacementToken: UUID) {
        self.collectionRevision = collectionRevision
        self.replacementToken = replacementToken
    }
}

/// Retains recent orderings within a shared row budget. The latest snapshot stays
/// cached even when a single large list exceeds that budget.
///
/// 曲库目录可读时(`setCatalogServesLists(true)`)歌曲页平铺列表改由目录按页取,内存快照只给
/// 查找、目录还排不出的排序这些场合临时用:这时只留预算内(`catalogBackedMaximumRows`)的几份,
/// 超出预算的那份算好就交给调用方,不再常驻在这里。
public actor SongListSnapshotStore {
    public static let shared = SongListSnapshotStore()
    public static let libraryScopeKey = "library"

    private struct Key: Hashable, Sendable {
        let scopeKey: String
        let version: SongListSnapshotVersion
        let order: LibrarySongSortOrder
        let sortValuesRevision: UUID?
    }

    private struct PendingEntry: Sendable {
        let token: UUID
        let task: Task<SongListSnapshot?, Never>
    }

    /// 已经算好的结果的一份只读镜像, 给 `cachedSnapshot` 同步读。只在这个 actor 里写。
    private final class CacheMirror: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Key: SongListSnapshot] = [:]

        func replace(with value: [Key: SongListSnapshot]) {
            lock.withLock { storage = value }
        }

        func value(for key: Key) -> SongListSnapshot? {
            lock.withLock { storage[key] }
        }
    }

    private var versionByScope: [String: SongListSnapshotVersion] = [:]
    private var cachedByKey: [Key: SongListSnapshot] = [:] {
        didSet { cacheMirror.replace(with: cachedByKey) }
    }
    private var pendingByKey: [Key: PendingEntry] = [:]
    private let cacheMirror = CacheMirror()
    private let maximumCachedRows: Int
    private var recentlyUsed: [Key] = []
    private var cacheGeneration: UInt64 = 0

    /// 目录可读时缓存的行数上限。
    public static let catalogBackedMaximumRows = 20_000
    private var catalogServesLists = false

    public init() { maximumCachedRows = 100_000 }

    init(maximumCachedRows: Int) { self.maximumCachedRows = maximumCachedRows }

    private var retainedRowBudget: Int {
        catalogServesLists ? min(maximumCachedRows, Self.catalogBackedMaximumRows) : maximumCachedRows
    }

    /// 目录能不能给歌曲页供列表。打开时立刻按小预算收紧已经缓存的快照。
    public func setCatalogServesLists(_ serves: Bool) {
        guard catalogServesLists != serves else { return }
        catalogServesLists = serves
        guard serves else { return }
        var retainedRows = 0
        var retained: [Key: SongListSnapshot] = [:]
        for key in recentlyUsed.reversed() {
            guard let snapshot = cachedByKey[key], retainedRows + snapshot.rows.count <= retainedRowBudget else { break }
            retained[key] = snapshot
            retainedRows += snapshot.rows.count
        }
        cachedByKey = retained
        recentlyUsed.removeAll { retained[$0] == nil }
    }

    /// 某个范围的快照不再需要(这一页换成了目录列表):放掉,不影响别的范围。
    public func releaseCachedSnapshots(scopeKey: String) {
        guard cachedByKey.keys.contains(where: { $0.scopeKey == scopeKey }) else { return }
        cachedByKey = cachedByKey.filter { $0.key.scopeKey != scopeKey }
        recentlyUsed.removeAll { $0.scopeKey == scopeKey }
    }

    /// 已经算好(含预热好)的那份, 不用等。列表页出现时先拿它直接摆出来, 免得先摆一个
    /// 转圈、等主线程转一轮再换成整张表; 没有就照常走 `snapshot(...)`。
    public nonisolated func cachedSnapshot(
        scopeKey: String,
        version: SongListSnapshotVersion,
        order: LibrarySongSortOrder,
        sortValuesVersion: SongListSortValuesVersion = .init()
    ) -> SongListSnapshot? {
        cacheMirror.value(for: Key(
            scopeKey: scopeKey,
            version: version,
            order: order,
            sortValuesRevision: sortValuesVersion.revision(for: order)
        ))
    }

    public static func sourceScopeKey(_ sourceID: String) -> String {
        "source:\(sourceID)"
    }

    public func snapshot(
        scopeKey: String,
        version: SongListSnapshotVersion,
        order: LibrarySongSortOrder,
        songs: [Song],
        sortValues: SongListSortValues = .empty,
        sortValuesVersion: SongListSortValuesVersion = .init(),
        cancelSuperseded: Bool = false
    ) async -> SongListSnapshot? {
        prepareScope(scopeKey, for: version)

        let key = Key(
            scopeKey: scopeKey,
            version: version,
            order: order,
            sortValuesRevision: sortValuesVersion.revision(for: order)
        )
        invalidateObsoleteSortValues(for: key)
        if cancelSuperseded {
            cancelPending(in: scopeKey, except: key)
        }
        if let cached = cachedByKey[key] {
            recordUse(of: key)
            SongListSnapshotPerformance.signposter.emitEvent(
                "SnapshotCacheHit",
                "scope: \(scopeKey, privacy: .public), order: \(order.rawValue, privacy: .public)"
            )
            return cached
        }
        if let pending = pendingByKey[key] {
            SongListSnapshotPerformance.signposter.emitEvent(
                "SnapshotPendingJoined",
                "scope: \(scopeKey, privacy: .public), order: \(order.rawValue, privacy: .public)"
            )
            return await pending.task.value
        }

        SongListSnapshotPerformance.signposter.emitEvent(
            "SnapshotCacheMiss",
            "scope: \(scopeKey, privacy: .public), order: \(order.rawValue, privacy: .public), count: \(songs.count, privacy: .public)"
        )
        let token = UUID()
        let generation = cacheGeneration
        let task = Task.detached(priority: .userInitiated) { () -> SongListSnapshot? in
            do {
                return try SongListSnapshotBuilder.buildCancellable(
                    songs: songs,
                    order: order,
                    sortValues: sortValues
                )
            } catch is CancellationError {
                return nil
            } catch {
                return nil
            }
        }
        pendingByKey[key] = PendingEntry(token: token, task: task)

        let prepared = await task.value
        let isCurrentTask = pendingByKey[key]?.token == token
        if isCurrentTask {
            pendingByKey[key] = nil
        }
        if let prepared,
           versionByScope[scopeKey] == version,
           generation == cacheGeneration,
           isCurrentTask {
            recordUse(of: key)
            let budget = retainedRowBudget
            // 目录供列表时超出预算的那份不常驻(调用方手里那份照用)。
            let keepsLatest = !catalogServesLists || prepared.rows.count <= budget
            var retainedRows = keepsLatest ? prepared.rows.count : 0
            var retained: [Key: SongListSnapshot] = keepsLatest ? [key: prepared] : [:]
            for previous in recentlyUsed.dropLast().reversed() {
                guard let other = cachedByKey[previous],
                      retainedRows + other.rows.count <= budget else { break }
                retained[previous] = other
                retainedRows += other.rows.count
            }
            cachedByKey = retained
            recentlyUsed.removeAll { retained[$0] == nil }
        }
        return prepared
    }

    private func recordUse(of key: Key) {
        recentlyUsed.removeAll { $0 == key || cachedByKey[$0] == nil }
        recentlyUsed.append(key)
    }

    public func releaseCachedSnapshots() {
        cacheGeneration &+= 1
        cachedByKey.removeAll()
        recentlyUsed.removeAll()
    }

    /// Explicit UI cancellation (selection entry, navigation, or a newer sort)
    /// reaches the detached worker instead of only cancelling its waiter.
    public func cancelPending(scopeKey: String) {
        cancelPending(in: scopeKey, except: nil)
    }

    private func prepareScope(
        _ scopeKey: String,
        for version: SongListSnapshotVersion
    ) {
        guard versionByScope[scopeKey] != version else { return }
        versionByScope[scopeKey] = version

        cachedByKey = cachedByKey.filter { $0.key.scopeKey != scopeKey }
        let obsoletePendingKeys = pendingByKey.keys.filter { $0.scopeKey == scopeKey }
        for key in obsoletePendingKeys {
            pendingByKey.removeValue(forKey: key)?.task.cancel()
        }
    }

    private func cancelPending(in scopeKey: String, except retainedKey: Key?) {
        let supersededKeys = pendingByKey.keys.filter {
            $0.scopeKey == scopeKey && $0 != retainedKey
        }
        for key in supersededKeys {
            pendingByKey.removeValue(forKey: key)?.task.cancel()
            SongListSnapshotPerformance.signposter.emitEvent(
                "SnapshotWorkerCancelled",
                "scope: \(scopeKey, privacy: .public), order: \(key.order.rawValue, privacy: .public)"
            )
        }
    }

    private func invalidateObsoleteSortValues(for key: Key) {
        // Device values can change while an unrelated metadata sort is running.
        // Keep that work and its cache valid, and retire both directions of only
        // the changed column instead of retaining every historical revision.
        func isObsolete(_ existing: Key) -> Bool {
            existing.scopeKey == key.scopeKey
                && existing.order.criterion == key.order.criterion
                && existing.sortValuesRevision != key.sortValuesRevision
        }
        cachedByKey = cachedByKey.filter { !isObsolete($0.key) }
        let obsoleteKeys = pendingByKey.keys.filter(isObsolete)
        for obsoleteKey in obsoleteKeys {
            pendingByKey.removeValue(forKey: obsoleteKey)?.task.cancel()
        }
    }
}

/// Lightweight identity consumed by large song lists. Keeping `Song` values
/// out of SwiftUI's structural data prevents equality checks from walking
/// large metadata fields such as `lyricsText`.
public struct SongListRowIdentity: Identifiable, Hashable, Sendable {
    public let id: String
    public let offset: Int

    public init(id: String, offset: Int) {
        self.id = id
        self.offset = offset
    }
}

/// Immutable, reference-backed result that can be built away from the main
/// actor and published to the UI with a single identity assignment.
public final class SongListSnapshot: Sendable {
    public struct SourcePartition: Sendable {
        public let rows: [SongListRowIdentity]
        public let playableCount: Int

        public init(
            rows: [SongListRowIdentity],
            playableCount: Int
        ) {
            self.rows = rows
            self.playableCount = playableCount
        }
    }

    public let rows: [SongListRowIdentity]
    // crash-pattern: allow song-id-collection-property bounded song list projection IDs for small collection views
    public let orderedSongIDs: [String]
    // crash-pattern: allow song-id-collection-property membership set paired with bounded SongListSnapshot rows
    public let songIDs: Set<String>
    public let sourceCounts: [String: Int]
    public let sourcePartitionsByID: [String: SourcePartition]
    public let playableCount: Int
    public let totalDuration: TimeInterval
    public let sectionIndexEntries: [SongListSectionIndexEntry]
    public let coverSongID: String?

    public init(
        rows: [SongListRowIdentity],
        orderedSongIDs: [String],
        songIDs: Set<String>,
        sourceCounts: [String: Int],
        sourcePartitionsByID: [String: SourcePartition] = [:],
        playableCount: Int,
        totalDuration: TimeInterval,
        sectionIndexEntries: [SongListSectionIndexEntry] = [],
        coverSongID: String? = nil
    ) {
        self.rows = rows
        self.orderedSongIDs = orderedSongIDs
        self.songIDs = songIDs
        self.sourceCounts = sourceCounts
        self.sourcePartitionsByID = sourcePartitionsByID
        self.playableCount = playableCount
        self.totalDuration = totalDuration
        self.sectionIndexEntries = sectionIndexEntries
        self.coverSongID = coverSongID
    }

    public func sourcePartition(forSourceID sourceID: String) -> SourcePartition? {
        sourcePartitionsByID[sourceID]
    }
}

public enum SongListSnapshotBuilder {
    /// Sorting, aggregation, and membership-index construction are deliberately
    /// bundled into one worker operation so callers only publish the finished
    /// immutable reference on the main actor.
    public static func build(
        songs: [Song],
        order: LibrarySongSortOrder,
        sortValues: SongListSortValues = .empty
    ) -> SongListSnapshot {
        // The non-throwing entry point remains useful for deterministic unit
        // construction. Store workers use the cancellable variant below.
        try! build(
            songs: songs,
            order: order,
            sortValues: sortValues,
            checkCancellation: {}
        )
    }

    public static func buildCancellable(
        songs: [Song],
        order: LibrarySongSortOrder,
        sortValues: SongListSortValues = .empty
    ) throws -> SongListSnapshot {
        try build(
            songs: songs,
            order: order,
            sortValues: sortValues,
            checkCancellation: { try Task.checkCancellation() }
        )
    }

    private static func build(
        songs: [Song],
        order: LibrarySongSortOrder,
        sortValues: SongListSortValues,
        checkCancellation: () throws -> Void
    ) throws -> SongListSnapshot {
        let interval = SongListSnapshotPerformance.signposter.beginInterval(
            "SnapshotBuild",
            "count: \(songs.count, privacy: .public), order: \(order.rawValue, privacy: .public)"
        )
        do {
            try checkCancellation()
            let orderedIndices = try sortedIndices(
                songs: songs,
                order: order,
                sortValues: sortValues,
                checkCancellation: checkCancellation
            )

            var rows: [SongListRowIdentity] = []
            var orderedSongIDs: [String] = []
            var songIDs: Set<String> = []
            var sourceCounts: [String: Int] = [:]
            var sourceRowsByID: [String: [SongListRowIdentity]] = [:]
            var firstSourceID: String?
            var sourcePlayableCounts: [String: Int] = [:]
            var sectionOffsets: [String: Int] = [:]
            var playableCount = 0
            var totalDuration: TimeInterval = 0
            rows.reserveCapacity(orderedIndices.count)
            orderedSongIDs.reserveCapacity(orderedIndices.count)
            songIDs.reserveCapacity(orderedIndices.count)

            for (offset, songIndex) in orderedIndices.enumerated() {
                if offset.isMultiple(of: 1_024) {
                    try checkCancellation()
                }
                let song = songs[songIndex]
                let row = SongListRowIdentity(id: song.id, offset: offset)
                if firstSourceID == nil { firstSourceID = song.sourceID }
                if !sourceRowsByID.isEmpty || song.sourceID != firstSourceID {
                    // Until a second source appears its partition is exactly the global rows.
                    if sourceRowsByID.isEmpty, let firstSourceID { sourceRowsByID[firstSourceID] = rows }
                    let sourceOffset = sourceCounts[song.sourceID, default: 0]
                    sourceRowsByID[song.sourceID, default: []].append(
                        SongListRowIdentity(id: song.id, offset: sourceOffset)
                    )
                }
                rows.append(row)
                orderedSongIDs.append(song.id)
                songIDs.insert(song.id)
                sourceCounts[song.sourceID, default: 0] += 1
                if let indexValue = sectionIndexValue(
                    for: song,
                    order: order,
                    sortValues: sortValues
                ),
                   let label = sectionIndexLabel(for: indexValue),
                   sectionOffsets[label] == nil {
                    sectionOffsets[label] = offset
                }
                if song.isPlayable {
                    playableCount += 1
                    sourcePlayableCounts[song.sourceID, default: 0] += 1
                }
                if song.duration.isFinite {
                    totalDuration += max(0, song.duration)
                }
            }

            if sourceRowsByID.isEmpty, let firstSourceID { sourceRowsByID[firstSourceID] = rows }
            let sourcePartitionsByID = sourceRowsByID.reduce(
                into: [String: SongListSnapshot.SourcePartition]()
            ) { partitions, entry in
                partitions[entry.key] = SongListSnapshot.SourcePartition(
                    rows: entry.value,
                    playableCount: sourcePlayableCounts[entry.key, default: 0]
                )
            }
            let snapshot = SongListSnapshot(
                rows: rows,
                orderedSongIDs: orderedSongIDs,
                songIDs: songIDs,
                sourceCounts: sourceCounts,
                sourcePartitionsByID: sourcePartitionsByID,
                playableCount: playableCount,
                totalDuration: totalDuration,
                sectionIndexEntries: sectionIndexEntries(
                    from: sectionOffsets,
                    order: order
                ),
                coverSongID: songs.first { $0.coverArtFileName?.isEmpty == false }?.id
            )
            SongListSnapshotPerformance.signposter.endInterval(
                "SnapshotBuild",
                interval,
                "cancelled: false"
            )
            return snapshot
        } catch {
            SongListSnapshotPerformance.signposter.endInterval(
                "SnapshotBuild",
                interval,
                "cancelled: true"
            )
            throw error
        }
    }

    private static let latinSectionLabels = (65...90)
        .compactMap { UnicodeScalar($0).map(String.init) }

    private static func sectionIndexValue(
        for song: Song,
        order: LibrarySongSortOrder,
        sortValues: SongListSortValues
    ) -> String? {
        switch order.criterion {
        case .title:
            return song.title
        case .artist:
            return song.artistName ?? ""
        case .album:
            return song.albumTitle ?? ""
        case .fileName, .dateAdded, .sourceDate:
            return nil
        case .format:
            return song.fileFormat.displayName
        case .source:
            return sortValues.sourceNamesByID[song.sourceID] ?? song.sourceID
        case .duration, .playCount, .serverPlayCount, .year, .bitRate,
                .bitDepth, .downloaded:
            return nil
        }
    }

    private static func sectionIndexLabel(for value: String) -> String? {
        LibraryCollationPolicy.indexLetter(for: value)
    }

    static func sectionIndexEntries(
        from sectionOffsets: [String: Int],
        order: LibrarySongSortOrder
    ) -> [SongListSectionIndexEntry] {
        let supportsSectionIndex: Bool = switch order.criterion {
        case .title, .artist, .album, .format, .source: true
        case .fileName, .dateAdded, .sourceDate, .duration, .playCount, .serverPlayCount,
                .year, .bitRate, .bitDepth, .downloaded: false
        }
        guard supportsSectionIndex else { return [] }

        let orderedLabels = order.isAscending
            ? latinSectionLabels
            : Array(latinSectionLabels.reversed())
        let availableLabels = orderedLabels.filter { sectionOffsets[$0] != nil }
        guard !availableLabels.isEmpty else {
            guard let symbolOffset = sectionOffsets["#"] else { return [] }
            return [SongListSectionIndexEntry(label: "#", rowOffset: symbolOffset)]
        }

        var entries: [SongListSectionIndexEntry] = []
        entries.reserveCapacity(orderedLabels.count + (sectionOffsets["#"] == nil ? 0 : 1))

        for (index, label) in orderedLabels.enumerated() {
            let targetLabel: String
            if sectionOffsets[label] != nil {
                targetLabel = label
            } else if let next = orderedLabels[index...].first(where: { sectionOffsets[$0] != nil }) {
                targetLabel = next
            } else if let previous = orderedLabels[..<index].last(where: { sectionOffsets[$0] != nil }) {
                targetLabel = previous
            } else {
                continue
            }
            if let rowOffset = sectionOffsets[targetLabel] {
                entries.append(SongListSectionIndexEntry(
                    label: label, rowOffset: rowOffset, isAvailable: targetLabel == label
                ))
            }
        }

        if let symbolOffset = sectionOffsets["#"] {
            let symbolEntry = SongListSectionIndexEntry(label: "#", rowOffset: symbolOffset)
            if symbolOffset <= (entries.first?.rowOffset ?? symbolOffset) {
                entries.insert(symbolEntry, at: 0)
            } else {
                entries.append(symbolEntry)
            }
        }
        return entries
    }

    fileprivate static func sortedIndices(
        songs: [Song],
        order: LibrarySongSortOrder,
        sortValues: SongListSortValues,
        checkCancellation: () throws -> Void
    ) throws -> [Int] {
        guard songs.count > 1 else { return Array(songs.indices) }

        var titleKeys: [LibraryCollationPolicy.Key] = []
        var timeKeys: [TimeInterval] = []
        var fileNames: [String] = []
        if order.criterion == .title {
            titleKeys.reserveCapacity(songs.count)
            for index in songs.indices {
                if index.isMultiple(of: 1_024) { try checkCancellation() }
                titleKeys.append(LibraryCollationPolicy.songTitleKey(for: songs[index].title))
            }
        } else if order.criterion == .fileName {
            fileNames = try fileNameKeys(for: songs, indexes: sortValues.fileNameIndexesBySourceID,
                                        checkCancellation: checkCancellation)
        } else if order.criterion == .dateAdded || order.criterion == .duration {
            let usesDate = order.criterion == .dateAdded
            timeKeys.reserveCapacity(songs.count)
            for index in songs.indices {
                if index.isMultiple(of: 1_024) { try checkCancellation() }
                let song = songs[index]
                timeKeys.append(usesDate ? song.dateAdded.timeIntervalSinceReferenceDate
                    : (song.duration.isFinite ? max(0, song.duration) : 0))
            }
        }

        var indices = Array(songs.indices)
        var comparisons = 0
        try indices.sort { lhs, rhs in
            comparisons += 1
            if comparisons.isMultiple(of: 2_048) { try checkCancellation() }
            return isOrderedBefore(lhs, rhs, songs: songs, titleKeys: titleKeys,
                                   fileNames: fileNames, timeKeys: timeKeys, order: order, sortValues: sortValues)
        }
        try checkCancellation()
        return indices
    }

    private static func fileNameKeys(
        for songs: [Song],
        indexes: [String: SourceSyncIndex],
        checkCancellation: () throws -> Void
    ) throws -> [String] {
        var names: [String] = []
        var indexedOffsets: [String: Int] = [:]
        names.reserveCapacity(songs.count)
        for (offset, song) in songs.enumerated() {
            if offset.isMultiple(of: 1_024) { try checkCancellation() }
            if let index = indexes[song.sourceID] {
                names.append(song.title)
                if !index.isEmpty { indexedOffsets[song.id] = offset }
            } else if song.sourceID == AppleMusicLibraryIdentity.sourceID || song.filePath.isEmpty {
                names.append(song.title)
            } else {
                let path = song.filePath
                if path.hasPrefix("nfs::") {
                    let decoded = SongPathPresentationPolicy.displayPath(filePath: path, sourceID: song.sourceID)
                    names.append(decoded.map { ($0 as NSString).lastPathComponent } ?? song.title)
                } else if path.contains("://"), let url = URL(string: path), url.scheme != nil {
                    names.append(url.lastPathComponent.isEmpty ? song.title : url.lastPathComponent)
                } else {
                    names.append((path as NSString).lastPathComponent)
                }
            }
        }
        guard !indexedOffsets.isEmpty else { return names }
        for (sourceID, index) in indexes {
            for (offset, entry) in index.values.enumerated() {
                if offset.isMultiple(of: 1_024) { try checkCancellation() }
                guard !entry.isDirectory, let name = entry.displayName, !name.isEmpty else { continue }
                for id in entry.songIDs {
                    guard let row = indexedOffsets[id], songs[row].sourceID == sourceID,
                          songs[row].filePath == entry.path else { continue }
                    names[row] = name
                }
            }
        }
        return names
    }

    private static func isOrderedBefore(
        _ lhsIndex: Int,
        _ rhsIndex: Int,
        songs: [Song],
        titleKeys: [LibraryCollationPolicy.Key],
        fileNames: [String],
        timeKeys: [TimeInterval],
        order: LibrarySongSortOrder,
        sortValues: SongListSortValues
    ) -> Bool {
        let lhs = songs[lhsIndex]
        let rhs = songs[rhsIndex]
        let comparison: ComparisonResult
        switch order {
        case .title, .titleDescending:
            let lhsKey = titleKeys[lhsIndex]
            let rhsKey = titleKeys[rhsIndex]
            if lhsKey != rhsKey {
                return order.isAscending ? lhsKey < rhsKey : rhsKey < lhsKey
            }
            comparison = lhs.title.localizedCompare(rhs.title)
        case .fileName, .fileNameDescending:
            comparison = fileNames[lhsIndex].localizedStandardCompare(fileNames[rhsIndex])
        case .artist, .artistDescending:
            comparison = (lhs.artistName ?? "").localizedCompare(rhs.artistName ?? "")
        case .album, .albumDescending:
            comparison = (lhs.albumTitle ?? "").localizedCompare(rhs.albumTitle ?? "")
            if comparison == .orderedSame {
                // Same-titled albums stay grouped; the direction only flips
                // album order, tracks inside one album always read 1, 2, 3.
                let lhsAlbum = lhs.albumID ?? ""
                let rhsAlbum = rhs.albumID ?? ""
                if lhsAlbum != rhsAlbum {
                    return order.isAscending ? lhsAlbum < rhsAlbum : lhsAlbum > rhsAlbum
                }
                return AlbumTrackOrder.isOrderedBefore(lhs, rhs)
            }
        case .dateAdded, .dateAddedOldest, .duration, .durationDescending:
            let left = timeKeys[lhsIndex], right = timeKeys[rhsIndex]
            if left != right {
                return order.isAscending ? left < right : left > right
            }
            comparison = .orderedSame
        case .sourceDate, .sourceDateOldest:
            switch (lhs.lastModified, rhs.lastModified) {
            case let (lhsDate?, rhsDate?) where lhsDate != rhsDate:
                return order == .sourceDate ? lhsDate > rhsDate : lhsDate < rhsDate
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                comparison = .orderedSame
            }
        case .format, .formatDescending:
            comparison = lhs.fileFormat.displayName.compare(rhs.fileFormat.displayName)
        case .playCount, .playCountDescending:
            let lhsCount = sortValues.playCountsBySongID[lhs.id, default: 0]
            let rhsCount = sortValues.playCountsBySongID[rhs.id, default: 0]
            if lhsCount != rhsCount {
                return order.isAscending ? lhsCount < rhsCount : lhsCount > rhsCount
            }
            comparison = .orderedSame
        case .serverPlayCount, .serverPlayCountDescending:
            if let result = optionalValueOrder(
                lhs.serverPlayCount,
                rhs.serverPlayCount,
                ascending: order.isAscending
            ) {
                return result
            }
            comparison = .orderedSame
        case .source, .sourceDescending:
            let lhsName = sortValues.sourceNamesByID[lhs.sourceID] ?? lhs.sourceID
            let rhsName = sortValues.sourceNamesByID[rhs.sourceID] ?? rhs.sourceID
            comparison = lhsName.localizedCompare(rhsName)
        case .year, .yearDescending:
            if let result = optionalValueOrder(
                lhs.year,
                rhs.year,
                ascending: order.isAscending
            ) {
                return result
            }
            comparison = .orderedSame
        case .bitRate, .bitRateDescending:
            if let result = optionalValueOrder(
                lhs.bitRate,
                rhs.bitRate,
                ascending: order.isAscending
            ) {
                return result
            }
            comparison = .orderedSame
        case .bitDepth, .bitDepthDescending:
            if let result = optionalValueOrder(
                lhs.bitDepth,
                rhs.bitDepth,
                ascending: order.isAscending
            ) {
                return result
            }
            comparison = .orderedSame
        case .downloaded, .downloadedFirst:
            let lhsDownloaded = sortValues.downloadedSongIDs.contains(lhs.id)
            let rhsDownloaded = sortValues.downloadedSongIDs.contains(rhs.id)
            if lhsDownloaded != rhsDownloaded {
                return order.isAscending ? !lhsDownloaded : lhsDownloaded
            }
            comparison = .orderedSame
        }

        if comparison == .orderedSame {
            return lhs.id < rhs.id
        }
        switch order {
        case .titleDescending, .fileNameDescending, .artistDescending, .albumDescending, .sourceDate,
                .formatDescending, .sourceDescending:
            return comparison == .orderedDescending
        case .title, .fileName, .artist, .album, .dateAdded, .dateAddedOldest,
                .sourceDateOldest, .format, .source:
            return comparison == .orderedAscending
        case .duration, .durationDescending, .playCount, .playCountDescending,
                .serverPlayCount, .serverPlayCountDescending, .year, .yearDescending,
                .bitRate, .bitRateDescending, .bitDepth, .bitDepthDescending,
                .downloaded, .downloadedFirst:
            return false
        }
    }

    /// Missing provider metadata always stays after known values, independent
    /// of direction. A nil return means the values are equal and the stable ID
    /// tie-breaker should decide their order.
    private static func optionalValueOrder<Value: Comparable>(
        _ lhs: Value?,
        _ rhs: Value?,
        ascending: Bool
    ) -> Bool? {
        switch (lhs, rhs) {
        case let (lhs?, rhs?) where lhs != rhs:
            return ascending ? lhs < rhs : lhs > rhs
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return nil
        }
    }
}

public extension SongListSnapshot {
    /// 只排序、不建快照。歌单、专辑这类几百到几千首的小列表用不上快照里的
    /// 分区统计和索引条,但排序规则必须和曲库列表一模一样(本地化比较、空值
    /// 归位、按 id 的稳定兜底),所以这里直接借用同一套比较器。
    static func sortedSongs(
        _ songs: [Song],
        order: LibrarySongSortOrder,
        sortValues: SongListSortValues = .empty
    ) -> [Song] {
        guard songs.count > 1 else { return songs }
        guard let indices = try? SongListSnapshotBuilder.sortedIndices(
            songs: songs,
            order: order,
            sortValues: sortValues,
            checkCancellation: {}
        ) else { return songs }
        return indices.map { songs[$0] }
    }
}
