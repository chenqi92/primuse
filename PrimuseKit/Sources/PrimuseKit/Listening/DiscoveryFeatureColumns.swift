import Foundation

/// 建表时的各列(一份歌曲列表的特征,按列存)。建好后写成映射文件或一块内存就放掉。
///
/// 各列按写出去的样子存(R2):id、标题逐首追加成 UTF-8 字节块加偏移表,加入时间、时长存原始位,有没有年份与
/// 几个标志并进每首一个的标志字节。不留 `[String]` —— 从曲库目录流式建时每首的 id、标题都是新分配的字符串,
/// 50 万首攒到写文件那一刻要上百 MB。写出的字节与原来按 `[String]`、`[Int?]`、`[Bool]` 存时逐字节相同。
public struct DiscoveryFeatureColumns {
    var idOffsets: [UInt32] = [0]
    var idBytes: [UInt8] = []
    var titleOffsets: [UInt32] = [0]
    var titleBytes: [UInt8] = []
    /// `timeIntervalSinceReferenceDate` 的原始位。
    var dateAdded: [UInt64] = []
    /// 时长的原始位。
    var duration: [UInt64] = []
    /// 没有年份时 0(有没有年份记在标志字节里)。
    var year: [Int64] = []
    var albumID: [Int32] = []
    var albumTitle: [Int32] = []
    var artistID: [Int32] = []
    var artistName: [Int32] = []
    var genre: [Int32] = []
    var folder: [Int32] = []
    var source: [Int32] = []
    var artistIdentity: [Int64] = []
    var albumIdentity: [Int64] = []
    /// 每首一个字节:可播放、有封面、有年份,冷启动看的原样艺人名、专辑名、风格非空(`DiscoveryFeatureLayout` 的各位)。
    var flags: [UInt8] = []
    var textKeys: [String: Int32] = [:]
    var sourceKeys: [String: Int32] = [:]
    /// 逐首 `append` 时的折叠与键;`finish()` 之后不再用。
    var interner = DiscoveryFeatureInterner()

    public var count: Int { flags.count }

    /// 空的,逐首 `append`、最后 `finish()`(从曲库目录流式建时用,`DiscoveryFeatureColumns+Streaming`)。
    public init() {}

    public init?(songs: some Collection<Song>, isCancelled: () -> Bool = { false }) {
        reserveCapacity(songs.count)
        for (position, song) in songs.enumerated() {
            if position.isMultiple(of: 512), isCancelled() { return nil }
            append(song)
        }
        finish()
    }

    // MARK: Serialization

    private func sortedKeys(_ keys: [String: Int32]) -> [(text: String, key: Int32)] {
        keys.map { ($0.key, $0.value) }.sorted { $0.text < $1.text }
    }

    private func header(texts: [(text: String, key: Int32)], sources: [(text: String, key: Int32)]) throws -> DiscoveryFeatureHeader {
        func checked(_ length: Int) throws -> Int {
            guard length <= Int(UInt32.max) else { throw CocoaError(.fileWriteOutOfSpace) }
            return length
        }
        func blobLength<S: Sequence>(_ strings: S) throws -> Int where S.Element == String {
            var length = 0
            for string in strings { length += string.utf8.count }
            return try checked(length)
        }
        return DiscoveryFeatureHeader(
            token: UUID(), revision: 0, count: count, textCount: texts.count, sourceCount: sources.count,
            idsBlob: try checked(idBytes.count), titlesBlob: try checked(titleBytes.count),
            textBlob: try blobLength(texts.lazy.map(\.text)), sourceBlob: try blobLength(sources.lazy.map(\.text))
        )
    }

    /// 写成一块进程里的内存(小范围用,或写不了文件时)。
    public func makeTable() throws -> DiscoveryFeatureTable {
        let texts = sortedKeys(textKeys)
        let sources = sortedKeys(sourceKeys)
        var header = try header(texts: texts, sources: sources)
        header.token = DiscoveryFeatureTable.processToken
        guard let layout = DiscoveryFeatureLayout(validating: header, length: nil) else { throw CocoaError(.fileWriteUnknown) }
        let storage = DiscoveryFeatureStorage(allocating: layout.length, header: header)
        var sink = DiscoveryByteSink(memory: storage.mutableBase, capacity: layout.length)
        try serialize(into: &sink, header: header, layout: layout, texts: texts, sources: sources)
        try sink.finish()
        return DiscoveryFeatureTable(storage: storage, layout: layout, revision: 0)
    }

