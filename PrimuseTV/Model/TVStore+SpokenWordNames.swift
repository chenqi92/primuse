#if os(tvOS)
import Foundation
import PrimuseKit

/// 正在放的有声内容叫什么,只在换条目、换章节或名字真的变了时重新算。
struct TVSpokenWordNamesCache {
    struct PlayingKey: Equatable {
        var songID: String
        var title: String
        var artist: String
        var show: String
        var duration: Double
        var podcastEpisodeID: String?
        var podcastRevision: UInt64
        var markCount: Int
        var markIndex: Int?
        var mark: MediaChapter?
        var serverFingerprint: Int
        var marksComeFromServer: Bool
        var savedChaptersRevision: Int
        var classificationRevision: Int
        var booksRevision: UInt64?
    }

    var playing: (key: PlayingKey, names: SpokenWordPlayingNames)?
    var chapters: (key: String, value: TVSpokenWordChapterNames)?
}

/// 上一次发给系统「正在播放」的名字。顶栏、侧栏、更多、全屏、队列、睡眠定时和书架也看它:它只在名字变了时
/// 才变,不像 `spokenWordNames` 要读播放位置,这些地方不必每拍重画。
struct TVPublishedSpokenWordNames: Equatable {
    var songID: String
    var names: SpokenWordPlayingNames
}

/// 正在放的这本书里各章的名字,按条目 id 取。
struct TVSpokenWordChapterNames {
    let book: SpokenWordBook
    let namer: SpokenWordChapterNamer
    let places: [String: Int]

    func name(forSongID id: String, saved: [MediaChapter]?) -> SpokenWordChapterName? {
        guard let place = places[id], book.items.indices.contains(place) else { return nil }
        return namer.name(of: book.items[place], number: book.chapterNumber(at: place), saved: saved)
    }
}

/// 播放页、目录、书页、侧栏和系统「正在播放」用同一份名字;名字怎么定在 `SpokenWordNaming`。
extension TVStore {
    /// 正在放的书或播客单集该怎么写;音乐和电台为 nil,照歌曲写。
    ///
    /// 要读播放位置,看它的界面一秒重画四次:只给本来就跟着播放头走的播放页和每秒一次的检查用。
    /// 别的地方用 `publishedNames`。
    var spokenWordNames: SpokenWordPlayingNames? {
        guard currentItemIsSpokenWord, hasNowPlaying, !isLiveRadio else { return nil }
        let np = nowPlaying
        let marks = spokenWordChapters
        let markIndex = marks.chapterIndex(at: currentTime)
        let server = sourceChapterInfo
        let revisions = library.catalogHost?.revisions
        let key = TVSpokenWordNamesCache.PlayingKey(
            songID: np.songID,
            title: np.title,
            artist: np.artist,
            show: np.album,
            duration: np.duration,
            podcastEpisodeID: currentPodcastEpisodeID,
            podcastRevision: library.localPodcastContentRevision,
            markCount: marks.count,
            markIndex: markIndex,
            mark: markIndex.map { marks[$0] } ?? marks.first,
            serverFingerprint: server.fingerprint,
            marksComeFromServer: server.chapters == marks,
            savedChaptersRevision: library.generatedChaptersRevision,
            classificationRevision: SpokenWordStore.shared.nonProgressRevision,
            booksRevision: revisions?.isReadable == true ? revisions?.books : nil
        )
        if let cached = spokenWordNamesCache.playing, cached.key == key { return cached.names }
        let names: SpokenWordPlayingNames
        // 是不是播客要查一次目录,播放页一秒问好几遍:名字要重新算时才查。
        if currentItemIsPodcast {
            names = SpokenWordNaming.playingEpisode(
                title: np.title, show: np.album, host: np.artist, marks: marks, currentMark: markIndex
            )
        } else if let book = currentSpokenWordBook ?? standaloneSpokenWordBook(songID: np.songID) {
            names = SpokenWordNaming.playing(
                SpokenWordPlayingFile(itemID: np.songID, title: np.title, duration: np.duration, marks: marks),
                currentMark: markIndex, in: book, narrator: np.artist, server: server,
                saved: library.generatedChapters(for: np.songID)
            )
        } else {
            names = SpokenWordNaming.recorded(title: np.title, bookTitle: np.album, author: np.artist)
        }
        spokenWordNamesCache.playing = (key, names)
        return names
    }

