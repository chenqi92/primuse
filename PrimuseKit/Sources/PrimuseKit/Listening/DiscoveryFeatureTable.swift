import Foundation

/// 推荐引擎(`MusicDiscoveryEngine`)按一份歌曲列表建的特征表:每首歌的文本字段折叠一次、按整数键
/// 比较。与原先 App 里的 `FeatureIndex` 逐项相同(同一套折叠、同一套键、同一套打分),只是存法换了:
/// 表按固定格式排在一块连续内存里,整库那份写进 Caches 下的文件再只读映射回来,常驻的只有干净页。
///
/// 布局(小端,各段 8 字节对齐):文件头 → dateAdded、duration、year、artistIdentity、albumIdentity
/// (各 8 字节 × n) → albumID、albumTitle、artistID、artistName、genre、folder、source(各 4 字节 × n)
/// → 标志位(1 字节 × n:可播放、有封面、有年份,原样的艺人名、专辑名、风格非空) → id、标题(偏移表 + 正文) → 文本键表、源键表
/// (按 Swift 字符串顺序排好的文本 + 键,查键用二分,与字典查找同一个相等口径)。
public final class DiscoveryFeatureTable: @unchecked Sendable {
    /// Nil or empty after normalization: never equal to anything.
    public static let noKey: Int32 = -1
    /// 这个进程的标记:写进文件头,别的进程(上一次启动)留下的文件修订号同名也不认。
    public static let processToken = UUID()

    public let count: Int
    public let revision: UInt64
    public let ids: DiscoveryStringColumn
    public let titles: DiscoveryStringColumn
    public let dateAdded: DiscoveryDateColumn
    public let duration: DiscoveryDoubleColumn
    public let year: DiscoveryOptionalIntColumn
    public let artistIdentity: DiscoveryInt64Column
    public let albumIdentity: DiscoveryInt64Column
    public let albumID: DiscoveryInt32Column
    public let albumTitle: DiscoveryInt32Column
    public let artistID: DiscoveryInt32Column
    public let artistName: DiscoveryInt32Column
    public let genre: DiscoveryInt32Column
    public let folder: DiscoveryInt32Column
    public let source: DiscoveryInt32Column
    public let playable: DiscoveryFlagColumn
    public let hasCoverArt: DiscoveryFlagColumn
    /// Normalized text → key. Shared by every folded field; keys are only ever compared within the same field.
    public let textKeys: DiscoveryKeyTable
    public let sourceKeys: DiscoveryKeyTable
    /// 是不是映射文件(否则是进程里的一块内存)。
    public let isMapped: Bool

    private let storage: DiscoveryFeatureStorage

    init(storage: DiscoveryFeatureStorage, layout: DiscoveryFeatureLayout, revision: UInt64) {
        self.storage = storage
        self.revision = revision
        self.isMapped = storage.isMapped
        count = layout.count
        let base = storage.base
        func int64(_ section: Int) -> DiscoveryInt64Column {
            DiscoveryInt64Column(base: base + layout.offsets[section], count: layout.count, owner: storage)
        }
        func int32(_ index: Int) -> DiscoveryInt32Column {
            DiscoveryInt32Column(base: base + layout.offsets[DiscoveryFeatureLayout.firstInt32 + index], count: layout.count, owner: storage)
        }
        dateAdded = DiscoveryDateColumn(base: base + layout.offsets[0], count: layout.count, owner: storage)
        duration = DiscoveryDoubleColumn(base: base + layout.offsets[1], count: layout.count, owner: storage)
        let flags = base + layout.offsets[DiscoveryFeatureLayout.flagsSection]
        year = DiscoveryOptionalIntColumn(values: base + layout.offsets[2], flags: flags, count: layout.count, owner: storage)
        artistIdentity = int64(3)
        albumIdentity = int64(4)
        albumID = int32(0)
        albumTitle = int32(1)
        artistID = int32(2)
        artistName = int32(3)
        genre = int32(4)
        folder = int32(5)
        source = int32(6)
        playable = DiscoveryFlagColumn(base: flags, mask: DiscoveryFeatureLayout.playableFlag, count: layout.count, owner: storage)
        hasCoverArt = DiscoveryFlagColumn(base: flags, mask: DiscoveryFeatureLayout.coverFlag, count: layout.count, owner: storage)
        ids = DiscoveryStringColumn(
            offsets: base + layout.offsets[DiscoveryFeatureLayout.idsSection],
            blob: base + layout.offsets[DiscoveryFeatureLayout.idsSection + 1], count: layout.count, owner: storage
        )
        titles = DiscoveryStringColumn(
            offsets: base + layout.offsets[DiscoveryFeatureLayout.titlesSection],
            blob: base + layout.offsets[DiscoveryFeatureLayout.titlesSection + 1], count: layout.count, owner: storage
        )
        textKeys = DiscoveryKeyTable(
            texts: DiscoveryStringColumn(
                offsets: base + layout.offsets[DiscoveryFeatureLayout.textSection],
                blob: base + layout.offsets[DiscoveryFeatureLayout.textSection + 1], count: layout.textCount, owner: storage
            ),
            keys: DiscoveryInt32Column(base: base + layout.offsets[DiscoveryFeatureLayout.textSection + 2], count: layout.textCount, owner: storage)
        )
        sourceKeys = DiscoveryKeyTable(
            texts: DiscoveryStringColumn(
                offsets: base + layout.offsets[DiscoveryFeatureLayout.sourceSection],
                blob: base + layout.offsets[DiscoveryFeatureLayout.sourceSection + 1], count: layout.sourceCount, owner: storage
            ),
            keys: DiscoveryInt32Column(base: base + layout.offsets[DiscoveryFeatureLayout.sourceSection + 2], count: layout.sourceCount, owner: storage)
        )
    }

