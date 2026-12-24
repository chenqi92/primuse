import Foundation
import os

public extension MusicSourceType {
    /// 只有路径本身不表达用户目录结构的源（按条目 ID 寻址的网盘、服务端曲库、UPnP）
    /// 才靠扫描索引里的 `providerHierarchy` 重建文件夹树。路径型云盘（Dropbox、百度网盘、
    /// InfiniCLOUD）直接按 `LibraryFolderPathPolicy` 解析路径，避免扫描中途或路径大小写
    /// 漂移时把歌曲落进「未分类」。
    var usesProviderFolderHierarchy: Bool {
        usesOpaqueDirectoryIdentifiers || isServerLibrary || self == .upnp
    }
}

/// 整库目录索引是照哪一份输入建的。新出现的歌曲页拿它和当下的输入比，一样才直接用上一页建好的那份。
///
/// 歌曲页每次出现都是新的一页（极简导航顶上换分类会把导航栈里这一页整个换掉），页里自己的
/// `LibraryFolderIndexStore` 跟着重建，目录版式每进一次都要在后台把整库重新分一遍目录，
/// 那段时间页上只有一个转圈。整库的目录只由下面这些决定，都没变时上一页那份照样是对的。
///
/// 有一样对不上就不用：歌曲增删、任何一次歌曲替换（哪怕只改了标签）、歌单（虚拟目录）、
/// 服务端的目录层级、源的设置。宁可多分一次，也不拿一份过期的目录给人看。
public struct LibraryFolderIndexReuseKey: Hashable, Sendable {
    /// 歌曲页用的那份歌（整库的音乐）换过几次。
    public let songsRevision: UInt64
    public let collectionRevision: Int
    /// 每次有歌被替换就换一个。
    public let replacementToken: UUID
    /// 歌单这类虚拟目录的版本。
    public let virtualCollectionRevision: Int
    /// 服务端、网盘扫描出来的目录层级的版本。
    public let hierarchyRevision: Int
    /// 各源的名字、扫描根目录、开关。
    public let sources: [LibraryFolderSourceDescriptor]
    /// 按曲库目录建时目录的修订号(目录不可读、按内存建时为 0)。目录比内存晚一拍,
    /// 同一份内存修订号下目录可能还没跟上,要一起对上才算同一份输入。
    public let catalogRevision: Int64

    public init(
        songsRevision: UInt64,
        collectionRevision: Int,
        replacementToken: UUID,
        virtualCollectionRevision: Int,
        hierarchyRevision: Int,
        sources: [LibraryFolderSourceDescriptor],
        catalogRevision: Int64 = 0
    ) {
        self.songsRevision = songsRevision
        self.collectionRevision = collectionRevision
        self.replacementToken = replacementToken
        self.virtualCollectionRevision = virtualCollectionRevision
        self.hierarchyRevision = hierarchyRevision
        self.sources = sources
        self.catalogRevision = catalogRevision
    }

    /// 只换了替换令牌（其余输入都没动）的同一份。歌曲页判断这次替换没动目录结构
    /// （只改了标签）时，用它把手里那份索引改记到新令牌下。
    public func replacingToken(_ token: UUID) -> LibraryFolderIndexReuseKey {
        LibraryFolderIndexReuseKey(
            songsRevision: songsRevision,
            collectionRevision: collectionRevision,
            replacementToken: token,
            virtualCollectionRevision: virtualCollectionRevision,
            hierarchyRevision: hierarchyRevision,
            sources: sources,
            catalogRevision: catalogRevision
        )
    }
}

/// 最近建好的那一份整库目录索引，给新出现的歌曲页在出现的那一帧同步取用。
///
/// 只留一份（整库那份；按源看的歌曲页不进来），存新的就放掉旧的。读写都上锁，主线程读、
/// 建好后写都可以。被换下、作废的那份由调用方决定在哪儿释放：十万首的索引在主线程上拆
/// 要好几毫秒。
public final class LibraryFolderIndexReuseCache: @unchecked Sendable {
    public static let shared = LibraryFolderIndexReuseCache()