    /// 写进 `url`。`persistedMarker` 不为 0 时是落盘复用的表:文件头另记格式标记、长度与文件头之后各字节的校验和
    /// (写完再回头补进文件头)。
    func write(to url: URL, revision: UInt64, token: UUID, persistedMarker: UInt64 = 0) throws {
        let texts = sortedKeys(textKeys)
        let sources = sortedKeys(sourceKeys)
        var header = try header(texts: texts, sources: sources)
        header.token = token
        header.revision = revision
        guard let layout = DiscoveryFeatureLayout(validating: header, length: nil) else { throw CocoaError(.fileWriteUnknown) }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var sink = DiscoveryByteSink(file: handle)
        try serialize(into: &sink, header: header, layout: layout, texts: texts, sources: sources,
                      checksum: persistedMarker != 0)
        try sink.finish()
        if persistedMarker != 0, let checksum = sink.checksumValue {
            header.persistedMarker = persistedMarker
            header.checksum = checksum
            header.fileLength = UInt64(layout.length)
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: header.encoded)
        }
        try handle.synchronize()
    }

    private func serialize(
        into sink: inout DiscoveryByteSink,
        header: DiscoveryFeatureHeader,
        layout: DiscoveryFeatureLayout,
        texts: [(text: String, key: Int32)],
        sources: [(text: String, key: Int32)],
        checksum: Bool = false
    ) throws {
        try sink.append(header.encoded)
        if checksum { sink.startChecksum() }
        func section(_ index: Int) throws { try sink.pad(to: layout.offsets[index]) }
        try section(0)
        try sink.append(contentsOf: dateAdded)
        try section(1)
        try sink.append(contentsOf: duration)
        try section(2)
        try sink.append(contentsOf: year)
        try section(3)
        try sink.append(contentsOf: artistIdentity)
        try section(4)
        try sink.append(contentsOf: albumIdentity)
        for (offset, column) in [albumID, albumTitle, artistID, artistName, genre, folder, source].enumerated() {
            try section(DiscoveryFeatureLayout.firstInt32 + offset)
            try sink.append(contentsOf: column)
        }
        try section(DiscoveryFeatureLayout.flagsSection)
        try sink.append(contentsOf: flags)
        try section(DiscoveryFeatureLayout.idsSection)
        try sink.append(contentsOf: idOffsets)
        try section(DiscoveryFeatureLayout.idsSection + 1)
        try sink.append(contentsOf: idBytes)
        try section(DiscoveryFeatureLayout.titlesSection)
        try sink.append(contentsOf: titleOffsets)
        try section(DiscoveryFeatureLayout.titlesSection + 1)
        try sink.append(contentsOf: titleBytes)
        func strings<S: Sequence>(_ values: S, section first: Int) throws where S.Element == String {
            try section(first)
            var offset: UInt32 = 0
            try sink.append(offset)
            for value in values {
                offset += UInt32(value.utf8.count)
                try sink.append(offset)
            }
            try section(first + 1)
            for value in values { try sink.append(string: value) }
        }
        try strings(texts.lazy.map(\.text), section: DiscoveryFeatureLayout.textSection)
        try section(DiscoveryFeatureLayout.textSection + 2)
        for entry in texts { try sink.append(entry.key) }
        try strings(sources.lazy.map(\.text), section: DiscoveryFeatureLayout.sourceSection)
        try section(DiscoveryFeatureLayout.sourceSection + 2)
        for entry in sources { try sink.append(entry.key) }
        try sink.pad(to: layout.length)
    }
}

/// 特征表从一首歌读的那几项:`DiscoveryFeatureColumns.append` 与 `DiscoveryFeatureInterner.row` 只看这些。装着
/// 歌曲模型时从 `Song` 取;从曲库目录流式建时从只读这几列的投影取(`LibraryCatalogVersionRead.forEachDiscoveryFields`),
/// 不解整首歌。同一首歌两边给的值相同(`LibraryCatalogDiscoveryTests` 逐首比对整首解码)。
struct DiscoveryFeatureFields {
    var id: String
    var title: String
    var dateAdded: Date
    var duration: TimeInterval
    var filePath: String
    var sourceID: String
    var isPlayable: Bool
    var coverArtFileName: String?
    var albumID: String?
    var albumTitle: String?
    var artistID: String?
    var artistName: String?
    var genre: String?
    var year: Int?

