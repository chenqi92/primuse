import Foundation

/// 一次单曲刮削改了什么、改之前是什么样，给「撤销刮削」用。图和歌词原文另存成文件，这里只记文件名。
public struct ScrapeUndoRecord: Codable, Sendable, Equatable {
    public typealias Fields = ScrapedMetadataMergePolicy.Fields

    /// 刮削写进音乐源的一个独立文件（歌旁边的封面文件、歌词文件或服务器上的歌词），改之前怎么样。
    public enum SourceCopy: Codable, Sendable, Equatable {
        /// 没写进音乐源。
        case untouched
        /// 原来没有，是这次新建的。`written`：写进去那份的内容哈希，空串表示不按哈希核对。
        case created(written: String)
        /// 原来就有。`previous` 是原来那份存成的文件名（名字就是内容哈希）。
        case replaced(previous: String, written: String)
        /// 写了，但没看清原来有没有。撤销时不去碰它。
        case unknown

        public var isUntouched: Bool { self == .untouched }
    }

    public struct Cover: Codable, Sendable, Equatable {
        public var referenceBefore: String?
        public var referenceAfter: String?
        /// 原来那张图存成的文件名；nil 表示原来没有封面，或者本机没有那张图。
        public var imageBefore: String?
        /// 原来那张图只存在 Primuse 里，还没写进音乐源。
        public var onlyInAppBefore: Bool
        public var file: SourceCopy
        /// 这张封面传给了媒体服务器。
        public var wroteServer: Bool

        public init(referenceBefore: String?, referenceAfter: String?, imageBefore: String? = nil,
                    onlyInAppBefore: Bool = false, file: SourceCopy = .untouched, wroteServer: Bool = false) {
            self.referenceBefore = referenceBefore
            self.referenceAfter = referenceAfter
            self.imageBefore = imageBefore
            self.onlyInAppBefore = onlyInAppBefore
            self.file = file
            self.wroteServer = wroteServer
        }
    }

    public struct Lyrics: Codable, Sendable, Equatable {
        public var referenceBefore: String?
        /// 原来那份歌词存成的文件名，没有歌词为 nil。
        public var documentBefore: String?
        public var fingerprintBefore: String?
        public var fingerprintAfter: String?
        public var choiceBefore: LyricsUserChoice?
        /// 刮削之前用户清空过歌词。
        public var clearedBefore: Bool
        public var source: SourceCopy
        /// 这份歌词也写进了音频文件。
        public var embedded: Bool

        public init(referenceBefore: String? = nil, documentBefore: String? = nil, fingerprintBefore: String? = nil,
                    fingerprintAfter: String?, choiceBefore: LyricsUserChoice? = nil, clearedBefore: Bool = false,
                    source: SourceCopy = .untouched, embedded: Bool = false) {
            self.referenceBefore = referenceBefore
            self.documentBefore = documentBefore
            self.fingerprintBefore = fingerprintBefore
            self.fingerprintAfter = fingerprintAfter
            self.choiceBefore = choiceBefore
            self.clearedBefore = clearedBefore
            self.source = source
            self.embedded = embedded
        }
    }

    /// 刮削改写过音频文件里的标签或内嵌封面：文件里原来的值。资料库那一行可能是从文件名猜的，不能拿来写回文件。
    public struct AudioFile: Codable, Sendable, Equatable {
        public var tagsBefore: Fields
        /// 往文件里写过的字段。
        public var fields: Set<ScrapeField>
        public var wroteCover: Bool
        /// 文件里原来那张封面存成的文件名，原来没有内嵌封面为 nil。
        public var coverBefore: String?

        public init(tagsBefore: Fields, fields: Set<ScrapeField>, wroteCover: Bool, coverBefore: String? = nil) {
            self.tagsBefore = tagsBefore
            self.fields = fields
            self.wroteCover = wroteCover
            self.coverBefore = coverBefore
        }
    }

    public var songID: String
    public var sourceID: String
    public var savedAt: Date
    /// 这次真的改了的标签；没改的不在里面，撤销时不碰。
    public var tags: Set<ScrapeField>
    public var before: Fields
    public var after: Fields
    /// 刮削写进音乐源的值。没写成的部分留着再试时，`after` 跟着资料库走，这一份不变。
    public var written: Fields
    public var sourceAlbumArtistNamesBefore: [String]?
    public var editedAtBefore: Date?
    public var editedAtAfter: Date?
    /// 保存之前这一行指着的封面，不管这次换没换。
    public var coverReferenceAtSave: String?
    public var cover: Cover?
    public var lyrics: Lyrics?
    public var audioFile: AudioFile?
    /// 标签传给了媒体服务器。
    public var wroteServerTags: Bool