    /// 占用的字节数(映射文件是文件长度)。
    public var byteCount: Int { storage.length }

    // MARK: - Building

    /// 在进程里建一份(小范围、临时用)。被取消时返回 nil。
    public static func make(songs: some Collection<Song>, isCancelled: () -> Bool = { false }) -> DiscoveryFeatureTable? {
        guard let columns = DiscoveryFeatureColumns(songs: songs, isCancelled: isCancelled) else { return nil }
        return try? columns.makeTable()
    }

    /// 写进 `url`(先写临时文件再换上)并只读映射回来。
    public static func writeMapped(
        _ columns: DiscoveryFeatureColumns,
        to url: URL,
        revision: UInt64,
        token: UUID = processToken
    ) throws -> DiscoveryFeatureTable {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        do {
            try columns.write(to: temporary, revision: revision, token: token)
            // rename 原子地换上:正映射着旧文件的那份照样可读,别的线程不会看到写了一半的文件。
            guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        guard let table = openMapped(at: url, revision: revision, count: columns.count, token: token) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return table
    }

    /// 映射一个已写好的文件;不是这个进程、这个修订号、这个条数写的,或格式不对,返回 nil。
    public static func openMapped(at url: URL, revision: UInt64, count: Int, token: UUID = processToken) -> DiscoveryFeatureTable? {
        guard let storage = DiscoveryFeatureStorage(mapping: url),
              storage.header.matches(token: token, revision: revision, count: count),
              let layout = DiscoveryFeatureLayout(validating: storage.header, length: storage.length) else { return nil }
        return DiscoveryFeatureTable(storage: storage, layout: layout, revision: revision)
    }

    // MARK: - Features and scoring

    public func feature(at position: Int) -> DiscoveryFeature {
        DiscoveryFeature(
            id: ids[position],
            albumID: albumID[position],
            albumTitle: albumTitle[position],
            artistID: artistID[position],
            artistName: artistName[position],
            genre: genre[position],
            folder: folder[position],
            source: source[position],
            year: year[position],
            duration: duration[position]
        )
    }

    /// Features of a song that may not be in the list (a radio seed). Text
    /// absent from the index cannot equal any indexed song's text.
    public func feature(for song: Song) -> DiscoveryFeature {
        func key(_ text: String?) -> Int32 {
            guard let text else { return Self.noKey }
            let value = DiscoveryFeatureText.normalized(text)
            guard !value.isEmpty else { return Self.noKey }
            return textKeys[value] ?? -2
        }
        let folderText = DiscoveryFeatureText.parentFolder(song.filePath)
        return DiscoveryFeature(
            id: song.id,
            albumID: key(song.albumID),
            albumTitle: key(song.albumTitle),
            artistID: key(song.artistID),
            artistName: key(song.artistName),
            genre: key(GenreTagValues.primary(in: song.genre)),
            folder: folderText.isEmpty ? Self.noKey : (textKeys[folderText] ?? -2),
            source: sourceKeys[song.sourceID] ?? -2,
            year: song.year,
            duration: song.duration
        )
    }

    /// 电台不为至少五位艺人共用的专辑或文件夹加分。分开判断专辑名和 ID，
    /// 避免不同艺人的同名专辑影响同一张唱片内的推荐。
    public func radioSeedFeature(for song: Song) -> DiscoveryFeature {
        let seed = feature(for: song)
        func specificKey(_ key: Int32, in column: DiscoveryInt32Column, sameSource: Bool = false) -> Int32 {
            guard key >= 0 else { return key }
            var artists = Set<Int32>()
            for position in column.indices where column[position] == key {
                if sameSource && source[position] != seed.source { continue }
                let name = artistName[position]
                let artist = name >= 0 ? name : artistID[position]
                guard artist >= 0 else { continue }
                artists.insert(artist)
                if artists.count >= 5 { return Self.noKey }
            }
            return key
        }
        return DiscoveryFeature(
            id: seed.id,
            albumID: specificKey(seed.albumID, in: albumID),
            albumTitle: specificKey(seed.albumTitle, in: albumTitle),
            artistID: seed.artistID, artistName: seed.artistName, genre: seed.genre,
            folder: specificKey(seed.folder, in: folder, sameSource: true),
            source: seed.source, year: seed.year, duration: seed.duration
        )
    }

    private static func keysMatch(_ lhs: Int32, _ rhs: Int32) -> Bool {
        lhs >= 0 && lhs == rhs
    }

    /// Scoring over interned features; identical rules and weights to the
    /// string comparison it replaces (folded, non-empty equality).
    public func similarity(between seed: DiscoveryFeature, at position: Int) -> DiscoverySimilarity {
        Self.similarity(
            between: seed, albumID: albumID[position], albumTitle: albumTitle[position], artistID: artistID[position],
            artistName: artistName[position], genre: genre[position], year: year[position], duration: duration[position],
            source: source[position], folder: folder[position]
        )
    }

    /// 同上,候选的特征直接给(目录一遍扫时没有表;键出自同一个 `DiscoveryFeatureInterner`)。
    public static func similarity(between seed: DiscoveryFeature, and candidate: DiscoveryFeature) -> DiscoverySimilarity {
        similarity(
            between: seed, albumID: candidate.albumID, albumTitle: candidate.albumTitle, artistID: candidate.artistID,
            artistName: candidate.artistName, genre: candidate.genre, year: candidate.year, duration: candidate.duration,
            source: candidate.source, folder: candidate.folder
        )
    }

    @inline(__always)
    private static func similarity(
        between seed: DiscoveryFeature, albumID: Int32, albumTitle: Int32, artistID: Int32, artistName: Int32,
        genre: Int32, year: Int?, duration candidateDuration: TimeInterval, source: Int32, folder: Int32
    ) -> DiscoverySimilarity {
        var score: Double = 0
        var reasons = DiscoverySimilarityReasons()

        if keysMatch(seed.albumID, albumID) || keysMatch(seed.albumTitle, albumTitle) {
            score += 46
            reasons.insert(.sameAlbum)
        }

        if keysMatch(seed.artistID, artistID) || keysMatch(seed.artistName, artistName) {
            score += 40
            reasons.insert(.sameArtist)
        }

        if keysMatch(seed.genre, genre) {
            score += 30
            reasons.insert(.sameGenre)
        }

        if let seedYear = seed.year, let candidateYear = year {
            let delta = abs(seedYear - candidateYear)
            if delta <= 2 {
                score += 10
                reasons.insert(.sameEra)
            } else if delta <= 6 {
                score += 5
                reasons.insert(.sameEra)
            }
        }

        if seed.duration > 30, candidateDuration > 30 {
            let delta = abs(seed.duration - candidateDuration)
            let ratio = delta / max(seed.duration, candidateDuration)
            if ratio <= 0.12 {
                score += 7
                reasons.insert(.similarDuration)
            } else if ratio <= 0.22 {
                score += 3
            }
        }

        if seed.source == source, keysMatch(seed.folder, folder) {
            score += 12
            reasons.insert(.sameFolder)
        }

        return DiscoverySimilarity(score: score, reasons: reasons)
    }
}

/// The comparison features of one song, as keys into a `DiscoveryFeatureTable`.
public struct DiscoveryFeature: Sendable {
    public let id: String
    public let albumID: Int32
    public let albumTitle: Int32
    public let artistID: Int32
    public let artistName: Int32
    public let genre: Int32
    public let folder: Int32
    public let source: Int32
    public let year: Int?
    public let duration: TimeInterval
}

/// 打分给出的理由。位的先后与推荐引擎 `ReasonSet` 里前六个理由的先后一致。
public struct DiscoverySimilarityReasons: OptionSet, Sendable, Hashable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let sameAlbum = Self(rawValue: 1 << 0)
    public static let sameArtist = Self(rawValue: 1 << 1)
    public static let sameGenre = Self(rawValue: 1 << 2)
    public static let sameEra = Self(rawValue: 1 << 3)
    public static let similarDuration = Self(rawValue: 1 << 4)
    public static let sameFolder = Self(rawValue: 1 << 5)
}

