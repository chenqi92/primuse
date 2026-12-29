import Foundation
import PrimuseKit

/// 正在放的有声内容叫什么,只在换条目、换章节或名字真的变了时才重新算一次。
/// 见 `AudioPlayerService.spokenWordNames`。
struct SpokenWordNamesCache {
    /// 名字由这些决定,一样就沿用上次的结果。
    struct PlayingKey: Equatable {
        var groupingKey: String?
        var songID: String
        var title: String
        var show: String?
        var artist: String?
        var duration: TimeInterval
        var markCount: Int
        var markIndex: Int?
        var mark: MediaChapter?
        var serverFingerprint: Int?
        var marksComeFromServer: Bool
        var savedChaptersRevision: Int
        var knowsBookMetadata: Bool
    }

    /// 同一本书里别的章节的名字跟着这些变化重来。
    struct BookKey: Equatable {
        var groupingKey: String?
        var serverFingerprint: Int?
        var knowsBookMetadata: Bool
    }

    var playing: (key: PlayingKey, names: SpokenWordPlayingNames)?
    var namer: (key: BookKey, value: SpokenWordChapterNamer)?
    /// 条目 id → 它在书里是第几个(从 0 数)。
    var places: (groupingKey: String?, value: [String: Int])?
    /// 上一次发给锁屏的名字。
    var published: SpokenWordPlayingNames?
    /// 上一次看名字时归类、章节顺序和曲库里这本书的修订:存一次进度不改它。
    var bookRevision: String?
}

/// 播放页、迷你条、锁屏、CarPlay、手表、小组件、菜单栏都从这里拿正在放的有声书、播客的名字,
/// 名字怎么定在 `SpokenWordNaming`。
extension AudioPlayerService {
    // MARK: - What is playing

    /// 正在放的书或播客单集该怎么写;音乐、环境音和电台为 nil,照歌曲写。
    var spokenWordNames: SpokenWordPlayingNames? {
        // 音乐的播放页也问它:先看这个现成的标记,不为一首歌去分类。
        guard currentItemIsSpokenWord, !isLiveRadio, let song = currentSong else { return nil }
        switch listeningSpace(of: song) {
        case .spokenWord: return audiobookNames(of: song)
        case .podcast: return episodeNames(of: song)
        case .music, .radio, .ambient: return nil
        }
    }

    /// 把章节写在前面的地方(歌词小组件、菜单栏、桌面歌词岛、外接屏)用的两行:有声书是正在听的章节和书名,
    /// 播客是这一集和节目名,音乐是歌名和歌手。
    var nowPlayingItemText: (title: String, subtitle: String?) {
        if let names = spokenWordNames { return (names.itemTitle, names.itemSubtitle) }
        return (currentSong?.title ?? "", displayedArtistName(for: currentSong))
    }

    /// 再写得下一行时写的,见 `SpokenWordPlayingNames.detailLine`。音乐为 nil,那一行照旧写专辑。
    var spokenWordDetailLine: String? { spokenWordNames?.detailLine }

    /// 正在放的文件:标题、时长和章节标记。
    var spokenWordPlayingFile: SpokenWordPlayingFile? {
        guard !isLiveRadio, let song = currentSong else { return nil }
        return SpokenWordPlayingFile(
            itemID: song.id, title: song.title, duration: song.duration > 0 ? song.duration : duration,
            marks: spokenWordChapters
        )
    }