    /// 分好的书里没有它(刚扫进来、目录还读不了):按它自己的标签和路径归书。
    private func standaloneSpokenWordBook(songID: String) -> SpokenWordBook? {
        library.song(id: songID).flatMap { SpokenWordBookGrouping.books(from: [SpokenWordBookItem(song: $0)]).first }
    }

    /// 正在放的这一条上一次发出去的名字,不读播放位置。音乐、电台和还没发过时为 nil。
    var publishedNames: SpokenWordPlayingNames? {
        guard currentItemIsSpokenWord, !isLiveRadio,
              let published = publishedSpokenWordNames, published.songID == nowPlaying.songID else { return nil }
        return published.names
    }

    /// 把章节写在前面的地方(顶栏、侧栏、更多、全屏)用的几行:有声书是正在听的章节、书名和作者,
    /// 播客是这一集、节目名和主持人,音乐是歌名、歌手和专辑。
    var nowPlayingItemText: (title: String, subtitle: String, detail: String) {
        guard let names = publishedNames else {
            return (nowPlaying.title, nowPlaying.artist, nowPlaying.albumDisplayTitle)
        }
        return (names.itemTitle, names.itemSubtitle ?? "", names.detailLine ?? "")
    }

    /// 专辑那一行:有声书写书名(和上面大字同一个),别的写专辑。
    var nowPlayingAlbumTitle: String {
        guard let names = publishedNames, !names.isPodcast else { return nowPlaying.albumDisplayTitle }
        return names.title
    }

    // MARK: - The other chapters of the playing book