public struct DiscoverySimilarity: Sendable, Equatable {
    public var score: Double
    public var reasons: DiscoverySimilarityReasons
}

/// 推荐引擎的文本折叠(原 App 里 `MusicDiscoveryEngine` 的同名函数)。
public enum DiscoveryFeatureText {
    public static func normalized(_ text: String) -> String {
        text
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// `(path as NSString).deletingLastPathComponent` without bridging every
    /// song's path; shapes it does not handle the same way go to NSString.
    public static func folderPath(of path: String) -> String {
        AlbumArtistInferencePolicy.directory(ofPath: path)
    }

    public static func normalizedFolder(_ folder: String) -> String {
        guard folder != "." else { return "" }
        return normalized(folder)
    }

    public static func parentFolder(_ path: String) -> String {
        normalizedFolder(folderPath(of: path))
    }
}

// MARK: - Building the columns

/// 特征表与流式打分(目录一遍扫,不建表)共用的折叠与键:同一段文本按 `DiscoveryFeatureText` 折叠后同一个键,
/// 空的是 `noKey`;同一首歌在列表第 `position` 位时的特征与艺人、专辑归属(`row`)。按同一个先后喂进来的歌,
/// 两边得到的键与归属逐个相同。
public struct DiscoveryFeatureInterner {
    public private(set) var textKeys: [String: Int32] = [:]
    public private(set) var sourceKeys: [String: Int32] = [:]
    /// Raw text → key while building. A library repeats the same album,
    /// artist and genre strings across every track, and folding each one
    /// again was most of the build (a million songs: tens of seconds).
    private var rawTextKeys: [String: Int32] = [:]
    private var folderKeys: [String: Int32] = [:]
    private var albumTitleIdentityKeys: [AlbumTitleIdentity: Int64] = [:]

