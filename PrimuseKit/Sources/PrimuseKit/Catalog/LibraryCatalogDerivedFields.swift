import Foundation
import GRDB

/// 每行的派生列(不依赖整库分组的部分)。`kind` 与 `folderKey` 由分组维护按行算好后填进来,
/// 与歌曲行一起写;`effectiveAlbumRef` 只由分组维护写。
struct LibraryCatalogDerivedFields {
    var fileNameKey: String
    var fileNameOverride: String?
    var titleKey: Data
    var sectionBucket: Int
    var durationKey: Double
    var discKey: Int
    var trackKey: Int
    var kind: Int
    var flags: Int
    var matchKey: String
    /// 路径原文(列里存的文本)的 47 位哈希:精确路径查询走它的索引,查到后再比原文。
    var pathHash: Int64
    /// 去掉首尾空白的专辑标题的 47 位哈希;没有专辑标题时为 nil。专辑艺人推断与专辑都在同一个
    /// 标题之内,增量维护按它取范围。
    var titleHash: Int64?
    var inferenceDirectory: String?
    var folderKey: Int64?

    var values: [CatalogValue] {
        [.text(fileNameKey), .optionalText(fileNameOverride), .blob(titleKey), .int(Int64(sectionBucket)),
         .real(durationKey), .int(Int64(discKey)), .int(Int64(trackKey)), .int(Int64(kind)), .int(Int64(flags)),
         .text(matchKey), .int(pathHash), titleHash.map(CatalogValue.int) ?? .null,
         .optionalText(inferenceDirectory), folderKey.map(CatalogValue.int) ?? .null]
    }

    func bind(to handle: OpaquePointer?, startingAt offset: Int32) {
        CatalogStatement.bindText(fileNameKey, handle: handle, index: offset)
        CatalogStatement.bindOptionalText(fileNameOverride, handle: handle, index: offset + 1)
        CatalogStatement.bindBlob(titleKey, handle: handle, index: offset + 2)
        CatalogStatement.bindInt(Int64(sectionBucket), handle: handle, index: offset + 3)
        CatalogStatement.bindReal(durationKey, handle: handle, index: offset + 4)
        CatalogStatement.bindInt(Int64(discKey), handle: handle, index: offset + 5)
        CatalogStatement.bindInt(Int64(trackKey), handle: handle, index: offset + 6)
        CatalogStatement.bindInt(Int64(kind), handle: handle, index: offset + 7)
        CatalogStatement.bindInt(Int64(flags), handle: handle, index: offset + 8)
        CatalogStatement.bindText(matchKey, handle: handle, index: offset + 9)
        CatalogStatement.bindInt(pathHash, handle: handle, index: offset + 10)
        CatalogStatement.bindOptionalInt64(titleHash, handle: handle, index: offset + 11)
        CatalogStatement.bindOptionalText(inferenceDirectory, handle: handle, index: offset + 12)
        CatalogStatement.bindOptionalInt64(folderKey, handle: handle, index: offset + 13)
    }

    static let columnNames = [
        "fileNameKey", "fileNameOverride", "titleKey", "sectionBucket", "durationKey", "discKey", "trackKey",
        "kind", "flags", "matchKey", "pathHash", "titleHash", "inferenceDirectory", "folderKey",
    ]

    /// 音乐源层面的设置,决定文件名列与目录列怎么算。
    struct SourceTraits: Sendable, Equatable {
        var fileNamesFromIndex = false
        var usesFolderParents = false
    }

    /// 同一分片内连续同专辑/同艺人的读音桶与标题哈希复用。
    struct SliceMemo {
        private var lastArtist: (raw: String, bucket: Int)?
        private var lastAlbum: (raw: String, bucket: Int, hash: Int64?)?

        mutating func artistBucket(for artistName: String?) -> Int {
            let raw = artistName ?? ""
            if let last = lastArtist, last.raw.utf8.elementsEqual(raw.utf8) { return last.bucket }
            let bucket = LibraryCollationPolicy.key(for: raw).bucketIndex
            lastArtist = (raw, bucket)
            return bucket
        }

        mutating func albumBucketAndHash(for albumTitle: String?) -> (bucket: Int, hash: Int64?) {
            let raw = albumTitle ?? ""
            if let last = lastAlbum, last.raw.utf8.elementsEqual(raw.utf8) { return (last.bucket, last.hash) }
            let bucket = LibraryCollationPolicy.key(for: raw).bucketIndex
            let hash = LibraryCatalogDerivedFields.titleHash(albumTitle: albumTitle)
            lastAlbum = (raw, bucket, hash)
            return (bucket, hash)
        }
    }

