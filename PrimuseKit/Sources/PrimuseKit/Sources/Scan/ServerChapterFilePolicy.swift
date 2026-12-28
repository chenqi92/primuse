import Foundation

/// 服务器上的一章还是不是原来那个音频文件。只管 Audiobookshelf 和 Ting Reader 的章节与单集。
///
/// 这两种服务器说「变了」，说的是整本书：改书名、换封面、查一次播客更新，都会推进 Audiobookshelf 的修改时间，给资料库
/// 改个名，库里每一行的版本都换；Ting Reader 挪一下目录、补上原来不知道的时长，这一章的版本也换。照一般规矩（大小、
/// 修改时间、版本有一样不同）这些都算文件换过，下载好的章节会跟着删掉。所以这里只认说得上文件本身的那一样：
/// Audiobookshelf 每个文件都给大小；Ting Reader 不给大小，看时长。
public enum ServerChapterFilePolicy {
    private enum Server: Equatable {
        case audiobookshelf(isBookEntry: Bool)
        case tingReader(isBookEntry: Bool)

        var isBookEntry: Bool {
            switch self {
            case .audiobookshelf(let isBookEntry), .tingReader(let isBookEntry):
                return isBookEntry
            }
        }

        /// 这两种服务器的每一行（单章以及按书入库的目录代表行），版本从第一版起就以服务器的名字开头。不看路径：网盘、共享文件夹里也可能正好有个
        /// `tingreader/books`，那里的文件换没换要照一般规矩认，读好的标签也不能被文件名盖回去。
        init?(revision: String?) {
            guard let revision else { return nil }
            if revision.hasPrefix("audiobookshelf-book:") {
                self = .audiobookshelf(isBookEntry: true)
            } else if revision.hasPrefix("audiobookshelf:") {
                self = .audiobookshelf(isBookEntry: false)
            } else if revision.hasPrefix("tingreader-book:") {
                self = .tingReader(isBookEntry: true)
            } else if revision.hasPrefix("tingreader:") {
                self = .tingReader(isBookEntry: false)
            } else {
                return nil
            }
        }
    }

    /// 服务器报的时长是整秒，同一份音频重新探测也可能差上一秒。
    private static let lengthTolerance: TimeInterval = 2

    public static func applies(to song: Song) -> Bool {
        Server(revision: song.revision) != nil
    }

    /// nil：不是这两种服务器的条目，照一般规矩判。书籍目录代表行不对应单个离线音频缓存文件，永远不算换文件。
    public static func isReplaced(existing: Song, incoming: Song) -> Bool? {
        guard let server = Server(revision: incoming.revision) else { return nil }
        if server.isBookEntry { return false }
        switch server {
        case .audiobookshelf:
            // 重新存成新文件的，服务器换了文件号，本来就是另一行；这里只剩原地改写的和换了音频的单集。
            if let changed = sizeChanged(from: existing.fileSize, to: incoming.fileSize) { return changed }
        case .tingReader:
            if lengthChanged(existing: existing, incoming: incoming) { return true }
        }
        return namesAnotherFormat(existing.filePath, incoming.filePath)
    }

    /// 删除时没有留下整行，只记了大小和版本。
    static func isReplaced(recorded: LibrarySongTombstoneDetail, fileSize: Int64?, revision: String?) -> Bool? {
        guard let server = Server(revision: revision) else { return nil }
        if server.isBookEntry { return false }
        switch server {
        case .audiobookshelf:
            return sizeChanged(from: recorded.fileSize, to: fileSize) ?? false
        case .tingReader:
            guard let before = reportedLength(recorded.revision), let now = reportedLength(revision) else { return false }
            return abs(now - before) > lengthTolerance
        }
    }