    private let lock = NSLock()
    private var storedKey: LibraryFolderIndexReuseKey?
    private var storedIndex: LibraryFolderIndex?

    public init() {}

    /// 照 `key` 这份输入建的索引；没有、或者存着的是别的输入建的，返回 nil。
    public func index(for key: LibraryFolderIndexReuseKey) -> LibraryFolderIndex? {
        lock.withLock { storedKey == key ? storedIndex : nil }
    }

    /// 记下照 `key` 建好的索引，返回被换下来的那一份（同一份就返回 nil）。
    @discardableResult
    public func store(_ index: LibraryFolderIndex, for key: LibraryFolderIndexReuseKey) -> LibraryFolderIndex? {
        lock.withLock {
            let previous = storedIndex
            storedKey = key
            storedIndex = index
            return previous === index ? nil : previous
        }
    }

    /// 存着的正是 `index`、而且记在 `old` 下时，改记到 `new` 下（输入里只有不影响目录结构的那部分变了）。
    /// 期间已经换成别的索引或别的输入时不动，返回 false。
    @discardableResult
    public func rekey(_ index: LibraryFolderIndex, from old: LibraryFolderIndexReuseKey, to new: LibraryFolderIndexReuseKey) -> Bool {
        lock.withLock {
            guard storedIndex === index, storedKey == old else { return false }
            storedKey = new
            return true
        }
    }

    /// 不在键里的输入变了（网盘目录改了名之类）：整份作废，返回作废的那一份。
    @discardableResult
    public func removeAll() -> LibraryFolderIndex? {
        lock.withLock {
            let previous = storedIndex
            storedKey = nil
            storedIndex = nil
            return previous
        }
    }
}

/// 内存里还活着的文件夹索引一共有多少个文件夹。退到后台、内存告警时记进日志:该放的没放掉时看得出来。
public enum LibraryFolderIndexResidency {
    private static let nodes = OSAllocatedUnfairLock(initialState: 0)

    public static var nodeCount: Int { nodes.withLock { $0 } }

    /// 每份索引拿着一个,索引真正释放时才减掉。
    final class Token: Sendable {
        private let count: Int

        init(nodeCount: Int) {
            count = nodeCount
            nodes.withLock { $0 += nodeCount }
        }

        deinit {
            let count = count
            nodes.withLock { $0 -= count }
        }
    }
}

enum LibraryFolderSyncFileParentLookup: Equatable, Sendable {
    case notFound
    case found(String?)
}

/// 在不把整份 `SourceSyncIndex` 非目录条目展开成堆对象数组和 `[String: ...]` 字典的前提下，
/// 按文件路径查找文件行的 `parentPath`。
///
/// - 当所有活跃文件行都有 `key == path`（大多数按路径作键的网盘）时，直接复用 `SourceSyncIndex`
///   已有的内存映射哈希表，额外堆分配为 0。
/// - 当存在 `key != path` 的活跃文件行（服务端曲库 `hierarchy-song:`、115 等）时，仅建一个紧凑的
///   `[Int32]` 开放寻址索引直接比对 mmap/arena 中的 UTF-8 字节，不物化数十万个堆 `String`。
final class LibraryFolderSyncFileLookup: @unchecked Sendable {
    private enum Mode {
        case empty
        case directKey
        case pathSlots([Int32])
        case singleLinear
    }

    private static let emptySlot: Int32 = -1

    private let syncIndex: SourceSyncIndex
    private let storage: SourceSyncIndex.Storage
    private let semantics: LibraryFolderPathSemantics
    private let mode: Mode