    /// 纯函数,可以多核并行算。`inferenceDirectory`、`kind`、`folderKey` 由调用方在写事务里补。
    static func make(
        for song: Song,
        source: SourceTraits,
        fileNameOverride: String?
    ) -> LibraryCatalogDerivedFields {
        var memo = SliceMemo()
        return make(for: song, source: source, fileNameOverride: fileNameOverride, memo: &memo)
    }

    static func make(
        for song: Song,
        source: SourceTraits,
        fileNameOverride: String?,
        memo: inout SliceMemo
    ) -> LibraryCatalogDerivedFields {
        let duration = song.appliedPlaybackRange?.songDuration ?? song.duration
        // 读音键的首字母下标就是字母索引(与 `indexLetter(for:)` 同一个函数,空名字归 "#")。
        let titleKey = LibraryCollationPolicy.songTitleKey(for: song.title)
        let titleBucket = titleKey.bucketIndex
        let artistBucket = memo.artistBucket(for: song.artistName)
        let (albumBucket, albumTitleHash) = memo.albumBucketAndHash(for: song.albumTitle)
        return LibraryCatalogDerivedFields(
            fileNameKey: columnText(fileNameOverride ?? fileName(for: song, fromIndex: source.fileNamesFromIndex)),
            fileNameOverride: fileNameOverride.map(columnText),
            titleKey: keyData(titleKey),
            sectionBucket: titleBucket | artistBucket << 5 | albumBucket << 10,
            durationKey: duration.isFinite ? max(0, duration) : 0,
            discKey: AlbumTrackOrder.discNumber(for: song),
            trackKey: AlbumTrackOrder.trackNumber(for: song) ?? Int.max,
            kind: LibraryCatalogContentKind.music.rawValue,
            flags: flags(for: song, duration: duration),
            matchKey: matchKey(forTitle: song.title),
            pathHash: pathHash(song.filePath),
            titleHash: albumTitleHash,
            inferenceDirectory: nil,
            folderKey: nil
        )
    }

    /// 列里存的文本:与 `LibraryCatalogSongCodec` 一样把 NUL 换成 U+FFFD(GRDB 按 C 字符串绑定)。
    static func columnText(_ value: String) -> String {
        value.utf8.contains(0) ? value.replacingOccurrences(of: "\0", with: "\u{FFFD}") : value
    }

    /// 两个标题按列里存的文本(`columnText`)的 UTF-8 字节逐字节比,与 SQLite 默认的 BINARY 比较一样
    /// (索引 `song_k_title` 的 `title` 列)。标题的读音键相同时内存里的比较器用它收尾,目录与内存给出同一个先后。
    /// 不用 `String <`:它按规范等价比,字节不同的两种写法(组合字符 / 预组合字符)会被判成同一个。
    static func compareBinary(_ lhs: String, _ rhs: String) -> ComparisonResult {
        var left = columnText(lhs)
        var right = columnText(rhs)
        return left.withUTF8 { leftBytes -> ComparisonResult in
            right.withUTF8 { rightBytes -> ComparisonResult in
                let common = min(leftBytes.count, rightBytes.count)
                if common > 0, let leftBase = leftBytes.baseAddress, let rightBase = rightBytes.baseAddress {
                    let order = memcmp(leftBase, rightBase, common)
                    if order != 0 { return order < 0 ? .orderedAscending : .orderedDescending }
                }
                if leftBytes.count == rightBytes.count { return .orderedSame }
                return leftBytes.count < rightBytes.count ? .orderedAscending : .orderedDescending
            }
        }
    }