    public init(songID: String, sourceID: String, savedAt: Date, before: Fields, after: Fields,
                sourceAlbumArtistNamesBefore: [String]? = nil, editedAtBefore: Date? = nil, editedAtAfter: Date? = nil,
                coverReferenceAtSave: String? = nil, cover: Cover? = nil, lyrics: Lyrics? = nil,
                audioFile: AudioFile? = nil, wroteServerTags: Bool = false) {
        self.songID = songID
        self.sourceID = sourceID
        self.savedAt = savedAt
        tags = ScrapeField.tags.filter { $0.changed(from: before, to: after) }
        self.before = before
        self.after = after
        written = after
        self.sourceAlbumArtistNamesBefore = sourceAlbumArtistNamesBefore
        self.editedAtBefore = editedAtBefore
        self.editedAtAfter = editedAtAfter
        self.coverReferenceAtSave = coverReferenceAtSave
        self.cover = cover
        self.lyrics = lyrics
        self.audioFile = audioFile
        self.wroteServerTags = wroteServerTags
    }

    public var isEmpty: Bool { tags.isEmpty && cover == nil && lyrics == nil }

    /// 除了歌词，还往音乐源里写过东西。
    public var wroteSource: Bool {
        audioFile != nil || wroteServerTags || cover.map { !$0.file.isUntouched || $0.wroteServer } == true
    }

    /// 这条记录用着的文件，清理时不能删。
    public var storedFiles: Set<String> {
        var names: Set<String> = []
        for case let name? in [cover?.imageBefore, lyrics?.documentBefore, audioFile?.coverBefore] { names.insert(name) }
        for case let .replaced(previous, _)? in [cover?.file, lyrics?.source] { names.insert(previous) }
        return names
    }
}

/// 按记录和这首歌现在的样子算出来：撤销要改哪些。
public struct ScrapeUndoPlan: Sendable, Equatable {
    public enum EditMarker: Sendable, Equatable {
        /// 刮削之后没人改过：标记跟着回到刮削之前。
        case restore(Date?)
        /// 刮削之前或之后有别的手动改动：标记留着，撤销算一次新的改动。
        case edited
    }

    public var fields: ScrapeUndoRecord.Fields
    public var restoredTags: Set<ScrapeField>
    /// 刮削改过、之后又被改成别的值的字段：保持现在的样子。
    public var keptTags: Set<ScrapeField>
    public var restoresCover: Bool
    public var marker: EditMarker
}

public enum ScrapeUndoPolicy {
    public typealias Fields = ScrapeUndoRecord.Fields

    /// 只还原现在还是刮削写进去那个值的部分，刮削之后又改过的一概不动。
    public static func plan(_ record: ScrapeUndoRecord, fields current: Fields, coverReference: String?, editedAt: Date?) -> ScrapeUndoPlan {
        var fields = current
        var restored: Set<ScrapeField> = []
        for field in record.tags where !field.changed(from: record.after, to: current) {
            copy(field, from: record.before, to: &fields)
            restored.insert(field)
        }
        return ScrapeUndoPlan(
            fields: fields,
            restoredTags: restored,
            keptTags: record.tags.subtracting(restored),
            restoresCover: record.cover.map { $0.referenceAfter == coverReference } ?? false,
            marker: sameMoment(editedAt, record.editedAtAfter) ? .restore(record.editedAtBefore) : .edited
        )
    }

    /// 连着刮了几次：撤销回到第一次之前。中间用户自己改过的部分从那次改动之后算起。
    public static func merged(_ older: ScrapeUndoRecord?, _ newer: ScrapeUndoRecord) -> ScrapeUndoRecord {
        guard let older, older.songID == newer.songID, older.sourceID == newer.sourceID else { return newer }
        var result = newer
        // 上一次刮削写的值到这一次开刮时还在，才接得上。
        let continued = older.tags.filter { !$0.changed(from: older.after, to: newer.before) }
        for field in continued {
            copy(field, from: older.before, to: &result.before)
            if field == .albumArtist { result.sourceAlbumArtistNamesBefore = older.sourceAlbumArtistNamesBefore }
        }
        result.tags = continued.union(newer.tags).filter { $0.changed(from: result.before, to: result.after) }
        if sameMoment(older.editedAtAfter, newer.editedAtBefore) { result.editedAtBefore = older.editedAtBefore }

        let coverContinues = older.cover.map { $0.referenceAfter == newer.coverReferenceAtSave } ?? false
        if coverContinues, let first = older.cover {
            if var cover = newer.cover {
                cover.referenceBefore = first.referenceBefore
                cover.imageBefore = first.imageBefore
                cover.onlyInAppBefore = first.onlyInAppBefore
                cover.file = merged(first.file, cover.file)
                cover.wroteServer = first.wroteServer || cover.wroteServer
                result.cover = cover
            } else {
                result.cover = first
            }
        }
        if let first = older.lyrics {
            if var lyrics = newer.lyrics {
                if first.fingerprintAfter == lyrics.fingerprintBefore {
                    lyrics.referenceBefore = first.referenceBefore
                    lyrics.documentBefore = first.documentBefore
                    lyrics.fingerprintBefore = first.fingerprintBefore
                    lyrics.choiceBefore = first.choiceBefore
                    lyrics.clearedBefore = first.clearedBefore
                    lyrics.source = merged(first.source, lyrics.source)
                    lyrics.embedded = first.embedded || lyrics.embedded
                    result.lyrics = lyrics
                }
            } else {
                result.lyrics = first
            }
        }
        if let first = older.audioFile {
            var file = newer.audioFile ?? AudioFile(tagsBefore: first.tagsBefore, fields: [], wroteCover: false)
            for field in first.fields where continued.contains(field) {
                copy(field, from: first.tagsBefore, to: &file.tagsBefore)
                file.fields.insert(field)
            }
            if first.wroteCover, coverContinues {
                file.wroteCover = true
                file.coverBefore = first.coverBefore
            }
            result.audioFile = file.fields.isEmpty && !file.wroteCover ? nil : file
        }
        result.wroteServerTags = newer.wroteServerTags || (older.wroteServerTags && !continued.isEmpty)
        return result
    }