    /// 正在放的这本书里各章的名字;放的不是书、书只有一个文件时为 nil。
    var spokenWordChapterNames: TVSpokenWordChapterNames? {
        guard currentItemIsSpokenWord, !currentItemIsPodcast,
              let book = currentSpokenWordBook, book.items.count > 1 else { return nil }
        let key = "\(spokenWordBookCache.groupingKey ?? book.id)|\(sourceChapterInfo.fingerprint)"
        if let cached = spokenWordNamesCache.chapters, cached.key == key { return cached.value }
        let value = TVSpokenWordChapterNames(
            book: book,
            namer: SpokenWordChapterNamer(SpokenWordNaming.book(book), items: book.items, server: sourceChapterInfo),
            places: Dictionary(
                book.items.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first }
            )
        )
        spokenWordNamesCache.chapters = (key, value)
        return value
    }

    /// 队列、睡眠定时里一行的标题:正在放的这本书的章节用它的章节名,只有一个文件的书写书名,别的照歌名写。
    /// - Parameters:
    ///   - title: 标签里的标题,用不上时不去取。
    ///   - chapters: 一屏的行共用一份(`spokenWordChapterNames`)。
    func queueTitle(
        forSongID id: String, title: @autoclosure () -> String, chapters: TVSpokenWordChapterNames?
    ) -> String {
        if id == nowPlaying.songID, let names = publishedNames, !names.isPodcast {
            return names.file?.line ?? names.title
        }
        return chapters?.name(forSongID: id, saved: library.generatedChapters(for: id))?.line ?? title()
    }

    /// 队列里属于正在放的这本书的条目。分好的书手边就有,按它认:上千章的书逐条去查目录,遥控器要停好一会儿。
    var sleepChapterItemIDs: [String] {
        guard currentItemIsSpokenWord, hasNowPlaying else { return [] }
        let playing = nowPlaying.songID
        let ids: [String]
        if let places = spokenWordChapterNames?.places {
            ids = queue.filter { places[$0] != nil }
        } else if let bookID = currentSpokenWordBookID {
            ids = queue.filter { spokenWordBookID(forSongID: $0) == bookID }
        } else {
            return [playing]
        }
        return ids.contains(playing) ? ids : [playing]
    }

    /// 「听完哪一章再停」的清单:从正在放的这一条起。
    var sleepChapterChoices: [SpokenWordSleepChapter] {
        let ids = sleepChapterItemIDs
        let playing = nowPlaying.songID
        guard let index = ids.firstIndex(of: playing) else { return [] }
        let names = spokenWordChapterNames
        return ids[index...].flatMap { id -> [SpokenWordSleepChapter] in
            let title = queueTitle(
                forSongID: id, title: id == playing ? nowPlaying.title : playableSong(id: id)?.title ?? "", chapters: names
            )
            let chapters = id == playing ? spokenWordChapters : library.generatedChapters(for: id) ?? []
            return SpokenWordSleepChapter.choices(songID: id, title: title, chapters: chapters)
        }
    }

    /// 书页上一本书的章节怎么取名。放的就是这本书时,服务器的章节名和正在放的文件也算进来,和播放页的目录写同一个。
    func spokenWordChapterNamer(for book: SpokenWordBook) -> SpokenWordChapterNamer {
        let np = nowPlaying
        let isPlaying = currentItemIsSpokenWord && hasNowPlaying && book.items.contains { $0.id == np.songID }
        return SpokenWordChapterNamer(
            SpokenWordNaming.book(book),
            items: book.items,
            playing: isPlaying
                ? SpokenWordPlayingFile(itemID: np.songID, title: np.title, duration: np.duration, marks: spokenWordChapters)
                : nil,
            server: isPlaying ? sourceChapterInfo : nil
        )
    }

    /// 目录按存档位置刷新，上千章的列表不随播放头每拍重排。
    func spokenWordContentsRows() -> [SpokenWordContentsRow] {
        guard currentItemIsSpokenWord, hasNowPlaying, !isLiveRadio else { return [] }
        let songID = nowPlaying.songID
        let stored = SpokenWordStore.shared.position(forSongID: songID)?.position ?? 0
        let chapters = spokenWordChapters
        return SpokenWordContentsPolicy.rows(
            book: currentSpokenWordBook,
            currentItemID: songID,
            currentItemTitle: nowPlaying.title,
            position: stored,
            duration: duration > 0 ? duration : nowPlaying.duration,
            chapters: chapters,
            currentChapterIndex: chapters.chapterIndex(at: stored),
            isPodcast: currentItemIsPodcast,
            server: sourceChapterInfo,
            savedChapters: { library.generatedChapters(for: $0) }
        )
    }

    /// 服务器的章节到了,换掉文件自带的那一份。「本章结束后停止」和单章循环仍锁在原来那个时间点的那一章,
    /// 名字有变化就重发。
    func spokenWordMarksDidChange(from previous: [MediaChapter]) {
        let current = spokenWordChapters
        if let lock = sleepStopAfterChapter, lock.songID == nowPlaying.songID,
           let index = previous.index(ofChapterAt: lock.chapterIndex, in: current) {
            sleepStopAfterChapter = (lock.songID, index)
        }
        if var target = spokenWordChapterRepeat, target.songID == nowPlaying.songID, let locked = target.chapterIndex,
           let index = previous.index(ofChapterAt: locked, in: current) {
            target.chapterIndex = index
            spokenWordChapterRepeat = target
        }
        republishSpokenWordNamesIfChanged()
    }

    // MARK: - System Now Playing

    /// 刚选中一条时、引擎发布「正在播放」时来取名字。
    func spokenWordNamesForSystem() -> SpokenWordPlayingNames? {
        let names = spokenWordNames
        let published = names.map { TVPublishedSpokenWordNames(songID: nowPlaying.songID, names: $0) }
        if published != publishedSpokenWordNames { publishedSpokenWordNames = published }
        return names
    }

    /// 走进另一个章节、改了章节名或服务器的章节名晚到:和系统上写的不一样才重发一次。播放时每秒看一眼。
    func republishSpokenWordNamesIfChanged() {
        guard currentItemIsSpokenWord, let names = spokenWordNames,
              publishedSpokenWordNames != TVPublishedSpokenWordNames(songID: nowPlaying.songID, names: names) else { return }
        engine.updateNowPlayingInfo()
    }
}

extension TVAudioEngine {
    /// 系统「正在播放」的三行字。有声书写书名和正在听的章节,播客写这一集和节目名,音乐照原样。
    func systemText(title: String, artist: String, album: String) -> (title: String, artist: String, album: String) {
        guard !isLiveStream, let names = spokenWordNames?() else { return (title, artist, album) }
        return (names.title, names.secondLine ?? "", names.albumLine)
    }
}
#endif