    private struct AlbumTitleIdentity: Hashable {
        let artist: Int64
        let title: Int32
    }

    public init() {}

    /// 列表里一首歌的特征与归属。
    public struct Row {
        public let feature: DiscoveryFeature
        public let artistIdentity: Int64
        public let albumIdentity: Int64
    }

    public mutating func row(_ song: Song, position: Int) -> Row {
        row(DiscoveryFeatureFields(song), position: position)
    }

    /// 同上,只给建表读的那几项(目录流式建时从投影来,不解整首歌)。
    mutating func row(_ song: DiscoveryFeatureFields, position: Int) -> Row {
        let albumIDKey = intern(song.albumID)
        let albumTitleKey = intern(song.albumTitle)
        let artistIDKey = intern(song.artistID)
        let artistNameKey = intern(song.artistName)
        let feature = DiscoveryFeature(
            id: song.id,
            albumID: albumIDKey,
            albumTitle: albumTitleKey,
            artistID: artistIDKey,
            artistName: artistNameKey,
            genre: intern(GenreTagValues.primary(in: song.genre)),
            folder: internFolder(of: song.filePath),
            source: internSource(song.sourceID),
            year: song.year,
            duration: song.duration
        )
        // Same precedence as `artistIdentity(_:)` / `albumIdentity(_:artistKey:)`:
        // id, then name/title, then the song itself.
        let artistKey: Int64
        if artistIDKey != DiscoveryFeatureTable.noKey {
            artistKey = Int64(artistIDKey)
        } else if artistNameKey != DiscoveryFeatureTable.noKey {
            artistKey = (1 << 32) | Int64(artistNameKey)
        } else {
            artistKey = (2 << 32) | Int64(position)
        }
        let albumKey: Int64
        if albumIDKey != DiscoveryFeatureTable.noKey {
            albumKey = Int64(albumIDKey)
        } else if albumTitleKey != DiscoveryFeatureTable.noKey {
            let pair = AlbumTitleIdentity(artist: artistKey, title: albumTitleKey)
            let next = (1 << 40) | Int64(albumTitleIdentityKeys.count)
            albumKey = albumTitleIdentityKeys[pair, default: next]
            if albumTitleIdentityKeys[pair] == nil { albumTitleIdentityKeys[pair] = next }
        } else {
            albumKey = (2 << 40) | Int64(position)
        }
        return Row(feature: feature, artistIdentity: artistKey, albumIdentity: albumKey)
    }