    init?(
        syncIndex: SourceSyncIndex,
        semantics: LibraryFolderPathSemantics,
        singleLookup: Bool = false,
        isCancelled: () -> Bool = { false }
    ) {
        let storage = syncIndex.storage
        self.syncIndex = syncIndex
        self.storage = storage
        self.semantics = semantics

        guard !singleLookup else {
            self.mode = storage.liveCount == 0 ? .empty : .singleLinear
            return
        }

        let rowCount = storage.rowCount
        var fileCount = 0
        var allKeysEqualPaths = true

        storage.withArena { arena in
            for rowIndex in 0..<rowCount {
                let flags = storage.rowFlags(rowIndex)
                guard flags & (SourceSyncIndex.RowFlag.dead | SourceSyncIndex.RowFlag.isDirectory) == 0 else {
                    continue
                }
                fileCount += 1
                if allKeysEqualPaths {
                    let row = storage.row(rowIndex)
                    if (flags & SourceSyncIndex.RowFlag.keyPrefixMask) != 0 ||
                        !Self.bytesEqual(
                            row.keyOffset, row.keyLength,
                            row.pathOffset, row.pathLength,
                            in: arena
                        ) {
                        allKeysEqualPaths = false
                    }
                }
            }
        }

        guard fileCount > 0 else {
            self.mode = .empty
            return
        }
        if allKeysEqualPaths {
            self.mode = .directKey
            return
        }

        guard let slots = Self.buildPathSlots(
            fileCount: fileCount,
            storage: storage,
            semantics: semantics,
            isCancelled: isCancelled
        ) else {
            return nil
        }
        self.mode = .pathSlots(slots)
    }

    func parentPath(
        for path: String,
        cache: inout SourceSyncIndex.SharedStringCache
    ) -> LibraryFolderSyncFileParentLookup {
        switch mode {
        case .empty:
            return .notFound
        case .directKey:
            guard let found = storage.find(path) else { return .notFound }
            let flags = storage.rowFlags(found.row)
            guard flags & (SourceSyncIndex.RowFlag.dead | SourceSyncIndex.RowFlag.isDirectory) == 0 else {
                return .notFound
            }
            return .found(Self.parentString(atRow: found.row, in: storage, cache: &cache))
        case .pathSlots(let slots):
            guard let rowIndex = Self.findRow(for: path, slots: slots, in: storage) else {
                return .notFound
            }
            return .found(Self.parentString(atRow: rowIndex, in: storage, cache: &cache))
        case .singleLinear:
            return Self.singleParentPath(for: path, in: syncIndex, semantics: semantics)
        }
    }

    static func singleParentPath(
        for path: String,
        in syncIndex: SourceSyncIndex,
        semantics: LibraryFolderPathSemantics
    ) -> LibraryFolderSyncFileParentLookup {
        let storage = syncIndex.storage
        var cache = SourceSyncIndex.SharedStringCache()
        if let found = storage.find(path) {
            let flags = storage.rowFlags(found.row)
            if flags & (SourceSyncIndex.RowFlag.dead | SourceSyncIndex.RowFlag.isDirectory) == 0,
               Self.row(found.row, matchesPath: path, in: storage) {
                return .found(Self.parentString(atRow: found.row, in: storage, cache: &cache))
            }
        }
        let targetHash = SourceSyncKeyHash.hash(of: path)
        var bestRow: Int?
        var query = path
        query.withUTF8 { queryBytes in
            let queryIsASCII = !queryBytes.contains { $0 >= 0x80 }
            for rowIndex in 0..<storage.rowCount {
                let flags = storage.rowFlags(rowIndex)
                guard flags & (SourceSyncIndex.RowFlag.dead | SourceSyncIndex.RowFlag.isDirectory) == 0 else {
                    continue
                }
                guard Self.row(
                    rowIndex,
                    matchesPath: path,
                    queryBytes: queryBytes,
                    queryIsASCII: queryIsASCII,
                    targetHash: targetHash,
                    in: storage
                ) else { continue }
                if let currentBest = bestRow {
                    if Self.prefers(candidate: rowIndex, over: currentBest, storage: storage, semantics: semantics) {
                        bestRow = rowIndex
                    }
                } else {
                    bestRow = rowIndex
                }
            }
        }
        guard let bestRow else { return .notFound }
        return .found(Self.parentString(atRow: bestRow, in: storage, cache: &cache))
    }