    /// 音频没换的一章（或书籍目录代表行）照服务器现在的目录写，在 `ServerSongCatalogMergePolicy` 合并完之后调。
    ///
    /// 那边的规矩是服务器给了的跟着换，空着的留本机的：选中几章「补全缺失信息」补上的歌手、流派、年份，服务器没有，
    /// 就靠它留着。章节在这之外还要跟的：
    /// - 曲号、碟号空着也跟。留一个旧碟号，一本书里新旧编号混在一起，先后就乱了。
    /// - 章节名给什么用什么。那边遇到怕是读坏的字（带引号、省略号的中文名也算）要等读过文件再定，章节没有这一步。
    /// - 服务器撤掉了封面，行里不再指着它。
    /// - 作者、演播者在服务器上清空了，看得出这本书真的改过才跟着清。
    /// - 书籍目录代表行不挂单集离线文件缓存，同步采用最新目录签名与总时长，使后续增量比对一次收敛。
    ///
    /// 歌词、响度，还有单章离线副本认的大小、版本、日期都不在这里动，用户改过的字段也不动。
    static func followServer(_ row: inout Song, existing: Song, incoming: Song) {
        guard let server = Server(revision: incoming.revision) else { return }
        if incoming.coverArtFileName == nil, isServersOwnCover(row.coverArtFileName) { row.coverArtFileName = nil }
        if row.fileFormat != incoming.fileFormat, namedFormat(incoming.filePath) != nil,
           !AudioFormat.describeSameBytes(row.fileFormat, incoming.fileFormat) {
            row.fileFormat = incoming.fileFormat
        }
        if server.isBookEntry {
            if incoming.duration > 0, row.duration != incoming.duration {
                row.duration = incoming.duration
            }
            if let incomingRevision = incoming.revision {
                row.revision = incomingRevision
            }
            if let incomingModified = incoming.lastModified {
                row.lastModified = incomingModified
            }
        } else if server == .tingReader(isBookEntry: false), reportedLength(existing.revision) == nil,
                  let length = serverLength(of: incoming), row.duration != length {
            // 服务器头一次报出时长：记下它报的整秒数，以后报的不一样才看得出音频换了。
            row.duration = length
        }
        guard existing.userMetadataEditedAt == nil else {
            row = SongUserMetadataPolicy.preservingUserEdits(from: existing, in: row)
            return
        }
        if row.title != incoming.title, !MediaMetadataTextRepair.isSuspicious(incoming.title) { row.title = incoming.title }
        if row.trackNumber != incoming.trackNumber { row.trackNumber = incoming.trackNumber }
        if row.discNumber != incoming.discNumber { row.discNumber = incoming.discNumber }
        guard bookWasEdited(row, since: existing) else { return }
        if incoming.artistName == nil {
            row.artistName = nil
            row.sourceArtistNames = nil
        }
        if incoming.albumArtistName == nil {
            row.albumArtistName = nil
            row.sourceAlbumArtistNames = nil
        }
    }

    /// 服务器这次没给封面，行里原来的还留不留。这两种服务器的章节与书籍代表行，原来指着服务器那张的是它撤掉了，不留；本机刮到、
    /// 选过的留着。别的来源一律留着。
    public static func coverToKeep(from existing: Song, listed incoming: Song) -> String? {
        applies(to: incoming) && isServersOwnCover(existing.coverArtFileName) ? nil : existing.coverArtFileName
    }

    private static func isServersOwnCover(_ reference: String?) -> Bool {
        reference.map(SourceArtworkPolicy.isOpaqueCoverReference) ?? false
    }

    /// 上次更新这一行之后，这本书在服务器上是不是真的改过；`row` 是这一次合并好的样子。
    ///
    /// 版本说明不了：手机上的行一直留着最早的版本，书改过一次以后就再也对不上。认得出的只有两样：书名这次跟着换了；
    /// Audiobookshelf 的封面引用里带着修改时间，这次换了一个。播客每查一次更新时间都会往前走，不算。看不出来就当没
    /// 改过：多留一个旧作者没什么，用户补上的不能每刷新一次就抹掉。
    private static func bookWasEdited(_ row: Song, since existing: Song) -> Bool {
        if row.albumTitle != existing.albumTitle { return true }
        guard let seen = existing.coverArtFileName, row.coverArtFileName != seen,
              AudiobookshelfAPIProtocol.coverItemID(fromReference: seen) != nil else { return false }
        if case .file? = AudiobookshelfAPIProtocol.trackReference(from: row.filePath)?.kind {
            return true
        }
        return AudiobookshelfAPIProtocol.catalogEntryReference(from: row.filePath)?.kind == .book
    }

    /// 有一边不知道就没得比。
    private static func sizeChanged(from before: Int64?, to now: Int64?) -> Bool? {
        guard let before, before > 0, let now, now > 0 else { return nil }
        return before != now
    }

    private static func lengthChanged(existing: Song, incoming: Song) -> Bool {
        guard let now = serverLength(of: incoming) else { return false }
        // 拿服务器报的和服务器报的比：库里的时长在播放时会按解码出来的改准，和服务器的可以差很多。
        if let before = reportedLength(existing.revision) { return abs(now - before) > lengthTolerance }
        // 写下这一行时服务器还不知道时长。整秒的是它后来补上的；带小数的是本机播放时量的，服务器头一次报时长不算换了文件。
        guard existing.duration > 0, existing.duration == existing.duration.rounded() else { return false }
        return abs(now - existing.duration) > lengthTolerance
    }

    private static func serverLength(of incoming: Song) -> TimeInterval? {
        reportedLength(incoming.revision) ?? (incoming.duration > 0 ? incoming.duration : nil)
    }

    /// Ting Reader 的版本最后一段是服务器报的整秒数，0 是它也还不知道。
    private static func reportedLength(_ revision: String?) -> TimeInterval? {
        guard let revision, revision.hasPrefix("tingreader:"), let colon = revision.lastIndex(of: ":"),
              let seconds = Int(revision[revision.index(after: colon)...]), seconds > 0 else { return nil }
        return TimeInterval(seconds)
    }

    /// 同一章的地址从一种音频格式换成了另一种（播客换了音频文件）。认不出的后缀说明不了什么。
    private static func namesAnotherFormat(_ before: String, _ now: String) -> Bool {
        guard before != now, let old = namedFormat(before), let new = namedFormat(now) else { return false }
        return !AudioFormat.describeSameBytes(old, new)
    }

    private static func namedFormat(_ path: String) -> AudioFormat? {
        AudioFormat.from(fileExtension: (path as NSString).pathExtension)
    }
}