    /// 不在列表里的一首(续播、电台的种子)的特征,键在同一套里:列表里有同样文本的歌就与它相等。
    public mutating func seedFeature(for song: Song) -> DiscoveryFeature {
        DiscoveryFeature(
            id: song.id,
            albumID: intern(song.albumID),
            albumTitle: intern(song.albumTitle),
            artistID: intern(song.artistID),
            artistName: intern(song.artistName),
            genre: intern(GenreTagValues.primary(in: song.genre)),
            folder: internFolder(of: song.filePath),
            source: internSource(song.sourceID),
            year: song.year,
            duration: song.duration
        )
    }

    /// 建完不再要的查找缓存。
    public mutating func dropBuildCaches() {
        rawTextKeys = [:]
        folderKeys = [:]
        albumTitleIdentityKeys = [:]
    }

    private mutating func intern(_ text: String?) -> Int32 {
        guard let text else { return DiscoveryFeatureTable.noKey }
        if let key = rawTextKeys[text] { return key }
        let key = internNormalized(DiscoveryFeatureText.normalized(text))
        rawTextKeys[text] = key
        return key
    }

    private mutating func internFolder(of path: String) -> Int32 {
        let folder = DiscoveryFeatureText.folderPath(of: path)
        if let key = folderKeys[folder] { return key }
        let key = internNormalized(DiscoveryFeatureText.normalizedFolder(folder))
        folderKeys[folder] = key
        return key
    }

    private mutating func internNormalized(_ value: String) -> Int32 {
        guard !value.isEmpty else { return DiscoveryFeatureTable.noKey }
        if let key = textKeys[value] { return key }
        let key = Int32(textKeys.count)
        textKeys[value] = key
        return key
    }

    private mutating func internSource(_ sourceID: String) -> Int32 {
        if let key = sourceKeys[sourceID] { return key }
        let key = Int32(sourceKeys.count)
        sourceKeys[sourceID] = key
        return key
    }
}

// MARK: - Columns

public struct DiscoveryInt32Column: RandomAccessCollection, @unchecked Sendable {
    let base: UnsafeRawPointer
    public let count: Int
    let owner: DiscoveryFeatureStorage
    public var startIndex: Int { 0 }
    public var endIndex: Int { count }
    public subscript(position: Int) -> Int32 {
        Int32(littleEndian: base.loadUnaligned(fromByteOffset: position &* 4, as: Int32.self))
    }
}

public struct DiscoveryInt64Column: RandomAccessCollection, @unchecked Sendable {
    let base: UnsafeRawPointer
    public let count: Int
    let owner: DiscoveryFeatureStorage
    public var startIndex: Int { 0 }
    public var endIndex: Int { count }
    public subscript(position: Int) -> Int64 {
        Int64(littleEndian: base.loadUnaligned(fromByteOffset: position &* 8, as: Int64.self))
    }
}

public struct DiscoveryDoubleColumn: RandomAccessCollection, @unchecked Sendable {
    let base: UnsafeRawPointer
    public let count: Int
    let owner: DiscoveryFeatureStorage
    public var startIndex: Int { 0 }
    public var endIndex: Int { count }
    public subscript(position: Int) -> Double {
        Double(bitPattern: UInt64(littleEndian: base.loadUnaligned(fromByteOffset: position &* 8, as: UInt64.self)))
    }
}

public struct DiscoveryDateColumn: RandomAccessCollection, @unchecked Sendable {
    let base: UnsafeRawPointer
    public let count: Int
    let owner: DiscoveryFeatureStorage
    public var startIndex: Int { 0 }
    public var endIndex: Int { count }
    public subscript(position: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: Double(bitPattern: UInt64(
            littleEndian: base.loadUnaligned(fromByteOffset: position &* 8, as: UInt64.self)
        )))
    }
}