    private func audiobookNames(of song: Song) -> SpokenWordPlayingNames {
        guard let file = spokenWordPlayingFile else {
            return SpokenWordPlayingNames(title: song.title, part: nil, author: displayedArtistName(for: song))
        }
        let grouped = currentSpokenWordBook
        let metadata = grouped.flatMap { SpokenWordBookSupport.knownMetadata(bookID: $0.id) }
        let server = serverSpokenWordChapters
        let marks = file.marks
        let markIndex = currentChapterIndex.flatMap { marks.indices.contains($0) ? $0 : nil }
        let key = SpokenWordNamesCache.PlayingKey(
            groupingKey: grouped == nil ? nil : spokenWordBookCache.groupingKey,
            songID: song.id,
            title: song.title,
            show: song.albumTitle,
            artist: song.artistName,
            duration: file.duration,
            markCount: marks.count,
            markIndex: markIndex,
            mark: markIndex.map { marks[$0] } ?? marks.first,
            serverFingerprint: server?.fingerprint,
            marksComeFromServer: server?.chapters == marks,
            savedChaptersRevision: library?.generatedChaptersRevision ?? 0,
            knowsBookMetadata: metadata != nil
        )
        if let cached = spokenWordNamesCache.playing, cached.key == key { return cached.names }
        // 不在曲库里的(别处点进来的、还没入库的)按它自己归书:专辑名,没有就用文件夹名。
        guard let book = grouped ?? SpokenWordBookGrouping.books(from: [SpokenWordBookItem(song: song)]).first else {
            return SpokenWordPlayingNames(title: song.title, part: nil, author: displayedArtistName(for: song))
        }
        let names = SpokenWordNaming.playing(
            file, currentMark: markIndex, in: book, narrator: song.artistName, metadata: metadata,
            server: server, saved: library?.generatedChapters(for: song.id)
        )
        spokenWordNamesCache.playing = (key, names)
        return names
    }

    /// 播客单集:标题是这一集,署名是节目名。在线订阅的单集自己带着节目名,资料库里的向目录问它在哪档节目。
    private func episodeNames(of song: Song) -> SpokenWordPlayingNames {
        let marks = spokenWordChapters
        let markIndex = currentChapterIndex.flatMap { marks.indices.contains($0) ? $0 : nil }
        let key = SpokenWordNamesCache.PlayingKey(
            groupingKey: catalogBookRevisionKey,
            songID: song.id,
            title: song.title,
            show: song.albumTitle,
            artist: song.artistName,
            duration: song.duration,
            markCount: marks.count,
            markIndex: markIndex,
            mark: markIndex.map { marks[$0] },
            serverFingerprint: nil,
            marksComeFromServer: false,
            savedChaptersRevision: library?.generatedChaptersRevision ?? 0,
            knowsBookMetadata: false
        )
        if let cached = spokenWordNamesCache.playing, cached.key == key { return cached.names }
        let isFeedEpisode = PodcastPlaybackSong.isEpisode(song)
        let localShow = isFeedEpisode ? nil : LocalPodcastCatalogLookup.show(of: song, in: library)
        let names = SpokenWordNaming.playingEpisode(
            title: song.title, show: localShow?.title ?? song.albumTitle, host: displayedArtistName(for: song),
            marks: marks, currentMark: markIndex
        )
        // 目录里还查不到它的节目(刚归成播客、还没写进去)时不记下来,下次再问。
        if isFeedEpisode || localShow != nil { spokenWordNamesCache.playing = (key, names) }
        return names
    }

    // MARK: - The other chapters of the playing book