    private static func buildPathSlots(
        fileCount: Int,
        storage: SourceSyncIndex.Storage,
        semantics: LibraryFolderPathSemantics,
        isCancelled: () -> Bool
    ) -> [Int32]? {
        let slotCount = max(8, fileCount + fileCount / 2 + 1)
        var slots = [Int32](repeating: emptySlot, count: slotCount)
        let rowCount = storage.rowCount
        var visited = 0

        for rowIndex in 0..<rowCount {
            let flags = storage.rowFlags(rowIndex)
            guard flags & (SourceSyncIndex.RowFlag.dead | SourceSyncIndex.RowFlag.isDirectory) == 0 else {
                continue
            }
            if visited.isMultiple(of: 256), isCancelled() { return nil }
            visited += 1

            let hash = pathHash(atRow: rowIndex, in: storage)
            var slot = Int((UInt64(hash) &* UInt64(slotCount)) >> 32)
            while true {
                let existing = Int(slots[slot])
                if existing < 0 {
                    slots[slot] = Int32(rowIndex)
                    break
                }
                if rowsHaveEqualPath(rowIndex, newHash: hash, existingRow: existing, in: storage) {
                    if prefers(candidate: rowIndex, over: existing, storage: storage, semantics: semantics) {
                        slots[slot] = Int32(rowIndex)
                    }
                    break
                }
                slot += 1
                if slot == slotCount { slot = 0 }
            }
        }
        return slots
    }

    private static func findRow(
        for path: String,
        slots: [Int32],
        in storage: SourceSyncIndex.Storage
    ) -> Int? {
        let slotCount = slots.count
        guard slotCount > 0 else { return nil }
        let targetHash = SourceSyncKeyHash.hash(of: path)
        var query = path
        return query.withUTF8 { queryBytes in
            let queryIsASCII = !queryBytes.contains { $0 >= 0x80 }
            var slot = Int((UInt64(targetHash) &* UInt64(slotCount)) >> 32)
            while true {
                let rowIndex = Int(slots[slot])
                if rowIndex < 0 { return nil }
                if row(
                    rowIndex,
                    matchesPath: path,
                    queryBytes: queryBytes,
                    queryIsASCII: queryIsASCII,
                    targetHash: targetHash,
                    in: storage
                ) {
                    return rowIndex
                }
                slot += 1
                if slot == slotCount { slot = 0 }
            }
        }
    }

    private static func row(
        _ rowIndex: Int,
        matchesPath path: String,
        in storage: SourceSyncIndex.Storage
    ) -> Bool {
        let targetHash = SourceSyncKeyHash.hash(of: path)
        var query = path
        return query.withUTF8 { queryBytes in
            let queryIsASCII = !queryBytes.contains { $0 >= 0x80 }
            return row(
                rowIndex,
                matchesPath: path,
                queryBytes: queryBytes,
                queryIsASCII: queryIsASCII,
                targetHash: targetHash,
                in: storage
            )
        }
    }

    private static func row(
        _ rowIndex: Int,
        matchesPath path: String,
        queryBytes: UnsafeBufferPointer<UInt8>,
        queryIsASCII: Bool,
        targetHash: UInt32,
        in storage: SourceSyncIndex.Storage
    ) -> Bool {
        let entry = storage.row(rowIndex)
        let length = Int(entry.pathLength)
        let byteMatch = storage.withArena { arena -> Bool in
            guard length == queryBytes.count else { return false }
            guard length > 0, let arenaBase = arena.baseAddress, let queryBase = queryBytes.baseAddress else {
                return true
            }
            return memcmp(arenaBase + Int(entry.pathOffset), queryBase, length) == 0
        }
        if byteMatch { return true }
        let rowASCII = storage.withArena { sliceIsASCII(entry.pathOffset, entry.pathLength, in: $0) }
        guard !(queryIsASCII && rowASCII) else { return false }
        guard pathHash(atRow: rowIndex, in: storage) == targetHash else { return false }
        return storage.string(entry.pathOffset, entry.pathLength) == path
    }