public struct DiscoveryOptionalIntColumn: RandomAccessCollection, @unchecked Sendable {
    let values: UnsafeRawPointer
    let flags: UnsafeRawPointer
    public let count: Int
    let owner: DiscoveryFeatureStorage
    public var startIndex: Int { 0 }
    public var endIndex: Int { count }
    public subscript(position: Int) -> Int? {
        guard flags.load(fromByteOffset: position, as: UInt8.self) & DiscoveryFeatureLayout.yearFlag != 0 else { return nil }
        return Int(Int64(littleEndian: values.loadUnaligned(fromByteOffset: position &* 8, as: Int64.self)))
    }
}

public struct DiscoveryFlagColumn: RandomAccessCollection, @unchecked Sendable {
    let base: UnsafeRawPointer
    let mask: UInt8
    public let count: Int
    let owner: DiscoveryFeatureStorage
    public var startIndex: Int { 0 }
    public var endIndex: Int { count }
    public subscript(position: Int) -> Bool {
        base.load(fromByteOffset: position, as: UInt8.self) & mask != 0
    }
}

public struct DiscoveryStringColumn: RandomAccessCollection, @unchecked Sendable {
    let offsets: UnsafeRawPointer
    let blob: UnsafeRawPointer
    public let count: Int
    let owner: DiscoveryFeatureStorage
    public var startIndex: Int { 0 }
    public var endIndex: Int { count }
    public subscript(position: Int) -> String {
        let lower = Int(UInt32(littleEndian: offsets.loadUnaligned(fromByteOffset: position &* 4, as: UInt32.self)))
        let upper = Int(UInt32(littleEndian: offsets.loadUnaligned(fromByteOffset: (position &+ 1) &* 4, as: UInt32.self)))
        return String(decoding: UnsafeRawBufferPointer(start: blob + lower, count: upper - lower), as: UTF8.self)
    }
}

/// 文本 → 键。按 Swift 字符串的先后排好,二分查找;相等用 `==`(与字典同一个口径:规范等价的写法算同一个)。
public struct DiscoveryKeyTable: @unchecked Sendable {
    let texts: DiscoveryStringColumn
    let keys: DiscoveryInt32Column

    public var count: Int { texts.count }

    public subscript(text: String) -> Int32? {
        var lower = 0
        var upper = texts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            let candidate = texts[middle]
            if candidate == text { return keys[middle] }
            if candidate < text { lower = middle + 1 } else { upper = middle }
        }
        return nil
    }

    /// 全部条目(测试与诊断用)。
    public var entries: [(text: String, key: Int32)] {
        (0..<texts.count).map { (texts[$0], keys[$0]) }
    }
}

// MARK: - Storage and layout

struct DiscoveryFeatureHeader {
    static let magic: [UInt8] = Array("PDFTv001".utf8)
    static let size = 128

    var token: UUID
    var revision: UInt64
    var count: Int
    var textCount: Int
    var sourceCount: Int
    var idsBlob: Int
    var titlesBlob: Int
    var textBlob: Int
    var sourceBlob: Int
    /// 落盘复用的表才有(R2,`DiscoveryFeatureTable+Persisted`):格式标记、文件头之后各字节的校验和、文件长度。
    /// 进程内的表与装着模型时写的那份这三项是 0(文件头的这一段原本就补零),字节与原来相同。
    var persistedMarker: UInt64 = 0
    var checksum: UInt64 = 0
    var fileLength: UInt64 = 0

    init(token: UUID, revision: UInt64, count: Int, textCount: Int, sourceCount: Int,
         idsBlob: Int, titlesBlob: Int, textBlob: Int, sourceBlob: Int) {
        self.token = token
        self.revision = revision
        self.count = count
        self.textCount = textCount
        self.sourceCount = sourceCount
        self.idsBlob = idsBlob
        self.titlesBlob = titlesBlob
        self.textBlob = textBlob
        self.sourceBlob = sourceBlob
    }