    /// 音乐源里哪些没改回来，要留着再试。
    public struct Unfinished: Sendable, Equatable {
        public var coverFile = false
        public var audioFile = false
        public var server = false
        public var lyrics = false

        public init(coverFile: Bool = false, audioFile: Bool = false, server: Bool = false, lyrics: Bool = false) {
            self.coverFile = coverFile
            self.audioFile = audioFile
            self.server = server
            self.lyrics = lyrics
        }

        public var isEmpty: Bool { !coverFile && !audioFile && !server && !lyrics }
    }

    /// 本机已经改回来、音乐源没写成：留一条只管没写成那部分的记录，再点一次接着写。都好了返回 nil。
    public static func remaining(_ record: ScrapeUndoRecord, plan: ScrapeUndoPlan, unfinished: Unfinished,
                                 coverReference: String?, editedAt: Date?) -> ScrapeUndoRecord? {
        guard !unfinished.isEmpty else { return nil }
        var result = record
        // 现在这一行就是撤销之后的样子，再撤一次时资料库不再变，只认出「还没写回源」。
        let sourceTags = unfinished.audioFile || unfinished.server ? plan.restoredTags : []
        result.tags = sourceTags
        for field in sourceTags { copy(field, from: record.before, to: &result.after) }
        result.editedAtAfter = editedAt
        result.editedAtBefore = editedAt
        if plan.restoresCover, unfinished.coverFile || unfinished.audioFile || unfinished.server, var cover = record.cover {
            cover.referenceAfter = coverReference
            cover.referenceBefore = coverReference
            if !unfinished.coverFile { cover.file = .untouched }
            if !unfinished.server { cover.wroteServer = false }
            result.cover = cover
        } else {
            result.cover = nil
        }
        if !unfinished.lyrics { result.lyrics = nil }
        if !unfinished.audioFile { result.audioFile = nil }
        if !unfinished.server { result.wroteServerTags = false }
        return result
    }

    /// 曲库存时间只到毫秒，读回来的和当时的差不到百分之一秒就是同一个。
    static func sameMoment(_ lhs: Date?, _ rhs: Date?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?): abs(lhs.timeIntervalSinceReferenceDate - rhs.timeIntervalSinceReferenceDate) < 0.01
        default: false
        }
    }

    public static func copy(_ field: ScrapeField, from source: Fields, to target: inout Fields) {
        switch field {
        case .title: target.title = source.title
        case .artist:
            target.artist = source.artist
            target.sourceArtistNames = source.sourceArtistNames
        case .album: target.albumTitle = source.albumTitle
        case .albumArtist: target.albumArtist = source.albumArtist
        case .year:
            target.year = source.year
            target.releaseDateTag = source.releaseDateTag
        case .track: target.trackNumber = source.trackNumber
        case .disc: target.discNumber = source.discNumber
        case .genre: target.genre = source.genre
        case .cover, .lyrics: break
        }
    }

    private typealias AudioFile = ScrapeUndoRecord.AudioFile

    private static func merged(_ first: ScrapeUndoRecord.SourceCopy, _ second: ScrapeUndoRecord.SourceCopy) -> ScrapeUndoRecord.SourceCopy {
        switch (first, second) {
        case (.untouched, _): return second
        case (_, .untouched): return first
        case let (.created(ours), .replaced(previous, written)):
            return ours.isEmpty || previous == ours ? .created(written: written) : second
        case let (.replaced(original, ours), .replaced(previous, written)):
            return ours.isEmpty || previous == ours ? .replaced(previous: original, written: written) : second
        case (_, .created): return second
        case (.unknown, .replaced), (_, .unknown): return .unknown
        }
    }
}