    private static func rowsHaveEqualPath(
        _ newRow: Int,
        newHash: UInt32,
        existingRow: Int,
        in storage: SourceSyncIndex.Storage
    ) -> Bool {
        let lhs = storage.row(newRow)
        let rhs = storage.row(existingRow)
        var exact = false
        var bothASCII = false
        storage.withArena { arena in
            exact = bytesEqual(lhs.pathOffset, lhs.pathLength, rhs.pathOffset, rhs.pathLength, in: arena)
            if !exact {
                bothASCII = sliceIsASCII(lhs.pathOffset, lhs.pathLength, in: arena) &&
                    sliceIsASCII(rhs.pathOffset, rhs.pathLength, in: arena)
            }
        }
        if exact { return true }
        guard !bothASCII else { return false }
        guard pathHash(atRow: existingRow, in: storage) == newHash else { return false }
        return storage.string(lhs.pathOffset, lhs.pathLength) == storage.string(rhs.pathOffset, rhs.pathLength)
    }

    private static func pathHash(atRow rowIndex: Int, in storage: SourceSyncIndex.Storage) -> UInt32 {
        let entry = storage.row(rowIndex)
        return storage.withArena { arena in
            let slice: UnsafeBufferPointer<UInt8> = entry.pathLength > 0
                ? UnsafeBufferPointer(
                    rebasing: arena[Int(entry.pathOffset)..<Int(entry.pathOffset) + Int(entry.pathLength)]
                )
                : UnsafeBufferPointer(start: nil, count: 0)
            return SourceSyncKeyHash.hash(utf8: slice)
        }
    }

    private static func bytesEqual(
        _ offsetA: UInt32, _ lengthA: UInt32,
        _ offsetB: UInt32, _ lengthB: UInt32,
        in arena: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        guard lengthA == lengthB else { return false }
        guard lengthA > 0, let base = arena.baseAddress else { return true }
        if offsetA == offsetB { return true }
        return memcmp(base + Int(offsetA), base + Int(offsetB), Int(lengthA)) == 0
    }

    private static func sliceIsASCII(
        _ offset: UInt32,
        _ length: UInt32,
        in arena: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        guard length > 0, let base = arena.baseAddress else { return true }
        let start = Int(offset)
        let end = start + Int(length)
        for index in start..<end where base[index] >= 0x80 {
            return false
        }
        return true
    }

    private static func parentString(
        atRow rowIndex: Int,
        in storage: SourceSyncIndex.Storage,
        cache: inout SourceSyncIndex.SharedStringCache
    ) -> String? {
        let entry = storage.row(rowIndex)
        guard entry.flags & SourceSyncIndex.RowFlag.hasParent != 0 else { return nil }
        return cache.string(entry.parentOffset, entry.parentLength, in: storage)
    }

    /// Keep the exact duplicate-path winner order as `attachingProviderHierarchy` sorted before
    /// `Dictionary(..., uniquingKeysWith: { first, _ in first })` on directory-free file rows.
    private static func prefers(
        candidate: Int,
        over existing: Int,
        storage: SourceSyncIndex.Storage,
        semantics: LibraryFolderPathSemantics
    ) -> Bool {
        let lhsName = displayName(atRow: candidate, in: storage, semantics: semantics)
        let rhsName = displayName(atRow: existing, in: storage, semantics: semantics)
        let lhsNamed = lhsName?.isEmpty == false
        let rhsNamed = rhsName?.isEmpty == false
        if lhsNamed != rhsNamed { return lhsNamed }
        return (lhsName ?? "") < (rhsName ?? "")
    }

    private static func displayName(
        atRow rowIndex: Int,
        in storage: SourceSyncIndex.Storage,
        semantics: LibraryFolderPathSemantics
    ) -> String? {
        let entry = storage.row(rowIndex)
        if entry.flags & SourceSyncIndex.RowFlag.hasDisplayName != 0 {
            let trimmed = storage.string(entry.displayNameOffset, entry.displayNameLength)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        guard semantics == .hierarchical else { return nil }
        let path = storage.string(entry.pathOffset, entry.pathLength)
        guard path != "/" else { return nil }
        let component = (path as NSString).lastPathComponent
        return component.isEmpty ? nil : component
    }
}

extension LibraryFolderProviderHierarchy: Hashable {
    public static func == (lhs: LibraryFolderProviderHierarchy, rhs: LibraryFolderProviderHierarchy) -> Bool {
        lhs.roots == rhs.roots && lhs.items == rhs.items && lhs.syncIndex == rhs.syncIndex
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(roots)
        hasher.combine(items)
        hasher.combine(syncIndex?.count)
    }
}

struct LibraryFolderProviderPlacement {
    let root: LibraryFolderProviderRootDescriptor
    let folders: [LibraryFolderProviderItemDescriptor]
}

final class LibraryFolderProviderHierarchyResolver {
    let roots: [LibraryFolderProviderRootDescriptor]