    init?(_ base: UnsafeRawPointer, length: Int) {
        guard length >= Self.size,
              Array(UnsafeRawBufferPointer(start: base, count: 8)) == Self.magic else { return nil }
        let uuid = UnsafeRawBufferPointer(start: base + 8, count: 16)
        token = UUID(uuid: (uuid[0], uuid[1], uuid[2], uuid[3], uuid[4], uuid[5], uuid[6], uuid[7],
                            uuid[8], uuid[9], uuid[10], uuid[11], uuid[12], uuid[13], uuid[14], uuid[15]))
        func value(_ index: Int) -> UInt64 {
            UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 24 + index * 8, as: UInt64.self))
        }
        revision = value(0)
        guard let count = Int(exactly: value(1)), let textCount = Int(exactly: value(2)),
              let sourceCount = Int(exactly: value(3)), let idsBlob = Int(exactly: value(4)),
              let titlesBlob = Int(exactly: value(5)), let textBlob = Int(exactly: value(6)),
              let sourceBlob = Int(exactly: value(7)) else { return nil }
        self.count = count
        self.textCount = textCount
        self.sourceCount = sourceCount
        self.idsBlob = idsBlob
        self.titlesBlob = titlesBlob
        self.textBlob = textBlob
        self.sourceBlob = sourceBlob
        persistedMarker = value(8)
        checksum = value(9)
        fileLength = value(10)
    }

    func matches(token: UUID, revision: UInt64, count: Int) -> Bool {
        self.token == token && self.revision == revision && self.count == count
    }

    var encoded: [UInt8] {
        var bytes = Self.magic
        withUnsafeBytes(of: token.uuid) { bytes.append(contentsOf: $0) }
        for value in [revision, UInt64(count), UInt64(textCount), UInt64(sourceCount), UInt64(idsBlob),
                      UInt64(titlesBlob), UInt64(textBlob), UInt64(sourceBlob), persistedMarker, checksum, fileLength] {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        bytes.append(contentsOf: [UInt8](repeating: 0, count: Self.size - bytes.count))
        return bytes
    }
}

/// 各段起点(由文件头里的条数与正文长度算出,不另存)。
struct DiscoveryFeatureLayout {
    static let firstInt32 = 5
    static let flagsSection = 12
    static let idsSection = 13
    static let titlesSection = 15
    static let textSection = 17
    static let sourceSection = 20
    static let playableFlag: UInt8 = 1 << 0
    static let coverFlag: UInt8 = 1 << 1
    static let yearFlag: UInt8 = 1 << 2
    static let artistNameFlag: UInt8 = 1 << 3
    static let albumTitleFlag: UInt8 = 1 << 4
    static let genreFlag: UInt8 = 1 << 5

    let count: Int
    let textCount: Int
    let sourceCount: Int
    let offsets: [Int]
    let length: Int

    init(header: DiscoveryFeatureHeader) {
        count = header.count
        textCount = header.textCount
        sourceCount = header.sourceCount
        let n = header.count
        let sizes: [Int] = [
            n * 8, n * 8, n * 8, n * 8, n * 8,          // 0–4:dateAdded、duration、year、artistIdentity、albumIdentity
            n * 4, n * 4, n * 4, n * 4, n * 4, n * 4, n * 4, // 5–11:七个文本键列
            n,                                           // 12:标志位
            (n + 1) * 4, header.idsBlob,                 // 13–14:id
            (n + 1) * 4, header.titlesBlob,              // 15–16:标题
            (header.textCount + 1) * 4, header.textBlob, header.textCount * 4, // 17–19:文本键表
            (header.sourceCount + 1) * 4, header.sourceBlob, header.sourceCount * 4, // 20–22:源键表
        ]
        var offsets: [Int] = []
        var position = DiscoveryFeatureHeader.size
        for size in sizes {
            position = (position + 7) & ~7
            offsets.append(position)
            position += size
        }
        self.offsets = offsets
        length = (position + 7) & ~7
    }

    /// 算出的总长与文件长度对得上才用(`length` 为 nil 时不核对)。
    init?(validating header: DiscoveryFeatureHeader, length: Int?) {
        let maximum = Int(UInt32.max)
        guard header.count >= 0, header.count < maximum / 8, header.textCount >= 0, header.textCount < maximum / 4,
              header.sourceCount >= 0, header.sourceCount < maximum / 4,
              [header.idsBlob, header.titlesBlob, header.textBlob, header.sourceBlob].allSatisfy({ $0 >= 0 && $0 <= maximum })
        else { return nil }
        self.init(header: header)
        if let length, length != self.length { return nil }
    }
}