    init(_ song: Song) {
        id = song.id
        title = song.title
        dateAdded = song.dateAdded
        duration = song.duration
        filePath = song.filePath
        sourceID = song.sourceID
        isPlayable = song.isPlayable
        coverArtFileName = song.coverArtFileName
        albumID = song.albumID
        albumTitle = song.albumTitle
        artistID = song.artistID
        artistName = song.artistName
        genre = song.genre
        year = song.year
    }

    /// 投影来的一行。`isPlayable` 与 `Song.isPlayable` 同一个式子。
    init(
        id: String, title: String, dateAdded: Date, duration: TimeInterval, filePath: String, sourceID: String,
        coverArtFileName: String?, albumID: String?, albumTitle: String?, artistID: String?, artistName: String?,
        genre: String?, year: Int?
    ) {
        self.id = id
        self.title = title
        self.dateAdded = dateAdded
        self.duration = duration
        self.filePath = filePath
        self.sourceID = sourceID
        isPlayable = duration > 0 || !filePath.isEmpty
        self.coverArtFileName = coverArtFileName
        self.albumID = albumID
        self.albumTitle = albumTitle
        self.artistID = artistID
        self.artistName = artistName
        self.genre = genre
        self.year = year
    }

    /// 两首歌在特征表里写出的样子一定相同:建表读的每一项逐字节相同(字符串比 UTF-8 字节 —— 表里存的是原样
    /// 字节,Swift 的 `==` 把规范等价的两种写法当成一样;浮点数比原始位)。只差封面文件名时比的是有没有封面。
    func hasSameTableInputs(as other: DiscoveryFeatureFields) -> Bool {
        func same(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }
        func same(_ lhs: String?, _ rhs: String?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): true
            case let (left?, right?): same(left, right)
            default: false
            }
        }
        return same(id, other.id) && same(title, other.title)
            && dateAdded.timeIntervalSinceReferenceDate.bitPattern == other.dateAdded.timeIntervalSinceReferenceDate.bitPattern
            && duration.bitPattern == other.duration.bitPattern && same(filePath, other.filePath)
            && same(sourceID, other.sourceID) && isPlayable == other.isPlayable
            && (coverArtFileName?.isEmpty == false) == (other.coverArtFileName?.isEmpty == false)
            && same(albumID, other.albumID) && same(albumTitle, other.albumTitle) && same(artistID, other.artistID)
            && same(artistName, other.artistName) && same(genre, other.genre) && year == other.year
    }
}

/// 落盘复用的表的校验和:文件头之后的字节按 8 字节小端字逐个混进来(长度是 8 的倍数,布局按 8 字节对齐)。
/// 不是加密用的,只认截断、写坏、混进别的文件。
struct DiscoveryFileChecksum {
    private(set) var value: UInt64 = 0x243F_6A88_85A3_08D3
    private var pending: UInt64 = 0
    private var pendingCount = 0

    @inline(__always)
    private mutating func mix(_ word: UInt64) {
        value = (value ^ word) &* 0x9E37_79B9_7F4A_7C15
        value ^= value >> 29
    }

    mutating func add(_ bytes: UnsafeRawBufferPointer) {
        var index = 0
        while pendingCount > 0, index < bytes.count {
            pending |= UInt64(bytes[index]) << (UInt64(pendingCount) * 8)
            pendingCount += 1
            index += 1
            if pendingCount == 8 {
                mix(pending)
                pending = 0
                pendingCount = 0
            }
        }
        guard let base = bytes.baseAddress else { return }
        while index + 8 <= bytes.count {
            mix(UInt64(littleEndian: base.loadUnaligned(fromByteOffset: index, as: UInt64.self)))
            index += 8
        }
        while index < bytes.count {
            pending |= UInt64(bytes[index]) << (UInt64(pendingCount) * 8)
            pendingCount += 1
            index += 1
        }
    }

    /// 一段已映射的字节(长度是 8 的倍数)的校验和。
    static func of(_ bytes: UnsafeRawBufferPointer) -> UInt64? {
        guard bytes.count.isMultiple(of: 8) else { return nil }
        var checksum = DiscoveryFileChecksum()
        checksum.add(bytes)
        return checksum.value
    }
}