    private let rootByPath: [String: LibraryFolderProviderRootDescriptor]
    private let itemByPath: [String: LibraryFolderProviderItemDescriptor]
    private let fileLookup: LibraryFolderSyncFileLookup?
    private let fallbackRoot: LibraryFolderProviderRootDescriptor?
    private var parentPathCache = SourceSyncIndex.SharedStringCache()

    convenience init(_ hierarchy: LibraryFolderProviderHierarchy) {
        self.init(hierarchy, singleLookup: false)
    }

    init(_ hierarchy: LibraryFolderProviderHierarchy, singleLookup: Bool) {
        var seenRoots = Set<String>()
        let roots = hierarchy.roots.filter { seenRoots.insert($0.path).inserted }
        self.roots = roots
        self.rootByPath = Dictionary(
            roots.map { ($0.path, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let directoryOnly = hierarchy.syncIndex != nil
        var itemsMap: [String: LibraryFolderProviderItemDescriptor] = [:]
        itemsMap.reserveCapacity(hierarchy.items.count)
        for item in hierarchy.items {
            if directoryOnly && !item.isDirectory { continue }
            if itemsMap[item.path] == nil { itemsMap[item.path] = item }
        }
        self.itemByPath = itemsMap
        self.fileLookup = hierarchy.syncIndex.flatMap {
            LibraryFolderSyncFileLookup(
                syncIndex: $0,
                semantics: hierarchy.pathSemantics,
                singleLookup: singleLookup
            )
        }
        self.fallbackRoot = roots.count == 1 && Self.isRootAlias(roots[0].path)
            ? roots[0]
            : nil
    }

    func placement(for itemPath: String) -> LibraryFolderProviderPlacement? {
        let startParent: String?
        if let fileLookup {
            guard itemByPath[itemPath] == nil else { return nil }
            guard case .found(let parent) = fileLookup.parentPath(for: itemPath, cache: &parentPathCache) else {
                return nil
            }
            startParent = parent
        } else {
            guard let item = itemByPath[itemPath], !item.isDirectory else { return nil }
            startParent = item.parentPath
        }

        var current = startParent
        var reversedFolders: [LibraryFolderProviderItemDescriptor] = []
        var visited = Set<String>()

        for _ in 0..<256 {
            guard let currentPath = current, !currentPath.isEmpty else {
                guard let fallbackRoot else { return nil }
                return LibraryFolderProviderPlacement(
                    root: fallbackRoot,
                    folders: Array(reversedFolders.reversed())
                )
            }
            guard visited.insert(currentPath).inserted else { return nil }
            if let root = rootByPath[currentPath] {
                return LibraryFolderProviderPlacement(
                    root: root,
                    folders: Array(reversedFolders.reversed())
                )
            }
            guard let folder = itemByPath[currentPath], folder.isDirectory else {
                guard let fallbackRoot else { return nil }
                return LibraryFolderProviderPlacement(
                    root: fallbackRoot,
                    folders: Array(reversedFolders.reversed())
                )
            }
            reversedFolders.append(folder)
            current = folder.parentPath
        }
        return nil
    }

    func nodeID(
        sourceID: String,
        for itemPath: String
    ) -> LibraryFolderNodeID? {
        guard let placement = placement(for: itemPath) else { return nil }
        if let folder = placement.folders.last {
            return LibraryFolderNodeID(
                sourceID: sourceID,
                kind: .folder,
                normalizedRelativePath: folder.path
            )
        }
        return LibraryFolderNodeID(
            sourceID: sourceID,
            kind: .scanRoot,
            normalizedRelativePath: placement.root.path
        )
    }

    private static func isRootAlias(_ path: String) -> Bool {
        let value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value == "/" || value.caseInsensitiveCompare("root") == .orderedSame
    }
}