/// 一块只读的特征表字节:进程里分配的,或只读映射的文件。放掉时归还。
final class DiscoveryFeatureStorage: @unchecked Sendable {
    let base: UnsafeRawPointer
    let length: Int
    let isMapped: Bool
    let header: DiscoveryFeatureHeader
    private let allocated: UnsafeMutableRawPointer?

    var mutableBase: UnsafeMutableRawPointer { allocated! }

    init(allocating length: Int, header: DiscoveryFeatureHeader) {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: max(length, 1), alignment: 16)
        allocated = pointer
        base = UnsafeRawPointer(pointer)
        self.length = length
        self.header = header
        isMapped = false
    }

    init?(mapping url: URL) {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_size >= DiscoveryFeatureHeader.size else { return nil }
        let length = Int(status.st_size)
        guard let mapped = mmap(nil, length, PROT_READ, MAP_PRIVATE | MAP_FILE, descriptor, 0),
              mapped != MAP_FAILED else { return nil }
        guard let header = DiscoveryFeatureHeader(UnsafeRawPointer(mapped), length: length) else {
            munmap(mapped, length)
            return nil
        }
        base = UnsafeRawPointer(mapped)
        self.length = length
        self.header = header
        allocated = nil
        isMapped = true
    }

    deinit {
        if let allocated {
            allocated.deallocate()
        } else {
            munmap(UnsafeMutableRawPointer(mutating: base), length)
        }
    }
}

/// 顺序写出字节:写进一块内存,或经 64 KB 缓冲写进文件。整列一次交进来时也按 64 KB 分段写,缓冲不随列变大。
/// `startChecksum()` 之后写的每个字节都进校验和(落盘复用的表,文件头之后的部分)。
struct DiscoveryByteSink {
    private static let bufferSize = 1 << 16
    private var memory: UnsafeMutableRawPointer?
    private var capacity = 0
    private var file: FileHandle?
    private var buffer: [UInt8] = []
    private var checksum: DiscoveryFileChecksum?
    private(set) var position = 0

    init(memory: UnsafeMutableRawPointer, capacity: Int) {
        self.memory = memory
        self.capacity = capacity
    }

    init(file: FileHandle) {
        self.file = file
        buffer.reserveCapacity(Self.bufferSize)
    }

    /// 此后写的字节算进校验和。
    mutating func startChecksum() {
        checksum = DiscoveryFileChecksum()
    }

    /// 从 `startChecksum()` 起写过的字节的校验和(字节数是 8 的倍数时才完整)。
    var checksumValue: UInt64? { checksum?.value }

    mutating func append(string: String) throws {
        var string = string
        try string.withUTF8 { try append(raw: UnsafeRawBufferPointer($0)) }
    }

    mutating func append(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try append(raw: $0) }
    }

    mutating func append<T: FixedWidthInteger>(_ value: T) throws {
        var little = value.littleEndian
        try withUnsafeBytes(of: &little) { try append(raw: $0) }
    }

    /// 一整列(小端):与逐个 `append(_:)` 写出的字节相同。
    mutating func append<T: FixedWidthInteger>(contentsOf values: [T]) throws {
        #if _endian(little)
        try values.withUnsafeBytes { try append(raw: $0) }
        #else
        for value in values { try append(value) }
        #endif
    }

    mutating func pad(to offset: Int) throws {
        guard offset >= position else { throw CocoaError(.fileWriteUnknown) }
        let zeros = [UInt8](repeating: 0, count: offset - position)
        try append(zeros)
    }

    private mutating func append(raw: UnsafeRawBufferPointer) throws {
        guard !raw.isEmpty else { return }
        checksum?.add(raw)
        if let memory {
            guard position + raw.count <= capacity, let source = raw.baseAddress else { throw CocoaError(.fileWriteOutOfSpace) }
            (memory + position).copyMemory(from: source, byteCount: raw.count)
        } else {
            var offset = 0
            while offset < raw.count {
                let length = min(raw.count - offset, Self.bufferSize - buffer.count)
                buffer.append(contentsOf: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + length)]))
                offset += length
                if buffer.count >= Self.bufferSize { try flush() }
            }
        }
        position += raw.count
    }

    private mutating func flush() throws {
        guard let file, !buffer.isEmpty else { return }
        try file.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    mutating func finish() throws {
        try flush()
    }
}