    /// 稳定的 47 位哈希(FNV-1a 64 取高位):跨进程、跨版本不变,存进库里当索引键;
    /// 47 位以内的非负整数 SQLite 用 6 字节存。碰撞只多读几行,查询总会再比原文。
    static func stableHash(_ text: String) -> Int64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return Int64(bitPattern: hash >> 17)
    }

    static func pathHash(_ filePath: String) -> Int64 {
        stableHash(columnText(filePath))
    }

    /// 专辑艺人推断与专辑身份所用的标题(`AlbumArtistInferencePolicy` 的去空白标题)。
    static func trimmedAlbumTitle(_ albumTitle: String?) -> String? {
        guard let title = albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        return title
    }

    static func titleHash(albumTitle: String?) -> Int64? {
        trimmedAlbumTitle(albumTitle).map(stableHash)
    }

    /// `LibraryCollationPolicy.Key` 的二进制形式:首字节是索引字母下标,后面是 NFC 规范化
    /// 的读音文本。按字节比较的先后与 `Key.<` 一致(Swift 的字符串比较就是 NFC UTF-8 的字典序)。
    static func keyData(_ key: LibraryCollationPolicy.Key) -> Data {
        var bytes: [UInt8] = [UInt8(truncatingIfNeeded: key.bucketIndex)]
        let text = key.text.utf8.allSatisfy({ $0 < 0x80 }) ? key.text : key.text.precomposedStringWithCanonicalMapping
        bytes.append(contentsOf: text.utf8)
        return Data(bytes)
    }

    /// 与 `SongListSnapshotBuilder.fileNameKeys` 不读同步索引时的规则一致。
    static func fileName(for song: Song, fromIndex: Bool) -> String {
        if fromIndex || song.sourceID == AppleMusicLibraryIdentity.sourceID || song.filePath.isEmpty {
            return song.title
        }
        let path = song.filePath
        if path.hasPrefix("nfs::") {
            let decoded = SongPathPresentationPolicy.displayPath(filePath: path, sourceID: song.sourceID)
            return decoded.map { ($0 as NSString).lastPathComponent } ?? song.title
        }
        if path.contains("://"), let url = URL(string: path), url.scheme != nil {
            return url.lastPathComponent.isEmpty ? song.title : url.lastPathComponent
        }
        return (path as NSString).lastPathComponent
    }

    static func flags(for song: Song, duration: Double) -> Int {
        var flags = 0
        if LibraryCatalogSongFlags.isPlayable(duration: duration, filePath: song.filePath) {
            flags |= LibraryCatalogSongFlags.playable
        }
        if song.hasMusicVideo { flags |= LibraryCatalogSongFlags.hasMusicVideo }
        if song.isStandaloneMusicVideo { flags |= LibraryCatalogSongFlags.standaloneMusicVideo }
        if song.isExternal == true { flags |= LibraryCatalogSongFlags.external }
        if song.isCueTrack { flags |= LibraryCatalogSongFlags.cueTrack }
        if song.userMetadataEditedAt != nil { flags |= LibraryCatalogSongFlags.userEdited }
        if song.lyricsText?.isEmpty == false { flags |= LibraryCatalogSongFlags.hasLyricsText }
        if song.coverArtFileName?.isEmpty == false { flags |= LibraryCatalogSongFlags.hasCover }
        if song.lyricsFileName?.isEmpty == false { flags |= LibraryCatalogSongFlags.hasLyricsFile }
        if song.serverCatalogAlbum != nil { flags |= LibraryCatalogSongFlags.serverCatalogAlbum }
        return flags
    }
}

public enum LibraryCatalogSongFlags {
    public static let playable = 1 << 0

    /// 「可播放」位的唯一判法:有时长或有路径。写入时(`flags(for:duration:)`)与按批增量维护按源歌数
    /// (`MusicLibrary` 的歌数账本)都用它,两边不会各写一份。`duration` 是写入时用的那个(带播放区间的歌取区间对应的时长)。
    public static func isPlayable(duration: Double, filePath: String) -> Bool {
        duration > 0 || !filePath.isEmpty
    }

    /// 一首歌写进目录时它的「可播放」位(与 `LibraryCatalogDerivedFields.make` 取时长的口径相同)。
    public static func isPlayable(_ song: Song) -> Bool {
        isPlayable(duration: song.appliedPlaybackRange?.songDuration ?? song.duration, filePath: song.filePath)
    }

    public static let hasMusicVideo = 1 << 1
    public static let standaloneMusicVideo = 1 << 2
    public static let external = 1 << 3
    public static let cueTrack = 1 << 4
    public static let userEdited = 1 << 5
    public static let hasLyricsText = 1 << 6
    public static let hasCover = 1 << 7
    public static let hasLyricsFile = 1 << 8
    public static let serverCatalogAlbum = 1 << 9
}

/// 歌曲的内容类别(派生列 `kind`)。
public enum LibraryCatalogContentKind: Int, Sendable, CaseIterable {
    case music = 0
    case spokenWord = 1
    case podcast = 2
    case ambient = 3
    /// 只因镜像歌单才在库里的条目:可播、可搜、在歌单里,但不进音乐列表与书架。
    case collectionOnly = 4
    /// 在标成「不放进资料库」的文件夹里:行照旧留着,哪儿都不列(见 `LibraryCatalog+Exclusion.swift`)。
    case excluded = 5
    /// 在标成「其他」的文件夹里:只在目录里列出来(`folderKinds`),不进音乐的各个列表,自动挑歌时也不拿。
    case folderOnly = 6

    /// 资料库里看得见的各类。「所有类别」一律写它,不写 `allCases`。
    public static let libraryKinds = Set(allCases).subtracting([.excluded])
    /// 按目录浏览音乐时列出来的几类。
    public static let folderKinds: Set<LibraryCatalogContentKind> = [.music, .folderOnly]

    /// 专辑页、艺人页列不列、算不算进首数:标成「不放进资料库」的、标成「其他」的不算。
    var isListedInCollections: Bool { self != .excluded && self != .folderOnly }
    static func isListedInCollections(_ rawValue: Int) -> Bool { Self(rawValue: rawValue)?.isListedInCollections ?? true }
}