    /// 正在放的这本书里某一章的名字。不是这本书的章节、放的不是书、书只有一个文件又没有章节名时为 nil。
    func spokenWordChapterName(of song: Song) -> SpokenWordChapterName? {
        guard currentItemIsSpokenWord, currentItemIsAudiobook, let current = currentSong else { return nil }
        if song.id == current.id { return spokenWordNames?.file }
        guard let book = currentSpokenWordBook, book.items.count > 1 else { return nil }
        let groupingKey = spokenWordBookCache.groupingKey
        let places: [String: Int]
        if let cached = spokenWordNamesCache.places, cached.groupingKey == groupingKey {
            places = cached.value
        } else {
            places = Dictionary(
                book.items.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first }
            )
            spokenWordNamesCache.places = (groupingKey, places)
        }
        guard let place = places[song.id], book.items.indices.contains(place) else { return nil }
        return chapterNamer(of: book, groupingKey: groupingKey)
            .name(of: book.items[place], number: book.chapterNumber(at: place), saved: library?.generatedChapters(for: song.id))
    }

    /// 队列里一行的标题:正在放的这本书的章节用它的章节名,只有一个文件的书写书名,别的照歌名写。
    /// - Parameter ordinal: 这一行旁边写着的序号;和章节名里拿掉的是同一个数时不再写一遍。
    func spokenWordQueueTitle(for song: Song, besideNumber ordinal: Int? = nil) -> String {
        if let name = spokenWordChapterName(of: song) {
            return name.number != nil && name.number == ordinal ? name.title : name.line
        }
        // 标签里的书名带着【演播】角标时锁屏上拿掉了,队列里正在放的这一行也一样。
        if song.id == currentSong?.id, let names = spokenWordNames, !names.isPodcast { return names.title }
        return song.title
    }

    /// 车上「即将播放」的一行,前面写着第几首。正在放的这本书里自带序号的章节写它自己的序号,不叠两个数。
    func queueTitle(for song: Song, ordinal: Int) -> String {
        if let name = spokenWordChapterName(of: song), name.number != nil { return name.line }
        return "\(ordinal.formatted()). \(spokenWordQueueTitle(for: song))"
    }

    private func chapterNamer(of book: SpokenWordBook, groupingKey: String?) -> SpokenWordChapterNamer {
        let metadata = SpokenWordBookSupport.knownMetadata(bookID: book.id)
        let key = SpokenWordNamesCache.BookKey(
            groupingKey: groupingKey,
            serverFingerprint: serverSpokenWordChapters?.fingerprint,
            knowsBookMetadata: metadata != nil
        )
        if let cached = spokenWordNamesCache.namer, cached.key == key { return cached.value }
        let namer = SpokenWordChapterNamer(
            SpokenWordNaming.book(book, metadata: metadata), items: book.items, server: serverSpokenWordChapters
        )
        spokenWordNamesCache.namer = (key, namer)
        return namer
    }

    /// 队列换了,或者队列里各章的名字变了,都给一个新的值:手表据此决定要不要重发队列。
    var watchQueueRevision: Int {
        guard currentItemIsSpokenWord, currentItemIsAudiobook else { return watchQueueSnapshotRevision }
        var hasher = Hasher()
        hasher.combine(watchQueueSnapshotRevision)
        hasher.combine(currentSpokenWordBook == nil ? nil : spokenWordBookCache.groupingKey)
        hasher.combine(spokenWordNamesRevision)
        hasher.combine(currentSong.map { spokenWordQueueTitle(for: $0) })
        return hasher.finalize()
    }

    /// 章节名跟着这些变:服务器给的章节、自己改过的章节名、书目文件里的书名和作者、调过的顺序和归类。
    /// 只读现成的计数,不去取名字。菜单栏和车机在 `withObservationTracking` 里读它,名字一变就跟着换;
    /// 车上的「即将播放」据此重建。放音乐时恒为 0。
    var spokenWordNamesRevision: Int {
        guard currentItemIsSpokenWord else { return 0 }
        var hasher = Hasher()
        hasher.combine(serverSpokenWordChapters?.fingerprint)
        hasher.combine(library?.generatedChaptersRevision)
        hasher.combine(SpokenWordBookIntroLoader.coverUpgrades.metadataRevision)
        hasher.combine(SpokenWordStore.shared.nonProgressRevision)
        return hasher.finalize()
    }

    // MARK: - Contents and sleep timer

    /// 千章目录默认跟随保存的进度和当前章节，不逐帧刷新。车机打开目录时读取实时位置。
    func spokenWordContentsRows(live: Bool = false) -> [SpokenWordContentsRow] {
        guard let song = currentSong, currentItemIsSpokenWord, !isLiveRadio else { return [] }
        let position = live
            ? currentTime
            : (SpokenWordStore.shared.position(forSongID: song.id)?.position ?? 0)
        let book = currentSpokenWordBook
        return SpokenWordContentsPolicy.rows(
            book: book,
            currentItemID: song.id,
            currentItemTitle: song.title,
            position: position,
            duration: duration > 0 ? duration : song.duration,
            chapters: spokenWordChapters,
            currentChapterIndex: currentChapterIndex,
            isPodcast: !currentItemIsAudiobook,
            names: book.map { SpokenWordBookSupport.names(of: $0) },
            server: serverSpokenWordChapters,
            savedChapters: { library?.generatedChapters(for: $0) }
        )
    }

    var sleepChapterItemIDs: [String] {
        guard let song = currentSong, currentItemIsSpokenWord else { return [] }
        let ids = currentBookItemIDs
        return ids.contains(song.id) ? ids : [song.id]
    }

    var sleepChapterChoices: [SpokenWordSleepChapter] {
        guard let current = currentSong,
              let index = sleepChapterItemIDs.firstIndex(of: current.id) else { return [] }
        return sleepChapterItemIDs[index...].flatMap { id -> [SpokenWordSleepChapter] in
            guard let song = id == current.id ? current : library?.song(id: id) else { return [] }
            let chapters = id == current.id ? spokenWordChapters : library?.generatedChapters(for: id) ?? []
            return SpokenWordSleepChapter.choices(
                songID: id, title: spokenWordQueueTitle(for: song), chapters: chapters
            )
        }
    }

    // MARK: - Which chapter marks

    /// 服务器的章节到了。
    func adoptServerSpokenWordChapters(_ server: SpokenWordServerChapters) {
        serverSpokenWordChapters = server
        installSpokenWordMarks(SpokenWordNaming.marks(inFile: originalSpokenWordChapters, server: server))
    }

    /// 从正在放的文件里读出了章节标记。
    func adoptFileSpokenWordMarks(_ marks: [MediaChapter]) {
        installSpokenWordMarks(SpokenWordNaming.marks(inFile: marks, server: serverSpokenWordChapters))
    }

    /// 两份章节标记谁先到都一样,挑出来的那一份装在这里。换了一份清单时「本章结束后停止」和单章循环
    /// 仍锁在原来那个时间点的那一章。名字有变化锁屏跟着换,下标没变也一样。
    private func installSpokenWordMarks(_ marks: [MediaChapter]) {
        defer { republishSpokenWordNamesIfChanged() }
        guard marks != originalSpokenWordChapters else { return }
        let previous = spokenWordChapters
        spokenWordChapters = marks
        let current = spokenWordChapters
        if let lock = sleepStopAfterChapter, let index = previous.index(ofChapterAt: lock.chapterIndex, in: current) {
            sleepStopAfterChapter = SpokenWordChapterSleepLock(songID: lock.songID, chapterIndex: index)
        }
        if var target = spokenWordChapterRepeat, let locked = target.chapterIndex,
           let index = previous.index(ofChapterAt: locked, in: current) {
            target.chapterIndex = index
            spokenWordChapterRepeat = target
        }
        refreshCurrentChapter()
        reconcileSpokenWordChapterRepeat()
    }

    // MARK: - Lock screen and widgets follow the name

    /// 播放位置走进另一个章节:锁屏、CarPlay 和小组件换成它的名字。每过一个章节只发这一次,不逐秒重发。
    func publishSpokenWordChapterChange() {
        guard currentItemIsSpokenWord else { return }
        updateNowPlayingInfo()
        updatePlaybackState()
    }

    /// 改了章节名、调了顺序、服务器的章节名或书目文件晚到时调:和锁屏上的名字不一样才重发一次。
    func republishSpokenWordNamesIfChanged() {
        guard currentItemIsSpokenWord, let published = spokenWordNamesCache.published,
              let names = spokenWordNames, names != published else { return }
        updateNowPlayingInfo()
        updatePlaybackState()
    }

    /// 有声内容的记录变了时调,播放中每存一次进度也会来:归类、章节顺序或者重新扫描改了这本书才看一眼名字,
    /// 只是存了一次进度就不看。
    func republishSpokenWordNamesAfterBookChange() {
        guard currentItemIsSpokenWord else { return }
        let revision = "\(SpokenWordStore.shared.nonProgressRevision)|\(library?.spokenWordContentRevision ?? 0)|\(catalogBookRevisionKey)"
        guard spokenWordNamesCache.bookRevision != revision else { return }
        spokenWordNamesCache.bookRevision = revision
        republishSpokenWordNamesIfChanged()
    }
}
